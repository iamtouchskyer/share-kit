-- billing-kit 0.2: rolling daily-credit expiry, refunds, and StoreKit grants.
-- Append-only migration. 0001 remains unchanged.

ALTER TABLE public.credit_accounts
    ADD COLUMN IF NOT EXISTS daily_credit_anchor date;

-- ============================================================================
-- ROLLING SEVEN-DAY DAILY-CREDIT EXPIRY
-- ============================================================================

DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public'
          AND table_name = 'daily_credit_expiry_tracking'
          AND column_name = 'week_start'
    ) AND NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public'
          AND table_name = 'daily_credit_expiry_tracking'
          AND column_name = 'cycle_start'
    ) THEN
        ALTER TABLE public.daily_credit_expiry_tracking
            RENAME COLUMN week_start TO cycle_start;
    END IF;
END;
$$;

CREATE TABLE IF NOT EXISTS public.daily_credit_expiry_tracking (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    account_id uuid NOT NULL,
    cycle_start date NOT NULL,
    credits_expired integer NOT NULL DEFAULT 0 CHECK (credits_expired >= 0),
    previous_balance integer,
    new_balance integer,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (account_id, cycle_start)
);

CREATE INDEX IF NOT EXISTS idx_daily_credit_expiry_account_cycle
    ON public.daily_credit_expiry_tracking (account_id, cycle_start);

-- Clear daily credits once the account's own seven-day window has elapsed.
-- The first daily grant establishes the anchor; later cycles re-anchor only
-- when expiry runs. ISO calendar weeks are deliberately not used.
CREATE OR REPLACE FUNCTION public.atomic_expire_daily_credits(
    p_account_id uuid
) RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_today date := (NOW() AT TIME ZONE 'UTC')::date;
    v_account record;
    v_cycle_start date;
    v_expired integer := 0;
    v_new_balance integer;
BEGIN
    SELECT *
    INTO v_account
    FROM public.credit_accounts
    WHERE account_id = p_account_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;

    v_cycle_start := COALESCE(
        v_account.daily_credit_anchor,
        (v_account.last_daily_refresh AT TIME ZONE 'UTC')::date,
        v_today
    );

    IF v_account.daily_credit_anchor IS NULL THEN
        UPDATE public.credit_accounts
        SET daily_credit_anchor = v_cycle_start,
            updated_at = NOW()
        WHERE account_id = p_account_id;
    END IF;

    IF v_today < v_cycle_start + 7 THEN
        RETURN jsonb_build_object(
            'success', true,
            'duplicate', false,
            'expired', 0,
            'cycle_start', v_cycle_start,
            'new_balance', v_account.balance
        );
    END IF;

    v_expired := COALESCE(v_account.credits_daily, 0);

    UPDATE public.credit_accounts
    SET credits_daily = 0,
        daily_credit_anchor = v_today,
        balance = COALESCE(credits_event, 0)
                  + 0
                  + (COALESCE(credits_monthly_total, 0)
                     - COALESCE(credits_monthly_used, 0))
                  + COALESCE(credits_purchased, 0)
                  + COALESCE(credits_free, 0),
        updated_at = NOW()
    WHERE account_id = p_account_id
    RETURNING balance INTO v_new_balance;

    INSERT INTO public.daily_credit_expiry_tracking (
        account_id, cycle_start, credits_expired, previous_balance, new_balance
    ) VALUES (
        p_account_id, v_cycle_start, v_expired, v_account.balance, v_new_balance
    )
    ON CONFLICT (account_id, cycle_start) DO NOTHING;

    IF v_expired > 0 THEN
        INSERT INTO public.credit_ledger (
            account_id,
            amount,
            balance_after,
            type,
            description,
            idempotency_key,
            from_daily,
            metadata
        ) VALUES (
            p_account_id,
            -v_expired,
            v_new_balance,
            'expiry',
            'Seven-day daily-credit expiry',
            'daily_expire:' || p_account_id::text || ':' || v_cycle_start::text,
            v_expired,
            jsonb_build_object(
                'source', 'daily',
                'cycle_start', v_cycle_start,
                'expired', v_expired
            )
        );
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'duplicate', false,
        'expired', v_expired,
        'cycle_start', v_cycle_start,
        'new_balance', v_new_balance
    );
