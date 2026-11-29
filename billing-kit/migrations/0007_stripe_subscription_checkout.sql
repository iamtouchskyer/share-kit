-- One live Stripe subscription Checkout per billing account. A claimed attempt
-- survives API crashes, and retries reuse its Stripe idempotency key.
CREATE TABLE IF NOT EXISTS public.stripe_subscription_checkouts (
    account_id UUID PRIMARY KEY,
    attempt_id UUID NOT NULL UNIQUE,
    plan_key TEXT NOT NULL,
    price_id TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN
        ('creating', 'ready', 'completed', 'canceled', 'expired', 'failed', 'manual_review')),
    session_id TEXT UNIQUE,
    subscription_id TEXT,
    checkout_url TEXT,
    stripe_expires_at TIMESTAMPTZ,
    claim_until TIMESTAMPTZ NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.stripe_subscription_checkouts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.stripe_subscription_checkouts FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.claim_stripe_subscription_checkout(
    p_account_id UUID, p_plan_key TEXT, p_price_id TEXT
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_account RECORD;
    v_attempt public.stripe_subscription_checkouts%ROWTYPE;
    v_new_id UUID;
BEGIN
    IF p_account_id IS NULL OR NULLIF(p_plan_key, '') IS NULL
       OR NULLIF(p_price_id, '') IS NULL THEN
        RETURN jsonb_build_object('status', 'invalid_request');
    END IF;
    SELECT stripe_subscription_id, stripe_subscription_status, tier,
           subscription_provider, subscription_expires_at INTO v_account
    FROM public.credit_accounts WHERE account_id = p_account_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('status', 'account_not_found');
    END IF;
    IF NULLIF(v_account.stripe_subscription_id, '') IS NOT NULL
       AND COALESCE(v_account.stripe_subscription_status, '') NOT IN
           ('canceled', 'incomplete_expired') THEN
        RETURN jsonb_build_object('status', 'subscription_exists');
    END IF;
    IF v_account.subscription_provider IS NOT NULL
       AND COALESCE(v_account.tier, 'free') <> 'free'
       AND (v_account.subscription_expires_at IS NULL
            OR v_account.subscription_expires_at > NOW()) THEN
        RETURN jsonb_build_object('status', 'subscription_exists');
    END IF;

    SELECT * INTO v_attempt FROM public.stripe_subscription_checkouts
    WHERE account_id = p_account_id FOR UPDATE;
    IF FOUND THEN
        IF v_attempt.status IN ('manual_review', 'completed') THEN
            RETURN jsonb_build_object('status', v_attempt.status);
        END IF;
        IF v_attempt.status IN ('creating', 'ready')
           AND (v_attempt.plan_key <> p_plan_key OR v_attempt.price_id <> p_price_id) THEN
            RETURN jsonb_build_object('status', 'in_progress');
        END IF;
        IF v_attempt.status = 'ready' THEN
            IF v_attempt.stripe_expires_at <= NOW() THEN
                RETURN jsonb_build_object('status', 'needs_check',
                    'attempt_id', v_attempt.attempt_id,
                    'session_id', v_attempt.session_id);
            END IF;
            RETURN jsonb_build_object('status', 'ready',
                'attempt_id', v_attempt.attempt_id,
                'checkout_url', v_attempt.checkout_url);
        END IF;
        IF v_attempt.status = 'creating' THEN
            IF v_attempt.created_at <= NOW() - INTERVAL '23 hours' THEN
                UPDATE public.stripe_subscription_checkouts
                SET status = 'manual_review', updated_at = NOW()
                WHERE account_id = p_account_id;
                RETURN jsonb_build_object('status', 'manual_review');
            END IF;
            IF v_attempt.claim_until > NOW() THEN
                RETURN jsonb_build_object('status', 'in_progress');
            END IF;
            UPDATE public.stripe_subscription_checkouts
            SET claim_until = NOW() + INTERVAL '45 seconds', updated_at = NOW()
            WHERE account_id = p_account_id;
            RETURN jsonb_build_object('status', 'create',
                'attempt_id', v_attempt.attempt_id, 'duplicate', true);
        END IF;
    END IF;

    v_new_id := gen_random_uuid();
    INSERT INTO public.stripe_subscription_checkouts (
        account_id, attempt_id, plan_key, price_id, status, claim_until
    ) VALUES (
        p_account_id, v_new_id, p_plan_key, p_price_id, 'creating',
        NOW() + INTERVAL '45 seconds'
    ) ON CONFLICT (account_id) DO UPDATE SET
        attempt_id = EXCLUDED.attempt_id, plan_key = EXCLUDED.plan_key,
        price_id = EXCLUDED.price_id, status = 'creating',
        session_id = NULL, subscription_id = NULL,
        checkout_url = NULL, stripe_expires_at = NULL,
        claim_until = EXCLUDED.claim_until, created_at = NOW(), updated_at = NOW();
    RETURN jsonb_build_object('status', 'create', 'attempt_id', v_new_id,
        'duplicate', false);
END;
$$;

CREATE OR REPLACE FUNCTION public.record_stripe_subscription_checkout(
    p_account_id UUID, p_attempt_id UUID, p_session_id TEXT,
    p_checkout_url TEXT, p_expires_at BIGINT
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_attempt public.stripe_subscription_checkouts%ROWTYPE;
BEGIN
    SELECT * INTO v_attempt FROM public.stripe_subscription_checkouts
    WHERE account_id = p_account_id FOR UPDATE;
    IF NOT FOUND OR v_attempt.attempt_id IS DISTINCT FROM p_attempt_id THEN
        RETURN jsonb_build_object('success', false, 'error', 'attempt_mismatch');
    END IF;
    IF v_attempt.status = 'ready' AND v_attempt.session_id = p_session_id THEN
        RETURN jsonb_build_object('success', true, 'duplicate', true);
    END IF;
    IF v_attempt.status <> 'creating' OR NULLIF(p_session_id, '') IS NULL
       OR NULLIF(p_checkout_url, '') IS NULL OR p_expires_at IS NULL
       OR p_expires_at <= EXTRACT(EPOCH FROM NOW()) THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_session');
    END IF;
    UPDATE public.stripe_subscription_checkouts
    SET status = 'ready', session_id = p_session_id,
        checkout_url = p_checkout_url, stripe_expires_at = to_timestamp(p_expires_at),
        updated_at = NOW()
    WHERE account_id = p_account_id;
    RETURN jsonb_build_object('success', true, 'duplicate', false);
END;
$$;

CREATE OR REPLACE FUNCTION public.finish_stripe_subscription_checkout(
    p_account_id UUID, p_attempt_id UUID, p_session_id TEXT, p_status TEXT,
    p_subscription_id TEXT
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_attempt public.stripe_subscription_checkouts%ROWTYPE;
BEGIN
    IF p_status IS NULL OR p_status NOT IN ('completed', 'expired', 'failed')
       OR (p_status = 'completed' AND NULLIF(p_subscription_id, '') IS NULL) THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_status');
    END IF;
    SELECT * INTO v_attempt FROM public.stripe_subscription_checkouts
    WHERE account_id = p_account_id FOR UPDATE;
    IF NOT FOUND OR v_attempt.attempt_id IS DISTINCT FROM p_attempt_id
       OR v_attempt.session_id IS DISTINCT FROM p_session_id THEN
        RETURN jsonb_build_object('success', false, 'error', 'attempt_mismatch');
    END IF;
    IF v_attempt.status = p_status THEN
        IF p_status = 'completed'
           AND v_attempt.subscription_id IS DISTINCT FROM p_subscription_id THEN
            RETURN jsonb_build_object('success', false, 'error', 'subscription_mismatch');
        END IF;
        RETURN jsonb_build_object('success', true, 'duplicate', true);
    END IF;
    IF v_attempt.status = 'completed' AND p_status IN ('expired', 'failed') THEN
        RETURN jsonb_build_object('success', true, 'duplicate', true);
    END IF;
    IF v_attempt.status <> 'ready' THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_transition');
    END IF;
    UPDATE public.stripe_subscription_checkouts
    SET status = p_status, subscription_id = p_subscription_id,
        updated_at = NOW() WHERE account_id = p_account_id;
    RETURN jsonb_build_object('success', true, 'duplicate', false);
END;
$$;

CREATE OR REPLACE FUNCTION public.close_stripe_subscription(
    p_account_id UUID, p_subscription_id TEXT
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_account RECORD;
    v_is_stripe BOOLEAN;
BEGIN
    IF NULLIF(p_subscription_id, '') IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_subscription');
    END IF;
    SELECT stripe_subscription_id, subscription_provider, provider
    INTO v_account FROM public.credit_accounts
    WHERE account_id = p_account_id FOR UPDATE;
    IF NOT FOUND OR v_account.stripe_subscription_id IS DISTINCT FROM p_subscription_id THEN
        RETURN jsonb_build_object('success', true, 'stale', true);
    END IF;
    v_is_stripe := COALESCE(v_account.subscription_provider, v_account.provider, 'stripe') = 'stripe';
    UPDATE public.stripe_subscription_checkouts
    SET status = 'canceled', updated_at = NOW()
    WHERE account_id = p_account_id AND subscription_id = p_subscription_id
      AND status = 'completed';
    UPDATE public.credit_accounts
    SET tier = CASE WHEN v_is_stripe THEN 'free' ELSE tier END,
        provider = CASE WHEN v_is_stripe THEN 'stripe' ELSE provider END,
        subscription_provider = CASE WHEN v_is_stripe THEN NULL ELSE subscription_provider END,
        stripe_subscription_status = 'canceled', stripe_subscription_id = NULL,
        plan_type = CASE WHEN v_is_stripe THEN NULL ELSE plan_type END,
        payment_status = CASE WHEN v_is_stripe THEN 'none' ELSE payment_status END,
        updated_at = NOW()
    WHERE account_id = p_account_id;
    RETURN jsonb_build_object('success', true, 'stale', false);
END;
$$;

REVOKE ALL ON FUNCTION public.claim_stripe_subscription_checkout(UUID, TEXT, TEXT)
    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_stripe_subscription_checkout(UUID, UUID, TEXT, TEXT, BIGINT)
    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.finish_stripe_subscription_checkout(UUID, UUID, TEXT, TEXT, TEXT)
    FROM PUBLIC;
REVOKE ALL ON FUNCTION public.close_stripe_subscription(UUID, TEXT)
    FROM PUBLIC;
DO $permissions$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        EXECUTE 'GRANT SELECT, INSERT, UPDATE ON public.stripe_subscription_checkouts TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.claim_stripe_subscription_checkout(UUID, TEXT, TEXT) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.record_stripe_subscription_checkout(UUID, UUID, TEXT, TEXT, BIGINT) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.finish_stripe_subscription_checkout(UUID, UUID, TEXT, TEXT, TEXT) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.close_stripe_subscription(UUID, TEXT) TO service_role';
    END IF;
END;
$permissions$;
