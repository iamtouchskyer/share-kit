CREATE TABLE IF NOT EXISTS public.stripe_subscription_terminals (
    subscription_id text PRIMARY KEY,
    account_id uuid NOT NULL,
    status text NOT NULL,
    closed_at timestamptz NOT NULL DEFAULT NOW()
);
ALTER TABLE public.stripe_subscription_terminals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stripe_subscription_terminals FROM PUBLIC;

DROP INDEX IF EXISTS public.idx_credit_accounts_appstore_recheck;
CREATE INDEX idx_credit_accounts_appstore_recheck
    ON public.credit_accounts (subscription_recheck_at, subscription_expires_at)
    WHERE subscription_provider = 'appstore';

CREATE OR REPLACE FUNCTION public.reject_terminated_stripe_grant()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.subscription_provider = 'stripe'
       AND NEW.subscription_original_transaction_id IS NOT NULL
       AND EXISTS (SELECT 1 FROM public.stripe_subscription_terminals
                   WHERE subscription_id = NEW.subscription_original_transaction_id) THEN
        RAISE EXCEPTION 'terminated Stripe subscription cannot be granted';
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS reject_terminated_stripe_grant ON public.credit_accounts;
CREATE TRIGGER reject_terminated_stripe_grant
    BEFORE INSERT OR UPDATE OF subscription_provider, subscription_original_transaction_id
    ON public.credit_accounts FOR EACH ROW
    EXECUTE FUNCTION public.reject_terminated_stripe_grant();