END;
$$;

-- Accumulate one grant per UTC day. The first grant starts this account's
-- rolling seven-day anchor; no Monday reset is applied.
CREATE OR REPLACE FUNCTION public.atomic_refresh_daily_credits(
    p_account_id uuid,
    p_daily_amount integer
) RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_today date := (NOW() AT TIME ZONE 'UTC')::date;
    v_claimed uuid;
    v_current_daily integer;
    v_new_balance integer;
    v_ledger_id uuid;
BEGIN
    IF p_daily_amount < 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_amount');
    END IF;

    -- Keep the invariant inside the function even if a caller forgets the
    -- explicit application-layer expire step.
    PERFORM public.atomic_expire_daily_credits(p_account_id);

    INSERT INTO public.daily_refresh_tracking (account_id, refresh_date, credits_refreshed)
    VALUES (p_account_id, v_today, p_daily_amount)
    ON CONFLICT (account_id, refresh_date) DO NOTHING
    RETURNING id INTO v_claimed;

    IF v_claimed IS NULL THEN
        SELECT balance INTO v_new_balance
        FROM public.credit_accounts
        WHERE account_id = p_account_id;

        RETURN jsonb_build_object(
            'success', true,
            'duplicate', true,
            'new_balance', COALESCE(v_new_balance, 0)
        );
    END IF;

    UPDATE public.credit_accounts
    SET credits_daily = COALESCE(credits_daily, 0) + p_daily_amount,
        balance = COALESCE(credits_event, 0)
                  + COALESCE(credits_daily, 0) + p_daily_amount
                  + (COALESCE(credits_monthly_total, 0)
                     - COALESCE(credits_monthly_used, 0))
                  + COALESCE(credits_purchased, 0)
                  + COALESCE(credits_free, 0),
        daily_credit_anchor = COALESCE(daily_credit_anchor, v_today),
        last_daily_refresh = NOW(),
        updated_at = NOW()
    WHERE account_id = p_account_id
    RETURNING credits_daily, balance INTO v_current_daily, v_new_balance;

    IF NOT FOUND THEN
        DELETE FROM public.daily_refresh_tracking WHERE id = v_claimed;
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;

    INSERT INTO public.credit_ledger (
        account_id, amount, balance_after, type, description,
        idempotency_key, from_daily, metadata
    ) VALUES (
        p_account_id,
        p_daily_amount,
        v_new_balance,
        'daily_grant',
        'Daily credit grant',
        'daily_grant:' || p_account_id::text || ':' || v_today::text,
        p_daily_amount,
        jsonb_build_object('source', 'daily', 'grant_date', v_today)
    )
    RETURNING id INTO v_ledger_id;

    RETURN jsonb_build_object(
        'success', true,
        'duplicate', false,
        'daily_amount', p_daily_amount,
        'credits_daily', v_current_daily,
        'new_balance', v_new_balance,
        'ledger_id', v_ledger_id
    );
END;
$$;

-- ============================================================================
-- BUCKET-PRESERVING REFUND
-- ============================================================================

-- Reverse the exact deduction breakdown. Monthly refunds reduce
-- credits_monthly_used instead of creating a second monthly allocation.
CREATE OR REPLACE FUNCTION public.atomic_refund_credits(
    p_account_id uuid,
    p_from_event integer,
    p_from_daily integer,
    p_from_monthly integer,
    p_from_purchased integer,
    p_from_free integer,
    p_description text,
    p_idempotency_key text
) RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_account record;
    v_amount integer;
    v_new_balance integer;
    v_ledger_id uuid;
