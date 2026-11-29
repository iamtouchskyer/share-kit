CREATE TABLE IF NOT EXISTS public.subscription_settlement_fences (
    provider text NOT NULL,
    original_transaction_id text NOT NULL,
    expires_through timestamptz NOT NULL,
    PRIMARY KEY (provider, original_transaction_id)
);
ALTER TABLE public.subscription_settlement_fences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.subscription_settlement_fences FROM PUBLIC;

CREATE INDEX IF NOT EXISTS idx_credit_accounts_stripe_recheck
    ON public.credit_accounts (subscription_recheck_at)
    WHERE stripe_subscription_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS idx_credit_accounts_stripe_subscription_unique
    ON public.credit_accounts (stripe_subscription_id)
    WHERE stripe_subscription_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.record_subscription_settlement()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO public.subscription_settlement_fences
        (provider, original_transaction_id, expires_through)
    VALUES (OLD.subscription_provider, OLD.subscription_original_transaction_id,
            OLD.subscription_expires_at)
    ON CONFLICT (provider, original_transaction_id) DO UPDATE
    SET expires_through = GREATEST(
        public.subscription_settlement_fences.expires_through,
        EXCLUDED.expires_through);
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS record_apple_subscription_settlement ON public.credit_accounts;
DROP TRIGGER IF EXISTS record_subscription_settlement ON public.credit_accounts;
CREATE TRIGGER record_subscription_settlement
    AFTER UPDATE OF subscription_provider ON public.credit_accounts
    FOR EACH ROW
    WHEN (OLD.subscription_provider IN ('appstore', 'stripe')
          AND NEW.subscription_provider IS NULL
          AND OLD.subscription_original_transaction_id IS NOT NULL
          AND OLD.subscription_expires_at IS NOT NULL)
    EXECUTE FUNCTION public.record_subscription_settlement();

CREATE OR REPLACE FUNCTION public.reject_settled_apple_grant()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.subscription_provider = 'appstore'
       AND EXISTS (SELECT 1 FROM public.subscription_settlement_fences
                   WHERE provider = 'appstore'
                     AND original_transaction_id = NEW.subscription_original_transaction_id
                     AND expires_through >= NEW.subscription_expires_at) THEN
        RAISE EXCEPTION 'settled Apple subscription period cannot be granted';
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS reject_settled_apple_grant ON public.credit_accounts;
CREATE TRIGGER reject_settled_apple_grant
    BEFORE INSERT OR UPDATE OF subscription_provider, subscription_expires_at
    ON public.credit_accounts FOR EACH ROW
    EXECUTE FUNCTION public.reject_settled_apple_grant();

DO $rename$
BEGIN
    IF to_regprocedure('public.atomic_revoke_subscription_unchecked(uuid,text,text,timestamptz)') IS NULL THEN
        ALTER FUNCTION public.atomic_revoke_subscription(uuid,text,text,timestamptz)
            RENAME TO atomic_revoke_subscription_unchecked;
    END IF;
END;
$rename$;

DO $rename$
BEGIN
    IF to_regprocedure('public.claim_stripe_subscription_checkout_unchecked(uuid,text,text)') IS NULL THEN
        ALTER FUNCTION public.claim_stripe_subscription_checkout(uuid,text,text)
            RENAME TO claim_stripe_subscription_checkout_unchecked;
    END IF;
END;
$rename$;