CREATE OR REPLACE FUNCTION public.atomic_bind_stripe_subscription(
    p_account_id uuid, p_subscription_id text, p_status text,
    p_plan_type text, p_billing_cycle_anchor bigint, p_tier text
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account record;
BEGIN
    IF p_account_id IS NULL OR NULLIF(p_subscription_id, '') IS NULL
       OR NULLIF(p_status, '') IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_request');
    END IF;
    INSERT INTO public.credit_accounts (account_id, tier, provider)
    VALUES (p_account_id, 'free', 'stripe') ON CONFLICT (account_id) DO NOTHING;
    SELECT stripe_subscription_id, stripe_subscription_status,
           subscription_provider, subscription_expires_at INTO v_account
    FROM public.credit_accounts WHERE account_id = p_account_id FOR UPDATE;
    IF EXISTS (SELECT 1 FROM public.stripe_subscription_terminals
               WHERE subscription_id = p_subscription_id) THEN
        UPDATE public.stripe_subscription_checkouts
        SET status = 'canceled', updated_at = NOW()
        WHERE account_id = p_account_id AND subscription_id = p_subscription_id
          AND status = 'completed';
        RETURN jsonb_build_object('success', true, 'status', 'stale');
    END IF;
    IF p_tier IS NOT NULL AND v_account.subscription_provider = 'appstore' THEN
        RETURN jsonb_build_object('success', false, 'error', 'provider_conflict');
    END IF;
    IF v_account.stripe_subscription_id IS NOT NULL
       AND v_account.stripe_subscription_id <> p_subscription_id
       AND COALESCE(v_account.stripe_subscription_status, '') NOT IN
           ('canceled', 'incomplete_expired') THEN
        RETURN jsonb_build_object('success', false, 'error', 'subscription_conflict');
    END IF;
    UPDATE public.credit_accounts
    SET stripe_subscription_id = p_subscription_id,
        stripe_subscription_status = p_status,
        plan_type = COALESCE(p_plan_type, plan_type),
        billing_cycle_anchor = COALESCE(p_billing_cycle_anchor, billing_cycle_anchor),
        tier = COALESCE(p_tier, tier),
        provider = CASE WHEN p_tier IS NULL THEN provider ELSE 'stripe' END,
        subscription_provider = CASE WHEN p_tier IS NULL THEN subscription_provider ELSE 'stripe' END,
        subscription_original_transaction_id = CASE WHEN p_tier IS NULL
            THEN subscription_original_transaction_id ELSE p_subscription_id END,
        subscription_expires_at = CASE WHEN p_tier IS NULL
            THEN subscription_expires_at ELSE NULL END,
        payment_status = CASE WHEN p_tier IS NULL THEN payment_status ELSE 'active' END,
        updated_at = NOW()
    WHERE account_id = p_account_id;
    RETURN jsonb_build_object('success', true, 'status', 'bound');
END;
$$;

CREATE OR REPLACE FUNCTION public.atomic_set_stripe_subscription_terminal(
    p_account_id uuid, p_subscription_id text, p_status text
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account record;
    v_result jsonb;
BEGIN
    IF p_account_id IS NULL OR NULLIF(p_subscription_id, '') IS NULL
       OR p_status NOT IN ('canceled', 'incomplete_expired', 'unpaid', 'paused')
       OR p_status IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_request');
    END IF;
    IF p_status IN ('canceled', 'incomplete_expired') THEN
        INSERT INTO public.stripe_subscription_terminals
            (subscription_id, account_id, status)
        VALUES (p_subscription_id, p_account_id, p_status)
        ON CONFLICT (subscription_id) DO NOTHING;
    END IF;
    SELECT stripe_subscription_id, subscription_provider,
           subscription_original_transaction_id, subscription_expires_at,
           credits_monthly_total, credits_monthly_used INTO v_account
    FROM public.credit_accounts WHERE account_id = p_account_id FOR UPDATE;
    IF NOT FOUND OR v_account.stripe_subscription_id IS DISTINCT FROM p_subscription_id THEN
        RETURN jsonb_build_object('success', true, 'status', 'stale');
    END IF;
    IF v_account.subscription_provider = 'stripe' THEN
        IF v_account.subscription_original_transaction_id IS DISTINCT FROM p_subscription_id THEN
            RETURN jsonb_build_object('success', false, 'error', 'subscription_binding_mismatch');
        END IF;
        IF v_account.subscription_expires_at IS NULL THEN
            UPDATE public.credit_accounts
            SET subscription_expires_at = NOW() WHERE account_id = p_account_id
            RETURNING subscription_expires_at INTO v_account.subscription_expires_at;
        END IF;
        v_result := public.atomic_end_subscription(
            p_account_id, 'stripe', p_subscription_id,
            v_account.subscription_expires_at, 'revoked');
        IF v_result->>'status' <> 'revoked' THEN
            RETURN jsonb_build_object('success', false, 'error', 'expiry_failed');
        END IF;
    END IF;
    UPDATE public.credit_accounts
    SET stripe_subscription_status = p_status,
        payment_status = CASE WHEN v_account.subscription_provider = 'appstore'
            THEN payment_status ELSE p_status END,
        stripe_subscription_id = CASE WHEN p_status IN ('canceled', 'incomplete_expired')
            THEN NULL ELSE stripe_subscription_id END,
        plan_type = CASE WHEN p_status IN ('canceled', 'incomplete_expired')
            THEN NULL ELSE plan_type END,
        updated_at = NOW()
    WHERE account_id = p_account_id;
    IF p_status IN ('canceled', 'incomplete_expired') THEN
        UPDATE public.stripe_subscription_checkouts
        SET status = 'canceled', updated_at = NOW()
        WHERE account_id = p_account_id AND subscription_id = p_subscription_id
          AND status = 'completed';
    END IF;
    RETURN jsonb_build_object('success', true, 'status', p_status);
END;
$$;

CREATE OR REPLACE FUNCTION public.close_stripe_subscription(
    p_account_id uuid, p_subscription_id text
) RETURNS jsonb LANGUAGE sql AS $$
    SELECT public.atomic_set_stripe_subscription_terminal(
        p_account_id, p_subscription_id, 'canceled');
$$;

CREATE OR REPLACE FUNCTION public.settle_expired_subscription(p_account_id uuid)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account record;
    v_result jsonb;
BEGIN
    SELECT subscription_provider, subscription_original_transaction_id,
           subscription_expires_at, subscription_grace_until INTO v_account
    FROM public.credit_accounts WHERE account_id = p_account_id FOR UPDATE;
    IF NOT FOUND OR v_account.subscription_provider IS NULL
       OR GREATEST(v_account.subscription_expires_at,
                   v_account.subscription_grace_until) > NOW()
       OR v_account.subscription_expires_at IS NULL THEN
        RETURN jsonb_build_object('success', true);
    END IF;
    IF v_account.subscription_provider = 'appstore' THEN
        RETURN jsonb_build_object('success', false,
            'error', 'subscription_recheck_required');
    END IF;
    v_result := public.atomic_end_subscription(
        p_account_id, v_account.subscription_provider,
        v_account.subscription_original_transaction_id,
        v_account.subscription_expires_at, 'expired');
    IF v_result->>'status' <> 'expired' THEN
        RETURN jsonb_build_object('success', false,
            'error', 'subscription_recheck_required');
    END IF;
    RETURN jsonb_build_object('success', true);
END;
$$;

DO $rename$
BEGIN
    IF to_regprocedure('public.atomic_use_credits_unchecked(uuid,integer,text,text,text,text)') IS NULL THEN
        ALTER FUNCTION public.atomic_use_credits(uuid,integer,text,text,text,text)
            RENAME TO atomic_use_credits_unchecked;
    END IF;
    IF to_regprocedure('public.atomic_hold_credits_unchecked(uuid,integer,text,text,integer)') IS NULL THEN
        ALTER FUNCTION public.atomic_hold_credits(uuid,integer,text,text,integer)
            RENAME TO atomic_hold_credits_unchecked;
    END IF;
    IF to_regprocedure('public.atomic_capture_hold_amount_unchecked(uuid,integer,text)') IS NULL THEN
        ALTER FUNCTION public.atomic_capture_hold_amount(uuid,integer,text)
            RENAME TO atomic_capture_hold_amount_unchecked;
    END IF;
END;
$rename$;

CREATE OR REPLACE FUNCTION public.atomic_use_credits(
    p_account_id uuid, p_amount integer, p_description text DEFAULT 'Credit used',
    p_thread_id text DEFAULT NULL, p_message_id text DEFAULT NULL,
    p_idempotency_key text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_guard jsonb;
BEGIN
    v_guard := public.settle_expired_subscription(p_account_id);
    IF NOT (v_guard->>'success')::boolean THEN RETURN v_guard; END IF;
    RETURN public.atomic_use_credits_unchecked(p_account_id, p_amount,
        p_description, p_thread_id, p_message_id, p_idempotency_key);
END;
$$;

CREATE OR REPLACE FUNCTION public.atomic_hold_credits(
    p_account_id uuid, p_amount integer, p_description text DEFAULT 'Credit hold',
    p_idempotency_key text DEFAULT NULL, p_ttl_seconds integer DEFAULT 1800
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_guard jsonb;
BEGIN
    v_guard := public.settle_expired_subscription(p_account_id);
    IF NOT (v_guard->>'success')::boolean THEN RETURN v_guard; END IF;
    RETURN public.atomic_hold_credits_unchecked(p_account_id, p_amount,
        p_description, p_idempotency_key, p_ttl_seconds);
END;
$$;

CREATE OR REPLACE FUNCTION public.atomic_capture_hold_amount(
    p_hold_id uuid, p_amount integer, p_description text DEFAULT 'Credit used'
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account_id uuid;
    v_guard jsonb;
BEGIN
    SELECT account_id INTO v_account_id FROM public.credit_holds WHERE id = p_hold_id;
    v_guard := public.settle_expired_subscription(v_account_id);
    IF NOT (v_guard->>'success')::boolean THEN RETURN v_guard; END IF;
    RETURN public.atomic_capture_hold_amount_unchecked(p_hold_id, p_amount, p_description);
END;
$$;

REVOKE ALL ON FUNCTION public.reject_terminated_stripe_grant() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_bind_stripe_subscription(uuid, text, text, text, bigint, text)
    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_set_stripe_subscription_terminal(uuid, text, text)
    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.close_stripe_subscription(uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.settle_expired_subscription(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_use_credits(uuid, integer, text, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_hold_credits(uuid, integer, text, text, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_capture_hold_amount(uuid, integer, text) FROM PUBLIC;
DO $permissions$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        EXECUTE 'GRANT SELECT, INSERT ON public.stripe_subscription_terminals TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_bind_stripe_subscription(uuid, text, text, text, bigint, text) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_set_stripe_subscription_terminal(uuid, text, text) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.close_stripe_subscription(uuid, text) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.settle_expired_subscription(uuid) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_use_credits(uuid, integer, text, text, text, text) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_hold_credits(uuid, integer, text, text, integer) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_capture_hold_amount(uuid, integer, text) TO service_role';
    END IF;
END;
$permissions$;