BEGIN
    IF p_idempotency_key IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.credit_ledger
        WHERE idempotency_key = p_idempotency_key
    ) THEN
        SELECT balance INTO v_new_balance
        FROM public.credit_accounts
        WHERE account_id = p_account_id;
        RETURN jsonb_build_object(
            'success', true,
            'duplicate', true,
            'new_balance', COALESCE(v_new_balance, 0)
        );
    END IF;

    IF LEAST(
        COALESCE(p_from_event, 0),
        COALESCE(p_from_daily, 0),
        COALESCE(p_from_monthly, 0),
        COALESCE(p_from_purchased, 0),
        COALESCE(p_from_free, 0)
    ) < 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_amount');
    END IF;

    v_amount := COALESCE(p_from_event, 0)
                + COALESCE(p_from_daily, 0)
                + COALESCE(p_from_monthly, 0)
                + COALESCE(p_from_purchased, 0)
                + COALESCE(p_from_free, 0);
    IF v_amount <= 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_amount');
    END IF;

    SELECT * INTO v_account
    FROM public.credit_accounts
    WHERE account_id = p_account_id
    FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;

    UPDATE public.credit_accounts
    SET credits_event = COALESCE(credits_event, 0) + COALESCE(p_from_event, 0),
        credits_daily = COALESCE(credits_daily, 0) + COALESCE(p_from_daily, 0),
        credits_monthly_used = GREATEST(
            COALESCE(credits_monthly_used, 0) - COALESCE(p_from_monthly, 0),
            0
        ),
        credits_purchased = COALESCE(credits_purchased, 0) + COALESCE(p_from_purchased, 0),
        credits_free = COALESCE(credits_free, 0) + COALESCE(p_from_free, 0),
        balance = COALESCE(credits_event, 0) + COALESCE(p_from_event, 0)
                  + COALESCE(credits_daily, 0) + COALESCE(p_from_daily, 0)
                  + (COALESCE(credits_monthly_total, 0)
                     - GREATEST(
                         COALESCE(credits_monthly_used, 0)
                         - COALESCE(p_from_monthly, 0), 0
                     ))
                  + COALESCE(credits_purchased, 0) + COALESCE(p_from_purchased, 0)
                  + COALESCE(credits_free, 0) + COALESCE(p_from_free, 0),
        updated_at = NOW()
    WHERE account_id = p_account_id
    RETURNING balance INTO v_new_balance;

    INSERT INTO public.credit_ledger (
        account_id, amount, balance_after, type, description,
        idempotency_key, from_event, from_daily, from_monthly,
        from_purchased, from_free, metadata
    ) VALUES (
        p_account_id, v_amount, v_new_balance, 'refund', p_description,
        p_idempotency_key,
        COALESCE(p_from_event, 0), COALESCE(p_from_daily, 0),
        COALESCE(p_from_monthly, 0), COALESCE(p_from_purchased, 0),
        COALESCE(p_from_free, 0),
        jsonb_build_object(
            'refund_breakdown', jsonb_build_object(
                'from_event', COALESCE(p_from_event, 0),
                'from_daily', COALESCE(p_from_daily, 0),
                'from_monthly', COALESCE(p_from_monthly, 0),
                'from_purchased', COALESCE(p_from_purchased, 0),
                'from_free', COALESCE(p_from_free, 0)
            )
        )
    )
    RETURNING id INTO v_ledger_id;

    RETURN jsonb_build_object(
        'success', true,
        'duplicate', false,
        'ledger_id', v_ledger_id,
        'new_balance', v_new_balance,
        'amount_added', v_amount
    );
END;
$$;

-- ============================================================================
-- APP STORE TRANSACTION OWNERSHIP
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.appstore_transactions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    environment text NOT NULL,
    transaction_id text NOT NULL,
    account_id uuid NOT NULL,
    app_account_token uuid NOT NULL,
    product_id text NOT NULL,
    original_transaction_id text,
    kind text NOT NULL CHECK (kind IN ('consumable', 'subscription')),
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (transaction_id)
);