CREATE OR REPLACE FUNCTION public.claim_stripe_subscription_checkout(
    p_account_id uuid, p_plan_key text, p_price_id text
) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.credit_accounts
               WHERE account_id = p_account_id
                 AND subscription_provider = 'appstore') THEN
        RETURN jsonb_build_object('status', 'subscription_exists');
    END IF;
    RETURN public.claim_stripe_subscription_checkout_unchecked(
        p_account_id, p_plan_key, p_price_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.atomic_revoke_subscription(
    p_account_id uuid, p_provider text, p_original_transaction_id text,
    p_observed_expires_at timestamptz
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_owner uuid;
BEGIN
    IF p_account_id IS NULL OR p_provider IS NULL
       OR p_provider <> 'appstore' OR NULLIF(p_original_transaction_id, '') IS NULL
       OR p_observed_expires_at IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_request');
    END IF;
    SELECT account_id INTO v_owner FROM public.appstore_subscription_owners
    WHERE provider = p_provider AND original_transaction_id = p_original_transaction_id;
    IF v_owner IS NOT NULL AND v_owner <> p_account_id THEN
        RETURN jsonb_build_object('success', false,
            'error', 'subscription_claimed_by_other_account');
    END IF;
    INSERT INTO public.credit_accounts (account_id, tier)
    VALUES (p_account_id, 'free') ON CONFLICT (account_id) DO NOTHING;
    PERFORM 1 FROM public.credit_accounts WHERE account_id = p_account_id FOR UPDATE;
    INSERT INTO public.subscription_settlement_fences
        (provider, original_transaction_id, expires_through)
    VALUES (p_provider, p_original_transaction_id, p_observed_expires_at)
    ON CONFLICT (provider, original_transaction_id) DO UPDATE
    SET expires_through = GREATEST(
        public.subscription_settlement_fences.expires_through,
        EXCLUDED.expires_through);
    RETURN public.atomic_revoke_subscription_unchecked(
        p_account_id, p_provider, p_original_transaction_id, p_observed_expires_at);
END;
$$;

DO $rename$
BEGIN
    IF to_regprocedure('public.atomic_apply_subscription_renewal_unchecked(uuid,text,integer,text,text,text,text,timestamptz,text,text,uuid)') IS NULL THEN
        ALTER FUNCTION public.atomic_apply_subscription_renewal(
            uuid,text,integer,text,text,text,text,timestamptz,text,text,uuid)
            RENAME TO atomic_apply_subscription_renewal_unchecked;
    END IF;
END;
$rename$;

CREATE OR REPLACE FUNCTION public.atomic_apply_subscription_renewal(
    p_account_id uuid, p_tier text, p_monthly_total integer, p_provider text,
    p_product_id text, p_transaction_id text, p_original_transaction_id text,
    p_expires_at timestamptz, p_idempotency_key text,
    p_environment text DEFAULT NULL, p_app_account_token uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_account record; v_result jsonb;
BEGIN
    IF p_account_id IS NULL OR p_provider NOT IN ('appstore', 'stripe')
       OR NULLIF(p_original_transaction_id, '') IS NULL
       OR p_expires_at IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_request');
    END IF;
    INSERT INTO public.credit_accounts (account_id, tier)
    VALUES (p_account_id, 'free') ON CONFLICT (account_id) DO NOTHING;
    SELECT stripe_subscription_id, stripe_subscription_status, subscription_provider,
           subscription_expires_at INTO v_account
    FROM public.credit_accounts WHERE account_id = p_account_id FOR UPDATE;
    IF p_provider = 'stripe' THEN
        IF EXISTS (SELECT 1 FROM public.stripe_subscription_terminals
                   WHERE subscription_id = p_original_transaction_id) THEN
            RETURN jsonb_build_object('success', true, 'duplicate', true, 'status', 'terminated');
        END IF;
        IF v_account.stripe_subscription_id IS DISTINCT FROM p_original_transaction_id THEN
            RETURN jsonb_build_object('success', false, 'error', 'subscription_unbound');
        END IF;
    ELSIF v_account.stripe_subscription_id IS NOT NULL
          AND COALESCE(v_account.stripe_subscription_status, '') NOT IN
              ('canceled', 'incomplete_expired') THEN
        RETURN jsonb_build_object('success', false, 'error', 'provider_conflict');
    END IF;
    IF EXISTS (SELECT 1 FROM public.subscription_settlement_fences
               WHERE provider = p_provider
                 AND original_transaction_id = p_original_transaction_id
                 AND expires_through >= p_expires_at) THEN
        RETURN jsonb_build_object('success', true, 'duplicate', true, 'status', 'settled');
    END IF;
    IF v_account.subscription_provider IS NOT NULL
       AND v_account.subscription_provider <> p_provider
       AND v_account.subscription_expires_at > NOW() THEN
        RETURN jsonb_build_object('success', false, 'error', 'provider_conflict');
    END IF;
    IF p_expires_at <= NOW() OR (v_account.subscription_provider = p_provider
       AND v_account.subscription_expires_at >= p_expires_at) THEN
        RETURN jsonb_build_object('success', true, 'duplicate', true, 'status', 'stale');
    END IF;
    v_result := public.atomic_apply_subscription_renewal_unchecked(
        p_account_id, p_tier, p_monthly_total, p_provider, p_product_id,
        p_transaction_id, p_original_transaction_id, p_expires_at,
        p_idempotency_key, p_environment, p_app_account_token);
    IF p_provider = 'stripe' AND v_result->>'success' = 'true'
       AND COALESCE(v_result->>'duplicate', 'false') = 'false' THEN
        UPDATE public.credit_accounts
        SET stripe_subscription_status = 'active', payment_status = 'active'
        WHERE account_id = p_account_id AND stripe_subscription_id = p_original_transaction_id;
    END IF;
    RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.record_subscription_settlement() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.reject_settled_apple_grant() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_revoke_subscription(
    uuid,text,text,timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.claim_stripe_subscription_checkout(
    uuid,text,text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_apply_subscription_renewal(
    uuid,text,integer,text,text,text,text,timestamptz,text,text,uuid) FROM PUBLIC;
DO $permissions$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        EXECUTE 'GRANT SELECT, INSERT, UPDATE ON public.subscription_settlement_fences TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_revoke_subscription(uuid,text,text,timestamptz) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.claim_stripe_subscription_checkout(uuid,text,text) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_apply_subscription_renewal(uuid,text,integer,text,text,text,text,timestamptz,text,text,uuid) TO service_role';
    END IF;
END;
$permissions$;

NOTIFY pgrst, 'reload schema';
