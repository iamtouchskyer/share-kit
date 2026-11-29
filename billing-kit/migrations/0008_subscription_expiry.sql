ALTER TABLE public.credit_accounts
    ADD COLUMN IF NOT EXISTS subscription_recheck_at timestamptz NOT NULL DEFAULT NOW(),
    ADD COLUMN IF NOT EXISTS subscription_grace_until timestamptz;

CREATE INDEX IF NOT EXISTS idx_credit_accounts_appstore_recheck
    ON public.credit_accounts (subscription_expires_at, subscription_recheck_at)
    WHERE subscription_provider = 'appstore';

CREATE OR REPLACE FUNCTION public.clear_subscription_grace_on_renewal()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.subscription_expires_at > OLD.subscription_expires_at
       OR NEW.subscription_provider IS DISTINCT FROM OLD.subscription_provider THEN
        NEW.subscription_grace_until := NULL;
        NEW.subscription_recheck_at := NOW();
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS clear_subscription_grace_on_renewal
    ON public.credit_accounts;
CREATE TRIGGER clear_subscription_grace_on_renewal
    BEFORE UPDATE OF subscription_expires_at, subscription_provider
    ON public.credit_accounts FOR EACH ROW
    EXECUTE FUNCTION public.clear_subscription_grace_on_renewal();