CREATE INDEX IF NOT EXISTS idx_appstore_transactions_account
    ON public.appstore_transactions (account_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.appstore_subscription_owners (
    provider text NOT NULL,
    original_transaction_id text NOT NULL,
    account_id uuid NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (provider, original_transaction_id)
);

-- Grant a consumable exactly once globally. The transaction id remains
-- unspendable by every other account even if the app is reinstalled.
CREATE OR REPLACE FUNCTION public.atomic_grant_appstore_credits(
    p_account_id uuid,
    p_app_account_token uuid,
    p_environment text,
    p_credits integer,
    p_transaction_id text,
    p_product_id text,
    p_description text
) RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_claim_id uuid;
    v_owner uuid;
    v_claimed_account uuid;
    v_new_balance integer;
    v_ledger_id uuid;
    v_debt_row RECORD;
BEGIN
    IF p_credits <= 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_amount');
    END IF;

    INSERT INTO public.appstore_transactions (
        environment, transaction_id, account_id, app_account_token,
        product_id, original_transaction_id, kind
    ) VALUES (
        p_environment, p_transaction_id, p_account_id, p_app_account_token,
        p_product_id, NULL, 'consumable'
    )
    ON CONFLICT (transaction_id) DO NOTHING
    RETURNING id INTO v_claim_id;

    IF v_claim_id IS NULL THEN
        SELECT account_id
        INTO v_owner
        FROM public.appstore_transactions
        WHERE transaction_id = p_transaction_id;

        IF v_owner IS DISTINCT FROM p_account_id THEN
            RETURN jsonb_build_object(
                'success', false,
                'error', 'transaction_claimed_by_other_account'
            );
        END IF;

        SELECT balance INTO v_new_balance
        FROM public.credit_accounts
        WHERE account_id = p_account_id;
        RETURN jsonb_build_object(
            'success', true,
            'duplicate', true,
            'new_balance', COALESCE(v_new_balance, 0)
        );
    END IF;

    UPDATE public.credit_accounts
    SET credits_purchased = COALESCE(credits_purchased, 0) + p_credits,
        balance = balance + p_credits,
        updated_at = NOW()
    WHERE account_id = p_account_id
    RETURNING balance INTO v_new_balance;

    IF NOT FOUND THEN
        INSERT INTO public.credit_accounts (
            account_id, tier, credits_purchased, balance
        ) VALUES (p_account_id, 'free', p_credits, p_credits)
        ON CONFLICT (account_id) DO UPDATE
        SET credits_purchased = credit_accounts.credits_purchased + p_credits,
            balance = credit_accounts.balance + p_credits
        RETURNING balance INTO v_new_balance;
    END IF;

    INSERT INTO public.credit_ledger (
        account_id, amount, balance_after, type, description,
        idempotency_key, from_purchased, metadata
    ) VALUES (
        p_account_id, p_credits, v_new_balance, 'purchase', p_description,
        'apple_addon:' || p_environment || ':' || p_transaction_id,
        p_credits,
        jsonb_build_object(
            'provider', 'appstore',
            'environment', p_environment,
            'transaction_id', p_transaction_id,
            'product_id', p_product_id,
            'app_account_token', p_app_account_token
        )
    )
    RETURNING id INTO v_ledger_id;

    -- The debt closed loop: new credits pay down outstanding App Store
    -- refund debt (oldest first), always inside THIS grant's transaction.
    -- A settle only touches the purchased bucket this grant just credited,
    -- and an account with an open debt cannot spend (the atomic_use_credits
    -- gate), so paying at grant time is the only way the debt clears.
    IF public.appstore_debt_outstanding(p_account_id) THEN
        FOR v_debt_row IN
            SELECT notification_uuid FROM public.appstore_refunds
            WHERE account_id = p_account_id
              AND decision = 'debt' AND debt_amount > 0
              AND settled_at IS NULL
            ORDER BY created_at
        LOOP
            PERFORM public.appstore_settle_one_debt(v_debt_row.notification_uuid);
        END LOOP;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'duplicate', false,
        'ledger_id', v_ledger_id,
        'new_balance', (SELECT COALESCE(balance, 0)
                        FROM public.credit_accounts
                        WHERE account_id = p_account_id)
    );
END;
$$;

-- ============================================================================
-- SUBSCRIPTION FIRST-PURCHASE / RENEWAL GRANT
-- ============================================================================

ALTER TABLE public.credit_accounts
    ADD COLUMN IF NOT EXISTS subscription_provider text,
    ADD COLUMN IF NOT EXISTS subscription_product_id text,
    ADD COLUMN IF NOT EXISTS subscription_original_transaction_id text,
    ADD COLUMN IF NOT EXISTS subscription_expires_at timestamptz;

CREATE TABLE IF NOT EXISTS public.subscription_grants (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    account_id uuid NOT NULL,
    provider text NOT NULL,
    product_id text NOT NULL,
    original_transaction_id text NOT NULL,
    transaction_id text NOT NULL,
    tier text NOT NULL,
    monthly_total integer NOT NULL CHECK (monthly_total >= 0),
    expires_at timestamptz,
    idempotency_key text NOT NULL UNIQUE,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (provider, original_transaction_id, transaction_id)
);

CREATE INDEX IF NOT EXISTS idx_subscription_grants_account
    ON public.subscription_grants (account_id, created_at DESC);

-- Apply one verified subscription transaction. A transaction and its
-- original_transaction_id chain can belong to exactly one account.
CREATE OR REPLACE FUNCTION public.atomic_apply_subscription_renewal(
    p_account_id uuid,
    p_tier text,
    p_monthly_total integer,
    p_provider text,
    p_product_id text,
    p_transaction_id text,
    p_original_transaction_id text,
    p_expires_at timestamptz,
    p_idempotency_key text,
    p_environment text DEFAULT NULL,
    p_app_account_token uuid DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_claim_id uuid;
    v_owner uuid;
    v_subscription_claim_id uuid;
    v_old_total integer;
    v_old_used integer;
    v_new_balance integer;
    v_ledger_id uuid;
BEGIN
    IF p_monthly_total < 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_amount');
    END IF;

    IF p_provider = 'appstore' THEN
        IF p_environment IS NULL OR p_app_account_token IS NULL THEN
            RETURN jsonb_build_object('success', false, 'error', 'missing_appstore_binding');
        END IF;

        INSERT INTO public.appstore_transactions (
            environment, transaction_id, account_id, app_account_token,
            product_id, original_transaction_id, kind
        ) VALUES (
            p_environment, p_transaction_id, p_account_id, p_app_account_token,
            p_product_id, p_original_transaction_id, 'subscription'
        )
        ON CONFLICT (transaction_id) DO NOTHING
        RETURNING id INTO v_claim_id;

        IF v_claim_id IS NULL THEN
            SELECT account_id INTO v_owner
            FROM public.appstore_transactions
            WHERE transaction_id = p_transaction_id;

            IF v_owner IS DISTINCT FROM p_account_id THEN
                RETURN jsonb_build_object(
                    'success', false,
                    'error', 'transaction_claimed_by_other_account'
                );
            END IF;
        END IF;

        INSERT INTO public.appstore_subscription_owners (
            provider, original_transaction_id, account_id
        ) VALUES (
            p_provider, p_original_transaction_id, p_account_id
        )
        ON CONFLICT (provider, original_transaction_id) DO NOTHING;

        SELECT account_id INTO v_owner
        FROM public.appstore_subscription_owners
        WHERE provider = p_provider
          AND original_transaction_id = p_original_transaction_id;

        IF v_owner IS DISTINCT FROM p_account_id THEN
            RETURN jsonb_build_object(
                'success', false,
                'error', 'subscription_claimed_by_other_account'
            );
        END IF;
    END IF;

    INSERT INTO public.subscription_grants (
        account_id, provider, product_id, original_transaction_id,
        transaction_id, tier, monthly_total, expires_at, idempotency_key
    ) VALUES (
        p_account_id, p_provider, p_product_id, p_original_transaction_id,
        p_transaction_id, p_tier, p_monthly_total, p_expires_at,
        p_idempotency_key
    )
    ON CONFLICT (provider, original_transaction_id, transaction_id) DO NOTHING
    RETURNING id INTO v_subscription_claim_id;

    IF v_subscription_claim_id IS NULL THEN
        SELECT account_id INTO v_owner
        FROM public.subscription_grants
        WHERE provider = p_provider
          AND original_transaction_id = p_original_transaction_id
          AND transaction_id = p_transaction_id;

        IF v_owner IS DISTINCT FROM p_account_id THEN
            RETURN jsonb_build_object(
                'success', false,
                'error', 'subscription_claimed_by_other_account'
            );
        END IF;

        SELECT balance INTO v_new_balance
        FROM public.credit_accounts
        WHERE account_id = p_account_id;

        RETURN jsonb_build_object(
            'success', true,
            'duplicate', true,
            'new_balance', COALESCE(v_new_balance, 0),
            'tier', p_tier
        );
    END IF;

    INSERT INTO public.credit_accounts (account_id, tier, provider)
    VALUES (p_account_id, p_tier, p_provider)
    ON CONFLICT (account_id) DO NOTHING;

    SELECT credits_monthly_total, credits_monthly_used
    INTO v_old_total, v_old_used
    FROM public.credit_accounts
    WHERE account_id = p_account_id
    FOR UPDATE;

    UPDATE public.credit_accounts
    SET tier = p_tier,
        provider = p_provider,
        subscription_provider = p_provider,
        subscription_product_id = p_product_id,
        subscription_original_transaction_id = p_original_transaction_id,
        subscription_expires_at = p_expires_at,
        credits_monthly_total = p_monthly_total,
        credits_monthly_used = 0,
        balance = COALESCE(credits_event, 0)
                  + COALESCE(credits_daily, 0)
                  + p_monthly_total
                  + COALESCE(credits_purchased, 0)
                  + COALESCE(credits_free, 0),
        last_monthly_reset = NOW(),
        updated_at = NOW()
    WHERE account_id = p_account_id
    RETURNING balance INTO v_new_balance;

    INSERT INTO public.credit_ledger (
        account_id, amount, balance_after, type, description,
        idempotency_key, from_monthly, metadata
    ) VALUES (
        p_account_id,
        p_monthly_total - (COALESCE(v_old_total, 0) - COALESCE(v_old_used, 0)),
        v_new_balance,
        'renewal',
        'App Store subscription grant',
        p_idempotency_key,
        p_monthly_total,
        jsonb_build_object(
            'provider', p_provider,
            'product_id', p_product_id,
            'transaction_id', p_transaction_id,
            'original_transaction_id', p_original_transaction_id,
            'expires_at', p_expires_at,
            'tier', p_tier,
            'environment', p_environment,
            'app_account_token', p_app_account_token
        )
    )
    RETURNING id INTO v_ledger_id;

    RETURN jsonb_build_object(
        'success', true,
        'duplicate', false,
        'ledger_id', v_ledger_id,
        'new_balance', v_new_balance,
        'tier', p_tier,
        'monthly_total', p_monthly_total
    );
END;
$$;

-- ============================================================================
-- PRIVILEGE HARDENING
-- ============================================================================

ALTER TABLE public.credit_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.credit_ledger ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.daily_refresh_tracking ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.daily_credit_expiry_tracking ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.subscription_grants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.appstore_transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.appstore_subscription_owners ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.credit_accounts FROM PUBLIC;
REVOKE ALL ON TABLE public.credit_ledger FROM PUBLIC;
REVOKE ALL ON TABLE public.daily_refresh_tracking FROM PUBLIC;
REVOKE ALL ON TABLE public.daily_credit_expiry_tracking FROM PUBLIC;
REVOKE ALL ON TABLE public.subscription_grants FROM PUBLIC;
REVOKE ALL ON TABLE public.appstore_transactions FROM PUBLIC;
REVOKE ALL ON TABLE public.appstore_subscription_owners FROM PUBLIC;

REVOKE ALL ON FUNCTION public.atomic_expire_daily_credits(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_refresh_daily_credits(uuid, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_refund_credits(uuid, integer, integer, integer, integer, integer, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_grant_appstore_credits(uuid, uuid, text, integer, text, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_apply_subscription_renewal(uuid, text, integer, text, text, text, text, timestamptz, text, text, uuid) FROM PUBLIC;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
        EXECUTE 'REVOKE ALL ON TABLE public.credit_accounts FROM anon';
        EXECUTE 'REVOKE ALL ON TABLE public.credit_ledger FROM anon';
        EXECUTE 'REVOKE ALL ON TABLE public.daily_refresh_tracking FROM anon';
        EXECUTE 'REVOKE ALL ON TABLE public.daily_credit_expiry_tracking FROM anon';
        EXECUTE 'REVOKE ALL ON TABLE public.subscription_grants FROM anon';
        EXECUTE 'REVOKE ALL ON TABLE public.appstore_transactions FROM anon';
        EXECUTE 'REVOKE ALL ON TABLE public.appstore_subscription_owners FROM anon';
        EXECUTE 'REVOKE ALL ON FUNCTION public.atomic_expire_daily_credits(uuid) FROM anon';
        EXECUTE 'REVOKE ALL ON FUNCTION public.atomic_refresh_daily_credits(uuid, integer) FROM anon';
        EXECUTE 'REVOKE ALL ON FUNCTION public.atomic_refund_credits(uuid, integer, integer, integer, integer, integer, text, text) FROM anon';
        EXECUTE 'REVOKE ALL ON FUNCTION public.atomic_grant_appstore_credits(uuid, uuid, text, integer, text, text, text) FROM anon';
        EXECUTE 'REVOKE ALL ON FUNCTION public.atomic_apply_subscription_renewal(uuid, text, integer, text, text, text, text, timestamptz, text, text, uuid) FROM anon';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
        EXECUTE 'REVOKE ALL ON TABLE public.credit_accounts FROM authenticated';
        EXECUTE 'REVOKE ALL ON TABLE public.credit_ledger FROM authenticated';
        EXECUTE 'REVOKE ALL ON TABLE public.daily_refresh_tracking FROM authenticated';
        EXECUTE 'REVOKE ALL ON TABLE public.daily_credit_expiry_tracking FROM authenticated';
        EXECUTE 'REVOKE ALL ON TABLE public.subscription_grants FROM authenticated';
        EXECUTE 'REVOKE ALL ON TABLE public.appstore_transactions FROM authenticated';
        EXECUTE 'REVOKE ALL ON TABLE public.appstore_subscription_owners FROM authenticated';
        EXECUTE 'REVOKE ALL ON FUNCTION public.atomic_expire_daily_credits(uuid) FROM authenticated';
        EXECUTE 'REVOKE ALL ON FUNCTION public.atomic_refresh_daily_credits(uuid, integer) FROM authenticated';
        EXECUTE 'REVOKE ALL ON FUNCTION public.atomic_refund_credits(uuid, integer, integer, integer, integer, integer, text, text) FROM authenticated';
        EXECUTE 'REVOKE ALL ON FUNCTION public.atomic_grant_appstore_credits(uuid, uuid, text, integer, text, text, text) FROM authenticated';
        EXECUTE 'REVOKE ALL ON FUNCTION public.atomic_apply_subscription_renewal(uuid, text, integer, text, text, text, text, timestamptz, text, text, uuid) FROM authenticated';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        EXECUTE 'GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.credit_accounts TO service_role';
        EXECUTE 'GRANT SELECT, INSERT ON TABLE public.credit_ledger TO service_role';
        EXECUTE 'GRANT SELECT, INSERT ON TABLE public.daily_refresh_tracking TO service_role';
        EXECUTE 'GRANT SELECT, INSERT ON TABLE public.daily_credit_expiry_tracking TO service_role';
        EXECUTE 'GRANT SELECT, INSERT, UPDATE ON TABLE public.subscription_grants TO service_role';
        EXECUTE 'GRANT SELECT, INSERT ON TABLE public.appstore_transactions TO service_role';
        EXECUTE 'GRANT SELECT, INSERT ON TABLE public.appstore_subscription_owners TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_expire_daily_credits(uuid) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_refresh_daily_credits(uuid, integer) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_refund_credits(uuid, integer, integer, integer, integer, integer, text, text) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_grant_appstore_credits(uuid, uuid, text, integer, text, text, text) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_apply_subscription_renewal(uuid, text, integer, text, text, text, text, timestamptz, text, text, uuid) TO service_role';
    END IF;
END;
$$;