CREATE OR REPLACE FUNCTION public.atomic_end_subscription(
    p_account_id uuid, p_provider text, p_original_transaction_id text,
    p_observed_expires_at timestamptz, p_reason text
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account record;
    v_unspent integer;
    v_balance integer;
BEGIN
    IF p_account_id IS NULL OR p_reason NOT IN ('expired', 'revoked')
       OR p_reason IS NULL OR p_provider IS NULL
       OR p_provider NOT IN ('appstore', 'stripe')
       OR p_original_transaction_id IS NULL OR p_original_transaction_id = ''
       OR p_observed_expires_at IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_request');
    END IF;
    SELECT * INTO v_account FROM public.credit_accounts
    WHERE account_id = p_account_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;
    IF v_account.subscription_provider IS NULL THEN
        RETURN jsonb_build_object('success', true, 'status', 'already_inactive');
    END IF;
    IF v_account.subscription_provider <> p_provider
       OR v_account.subscription_original_transaction_id IS DISTINCT FROM p_original_transaction_id
       OR v_account.subscription_expires_at IS NULL
       OR v_account.subscription_expires_at > p_observed_expires_at
       OR (p_reason = 'expired' AND (
           v_account.subscription_expires_at > NOW()
           OR v_account.subscription_grace_until > NOW()
           OR p_observed_expires_at > NOW())) THEN
        RETURN jsonb_build_object('success', true, 'status', 'stale');
    END IF;
    v_unspent := GREATEST(COALESCE(v_account.credits_monthly_total, 0)
                          - COALESCE(v_account.credits_monthly_used, 0), 0);
    UPDATE public.credit_accounts
    SET tier = 'free', subscription_provider = NULL,
        subscription_product_id = NULL, subscription_original_transaction_id = NULL,
        subscription_expires_at = NULL, subscription_grace_until = NULL,
        subscription_recheck_at = NOW(),
        credits_monthly_total = 0, credits_monthly_used = 0,
        balance = COALESCE(credits_event, 0) + COALESCE(credits_daily, 0)
                + COALESCE(credits_purchased, 0) + COALESCE(credits_free, 0),
        updated_at = NOW()
    WHERE account_id = p_account_id RETURNING balance INTO v_balance;
    IF v_unspent > 0 THEN
        INSERT INTO public.credit_ledger (
            account_id, amount, balance_after, type, description,
            idempotency_key, from_monthly, metadata
        ) VALUES (
            p_account_id, -v_unspent, v_balance, 'expiry', 'Subscription ' || p_reason,
            'subscription_end:' || p_reason || ':' || p_account_id::text || ':' || p_provider || ':'
                || p_original_transaction_id || ':' || v_account.subscription_expires_at::text,
            v_unspent, jsonb_build_object('provider', p_provider,
                'original_transaction_id', p_original_transaction_id,
                'expires_at', v_account.subscription_expires_at)
        );
    END IF;
    RETURN jsonb_build_object('success', true, 'status', p_reason,
                              'new_balance', v_balance, 'expired', v_unspent);
END;
$$;

CREATE OR REPLACE FUNCTION public.atomic_expire_subscription(
    p_account_id uuid, p_provider text, p_original_transaction_id text,
    p_observed_expires_at timestamptz
) RETURNS jsonb LANGUAGE sql AS $$
    SELECT public.atomic_end_subscription(p_account_id, p_provider,
        p_original_transaction_id, p_observed_expires_at, 'expired');
$$;

CREATE OR REPLACE FUNCTION public.atomic_revoke_subscription(
    p_account_id uuid, p_provider text, p_original_transaction_id text,
    p_observed_expires_at timestamptz
) RETURNS jsonb LANGUAGE sql AS $$
    SELECT public.atomic_end_subscription(p_account_id, p_provider,
        p_original_transaction_id, p_observed_expires_at, 'revoked');
$$;

CREATE OR REPLACE FUNCTION public.atomic_record_subscription_grace(
    p_account_id uuid, p_provider text, p_original_transaction_id text,
    p_grace_until timestamptz
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account record;
BEGIN
    IF p_account_id IS NULL OR p_provider IS NULL OR p_provider <> 'appstore'
       OR p_original_transaction_id IS NULL OR p_original_transaction_id = ''
       OR p_grace_until IS NULL OR p_grace_until <= NOW() THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_request');
    END IF;
    SELECT subscription_provider, subscription_original_transaction_id,
           subscription_expires_at INTO v_account
    FROM public.credit_accounts WHERE account_id = p_account_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;
    IF v_account.subscription_provider IS DISTINCT FROM p_provider
       OR v_account.subscription_original_transaction_id IS DISTINCT FROM p_original_transaction_id
       OR v_account.subscription_expires_at IS NULL
       OR p_grace_until <= v_account.subscription_expires_at THEN
        RETURN jsonb_build_object('success', true, 'status', 'stale');
    END IF;
    UPDATE public.credit_accounts
    SET subscription_grace_until = p_grace_until,
        updated_at = NOW()
    WHERE account_id = p_account_id;
    RETURN jsonb_build_object('success', true, 'status', 'grace');
END;
$$;

DO $rename$
BEGIN
    IF to_regprocedure('public.atomic_refresh_daily_credits_unchecked(uuid,integer)') IS NULL THEN
        ALTER FUNCTION public.atomic_refresh_daily_credits(uuid, integer)
            RENAME TO atomic_refresh_daily_credits_unchecked;
    END IF;
END;
$rename$;

CREATE OR REPLACE FUNCTION public.atomic_refresh_daily_credits(
    p_account_id uuid, p_daily_amount integer
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account record;
BEGIN
    IF p_daily_amount < 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_amount');
    END IF;
    SELECT subscription_provider, subscription_expires_at,
           subscription_grace_until, balance
    INTO v_account FROM public.credit_accounts
    WHERE account_id = p_account_id FOR UPDATE;
    IF FOUND AND v_account.subscription_provider IS NOT NULL
       AND (v_account.subscription_expires_at IS NULL
            OR GREATEST(v_account.subscription_expires_at,
                        v_account.subscription_grace_until) <= NOW()) THEN
        RETURN jsonb_build_object('success', true, 'duplicate', true,
            'blocked', 'subscription_expired', 'new_balance', v_account.balance);
    END IF;
    RETURN public.atomic_refresh_daily_credits_unchecked(p_account_id, p_daily_amount);
END;
$$;

REVOKE ALL ON FUNCTION public.atomic_end_subscription(uuid, text, text, timestamptz, text)
    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.clear_subscription_grace_on_renewal()
    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_expire_subscription(uuid, text, text, timestamptz)
    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_revoke_subscription(uuid, text, text, timestamptz)
    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_record_subscription_grace(uuid, text, text, timestamptz)
    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_refresh_daily_credits(uuid, integer)
    FROM PUBLIC;
DO $permissions$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_end_subscription(uuid, text, text, timestamptz, text) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_expire_subscription(uuid, text, text, timestamptz) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_revoke_subscription(uuid, text, text, timestamptz) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_record_subscription_grace(uuid, text, text, timestamptz) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_refresh_daily_credits(uuid, integer) TO service_role';
    END IF;
END;
$permissions$;
