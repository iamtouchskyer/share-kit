-- Credit holds: reserve capacity without moving money, capture on success.
--
-- A caller that must not charge for a failed operation needs to know the money
-- is available *before* doing paid work, without deducting it. A hold records
-- the amount reserved (and the bucket split that capture will use) while
-- `atomic_use_credits` subtracts holds from available balance.
--
-- Holds are the only mechanism that can do this across every consumer of the
-- shared ledger; a host-local reservation cannot constrain other callers.

CREATE TABLE IF NOT EXISTS public.credit_holds (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    account_id UUID NOT NULL,
    amount INTEGER NOT NULL CHECK (amount > 0),
    status TEXT NOT NULL DEFAULT 'held'
        CHECK (status IN ('held', 'captured', 'released')),
    -- Bucket split decided at hold time so capture charges what was reserved
    -- even if the account later gains credits in a different bucket.
    from_event INTEGER NOT NULL DEFAULT 0,
    from_daily INTEGER NOT NULL DEFAULT 0,
    from_monthly INTEGER NOT NULL DEFAULT 0,
    from_purchased INTEGER NOT NULL DEFAULT 0,
    from_free INTEGER NOT NULL DEFAULT 0,
    description TEXT DEFAULT 'Credit hold',
    idempotency_key TEXT,
    expires_at TIMESTAMPTZ NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS credit_holds_account_status_idx
    ON public.credit_holds (account_id, status);
CREATE INDEX IF NOT EXISTS credit_holds_expiry_idx
    ON public.credit_holds (expires_at) WHERE status = 'held';
-- Idempotency is scoped to the account. A client-supplied request id from one
-- user must never replay or settle another user's hold.
CREATE UNIQUE INDEX IF NOT EXISTS credit_holds_account_idempotency_uidx
    ON public.credit_holds (account_id, idempotency_key)
    WHERE idempotency_key IS NOT NULL;

-- available_credits = bucket balances minus anything currently held.
CREATE OR REPLACE FUNCTION public.held_credits(p_account_id UUID)
RETURNS INTEGER
LANGUAGE SQL
STABLE
AS $$
    SELECT COALESCE(SUM(amount), 0)::INTEGER
    FROM public.credit_holds
    WHERE account_id = p_account_id
      AND status = 'held'
      AND expires_at > NOW();
$$;

-- Reserve capacity and record the exact bucket split the capture will use.
-- Returns success=false when available (balance - held) is insufficient.
CREATE OR REPLACE FUNCTION public.atomic_hold_credits(
    p_account_id UUID,
    p_amount INTEGER,
    p_description TEXT DEFAULT 'Credit hold',
    p_idempotency_key TEXT DEFAULT NULL,
    p_ttl_seconds INTEGER DEFAULT 1800
) RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    v_account RECORD;
    v_held INTEGER;
    v_remaining INTEGER;
    v_event INTEGER;
    v_daily INTEGER;
    v_monthly INTEGER;
    v_purchased INTEGER;
    v_free INTEGER;
    v_from_event INTEGER := 0;
    v_from_daily INTEGER := 0;
    v_from_monthly INTEGER := 0;
    v_from_purchased INTEGER := 0;
    v_from_free INTEGER := 0;
    v_hold_id UUID;
    v_existing JSONB;
BEGIN
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_amount');
    END IF;

    SELECT * INTO v_account
    FROM public.credit_accounts
    WHERE account_id = p_account_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;

    -- Idempotent replay returns the existing hold unchanged. Only RETURN when a
    -- row actually matched: `RETURN (SELECT ...)` with no rows returns NULL and
    -- exits the function, which would silently swallow every first-time hold.
    IF p_idempotency_key IS NOT NULL THEN
        SELECT jsonb_build_object(
            'success', true, 'duplicate', true, 'hold_id', h.id,
            'amount', h.amount, 'from_event', h.from_event,
            'from_daily', h.from_daily, 'from_monthly', h.from_monthly,
            'from_purchased', h.from_purchased, 'from_free', h.from_free
        ) INTO v_existing
        FROM public.credit_holds h
        WHERE h.account_id = p_account_id
          AND h.idempotency_key = p_idempotency_key;
        IF v_existing IS NOT NULL THEN
            RETURN v_existing;
        END IF;
    END IF;

    SELECT COALESCE(SUM(amount), 0) INTO v_held
    FROM public.credit_holds
    WHERE account_id = p_account_id AND status = 'held' AND expires_at > NOW();

    v_remaining := v_account.balance - v_held;
    IF v_remaining < p_amount THEN
        RETURN jsonb_build_object(
            'success', false, 'error', 'insufficient_credits',
            'available', v_remaining, 'required', p_amount
        );
    END IF;

    -- Same priority order as atomic_use_credits: event > daily > monthly >
    -- purchased > free, so capture spends what the hold reserved.
    v_event := COALESCE(v_account.credits_event, 0);
    v_daily := COALESCE(v_account.credits_daily, 0);
    v_monthly := COALESCE(v_account.credits_monthly_total, 0)
                 - COALESCE(v_account.credits_monthly_used, 0);
    v_purchased := COALESCE(v_account.credits_purchased, 0);
    v_free := COALESCE(v_account.credits_free, 0);
    v_remaining := p_amount;

    v_from_event := LEAST(v_remaining, v_event);
    v_remaining := v_remaining - v_from_event;
    v_from_daily := LEAST(v_remaining, v_daily);
    v_remaining := v_remaining - v_from_daily;
    v_from_monthly := LEAST(v_remaining, v_monthly);
    v_remaining := v_remaining - v_from_monthly;
    v_from_purchased := LEAST(v_remaining, v_purchased);
    v_remaining := v_remaining - v_from_purchased;
    v_from_free := LEAST(v_remaining, v_free);
    v_remaining := v_remaining - v_from_free;

    IF v_remaining > 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'insufficient_credits');
    END IF;

    INSERT INTO public.credit_holds (
        account_id, amount, status,
        from_event, from_daily, from_monthly, from_purchased, from_free,
        description, idempotency_key, expires_at
    ) VALUES (
        p_account_id, p_amount, 'held',
        v_from_event, v_from_daily, v_from_monthly, v_from_purchased, v_from_free,
        p_description, p_idempotency_key,
        NOW() + make_interval(secs => GREATEST(p_ttl_seconds, 60))
    ) RETURNING id INTO v_hold_id;

    RETURN jsonb_build_object(
        'success', true, 'duplicate', false, 'hold_id', v_hold_id,
        'amount', p_amount,
        'from_event', v_from_event, 'from_daily', v_from_daily,
        'from_monthly', v_from_monthly, 'from_purchased', v_from_purchased,
        'from_free', v_from_free
    );
END;
$$;

-- Charge the reserved buckets and close the hold. Idempotent by hold id.
CREATE OR REPLACE FUNCTION public.atomic_capture_hold(
    p_hold_id UUID,
    p_description TEXT DEFAULT 'Credit used'
) RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    v_hold RECORD;
    v_account RECORD;
    v_ledger_id UUID;
    v_new_balance INTEGER;
BEGIN
    SELECT * INTO v_hold FROM public.credit_holds WHERE id = p_hold_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'hold_not_found');
    END IF;
    IF v_hold.status = 'captured' THEN
        RETURN jsonb_build_object(
            'success', true, 'duplicate', true, 'amount', v_hold.amount,
            'new_balance', (SELECT balance FROM public.credit_accounts
                            WHERE account_id = v_hold.account_id),
            'from_event', v_hold.from_event, 'from_daily', v_hold.from_daily,
            'from_monthly', v_hold.from_monthly,
            'from_purchased', v_hold.from_purchased,
            'from_free', v_hold.from_free
        );
    END IF;
    IF v_hold.status = 'released' THEN
        RETURN jsonb_build_object('success', false, 'error', 'hold_released');
    END IF;
    IF v_hold.expires_at <= NOW() THEN
        UPDATE public.credit_holds
        SET status = 'released', updated_at = NOW()
        WHERE id = p_hold_id;
        RETURN jsonb_build_object('success', false, 'error', 'hold_expired');
    END IF;

    SELECT * INTO v_account FROM public.credit_accounts
    WHERE account_id = v_hold.account_id FOR UPDATE;

    UPDATE public.credit_accounts
    SET credits_event = COALESCE(credits_event, 0) - v_hold.from_event,
        credits_daily = COALESCE(credits_daily, 0) - v_hold.from_daily,
        credits_monthly_used = COALESCE(credits_monthly_used, 0) + v_hold.from_monthly,
        credits_purchased = COALESCE(credits_purchased, 0) - v_hold.from_purchased,
        credits_free = COALESCE(credits_free, 0) - v_hold.from_free,
        balance = balance - v_hold.amount,
        updated_at = NOW()
    WHERE account_id = v_hold.account_id
    RETURNING balance INTO v_new_balance;

    INSERT INTO public.credit_ledger (
        account_id, amount, balance_after, type, description,
        idempotency_key, from_event, from_daily, from_monthly,
        from_purchased, from_free
    ) VALUES (
        v_hold.account_id, -v_hold.amount, v_new_balance, 'usage', p_description,
        'capture:' || p_hold_id::TEXT,
        v_hold.from_event, v_hold.from_daily, v_hold.from_monthly,
        v_hold.from_purchased, v_hold.from_free
    ) RETURNING id INTO v_ledger_id;

    UPDATE public.credit_holds
    SET status = 'captured', updated_at = NOW()
    WHERE id = p_hold_id;

    RETURN jsonb_build_object(
        'success', true, 'duplicate', false, 'ledger_id', v_ledger_id,
        'new_balance', v_new_balance, 'amount', v_hold.amount,
        'from_event', v_hold.from_event, 'from_daily', v_hold.from_daily,
        'from_monthly', v_hold.from_monthly, 'from_purchased', v_hold.from_purchased,
        'from_free', v_hold.from_free
    );
END;
$$;

-- Drop a hold so the money is available again. Never touches the balance.
CREATE OR REPLACE FUNCTION public.atomic_release_hold(p_hold_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    v_hold RECORD;
BEGIN
    SELECT * INTO v_hold FROM public.credit_holds WHERE id = p_hold_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'hold_not_found');
    END IF;
    IF v_hold.status = 'released' THEN
        RETURN jsonb_build_object('success', true, 'duplicate', true);
    END IF;
    IF v_hold.status = 'captured' THEN
        RETURN jsonb_build_object('success', false, 'error', 'hold_captured');
    END IF;
    UPDATE public.credit_holds SET status = 'released', updated_at = NOW()
    WHERE id = p_hold_id;
    RETURN jsonb_build_object('success', true, 'duplicate', false);
END;
$$;

-- Expired holds stop blocking balance; a sweep can mark them released.
CREATE OR REPLACE FUNCTION public.atomic_expire_holds()
RETURNS INTEGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_count INTEGER;
BEGIN
    UPDATE public.credit_holds
    SET status = 'released', updated_at = NOW()
    WHERE status = 'held' AND expires_at <= NOW();
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION public.atomic_hold_credits(UUID, INTEGER, TEXT, TEXT, INTEGER) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_capture_hold(UUID, TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_release_hold(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.held_credits(UUID) FROM PUBLIC;

DO $permissions$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        EXECUTE 'GRANT SELECT, INSERT, UPDATE ON TABLE public.credit_holds TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_hold_credits(UUID, INTEGER, TEXT, TEXT, INTEGER) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_capture_hold(UUID, TEXT) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_release_hold(UUID) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.held_credits(UUID) TO service_role';
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_expire_holds() TO service_role';
    END IF;
END;
$permissions$;


-- A direct spend must not consume credit that an active hold already reserved,
-- or the hold could be satisfied twice. This re-creates atomic_use_credits with
-- a hold-aware available check; the bucket math is unchanged.
CREATE OR REPLACE FUNCTION "public"."atomic_use_credits"(
    "p_account_id" "uuid",
    "p_amount" integer,
    "p_description" "text" DEFAULT 'Credit used'::"text",
    "p_thread_id" "text" DEFAULT NULL::"text",
    "p_message_id" "text" DEFAULT NULL::"text",
    "p_idempotency_key" "text" DEFAULT NULL::"text"
) RETURNS "jsonb"
    LANGUAGE "plpgsql"
    AS $$
DECLARE
    v_account RECORD;
    v_remaining INTEGER;
    v_event INTEGER;
    v_daily INTEGER;
    v_monthly_total INTEGER;
    v_monthly_used INTEGER;
    v_purchased INTEGER;
    v_free INTEGER;
    v_from_event INTEGER := 0;
    v_from_daily INTEGER := 0;
    v_from_monthly INTEGER := 0;
    v_from_purchased INTEGER := 0;
    v_from_free INTEGER := 0;
    v_new_balance INTEGER;
    v_ledger_id UUID;
    v_held INTEGER;
BEGIN
    SELECT * INTO v_account
    FROM public.credit_accounts
    WHERE account_id = p_account_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;

    -- The spend gate for outstanding App Store debt: while a refund debt
    -- row is open, the account cannot spend credits it no longer owns.
    -- The gate sits after the idempotency replay (a replayed deduction
    -- already spent those credits before the debt existed).
    IF p_idempotency_key IS NULL
       OR NOT EXISTS (
           SELECT 1 FROM public.credit_ledger
           WHERE idempotency_key = p_idempotency_key
       ) THEN
        BEGIN
            IF public.appstore_debt_outstanding(p_account_id) THEN
                RETURN jsonb_build_object(
                    'success', false, 'error', 'appstore_debt_outstanding'
                );
            END IF;
        EXCEPTION WHEN undefined_function OR undefined_table THEN
            NULL;  -- 0004 not applied: no debt table, no gate
        END;
    END IF;

    IF p_idempotency_key IS NOT NULL
       AND EXISTS (
           SELECT 1 FROM public.credit_ledger
           WHERE idempotency_key = p_idempotency_key
       ) THEN
        RETURN (
            SELECT jsonb_build_object(
                'success', true, 'duplicate', true,
                'new_balance', v_account.balance,
                'amount_deducted', ledger.amount,
                'from_event', ledger.from_event, 'from_daily', ledger.from_daily,
                'from_monthly', ledger.from_monthly,
                'from_purchased', ledger.from_purchased, 'from_free', ledger.from_free,
                'ledger_id', ledger.id
            )
            FROM public.credit_ledger ledger
            WHERE ledger.idempotency_key = p_idempotency_key
            LIMIT 1
        );
    END IF;

    v_event := COALESCE(v_account.credits_event, 0);
    v_daily := COALESCE(v_account.credits_daily, 0);
    v_monthly_total := COALESCE(v_account.credits_monthly_total, 0);
    v_monthly_used := COALESCE(v_account.credits_monthly_used, 0);
    v_purchased := COALESCE(v_account.credits_purchased, 0);
    v_free := COALESCE(v_account.credits_free, 0);
    v_remaining := p_amount;

    IF v_event + v_daily
       + GREATEST(v_monthly_total - v_monthly_used, 0)
       + v_purchased + v_free - public.held_credits(p_account_id) < p_amount THEN
        RETURN jsonb_build_object(
            'success', false, 'error', 'insufficient_credits',
            'held', public.held_credits(p_account_id)
        );
    END IF;

    IF v_remaining > 0 AND v_event > 0 THEN
        v_from_event := LEAST(v_remaining, v_event);
        v_remaining := v_remaining - v_from_event;
        v_event := v_event - v_from_event;
    END IF;
    IF v_remaining > 0 AND v_daily > 0 THEN
        v_from_daily := LEAST(v_remaining, v_daily);
        v_remaining := v_remaining - v_from_daily;
        v_daily := v_daily - v_from_daily;
    END IF;
    IF v_remaining > 0 AND (v_monthly_total - v_monthly_used) > 0 THEN
        v_from_monthly := LEAST(v_remaining, v_monthly_total - v_monthly_used);
        v_remaining := v_remaining - v_from_monthly;
        v_monthly_used := v_monthly_used + v_from_monthly;
    END IF;
    IF v_remaining > 0 AND v_purchased > 0 THEN
        v_from_purchased := LEAST(v_remaining, v_purchased);
        v_remaining := v_remaining - v_from_purchased;
        v_purchased := v_purchased - v_from_purchased;
    END IF;
    IF v_remaining > 0 AND v_free > 0 THEN
        v_from_free := LEAST(v_remaining, v_free);
        v_remaining := v_remaining - v_from_free;
        v_free := v_free - v_from_free;
    END IF;

    IF v_remaining > 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'insufficient_credits');
    END IF;

    v_new_balance := v_account.balance - p_amount;
    UPDATE public.credit_accounts
    SET credits_event = v_event,
        credits_daily = v_daily,
        credits_monthly_used = v_monthly_used,
        credits_purchased = v_purchased,
        credits_free = v_free,
        balance = v_new_balance,
        updated_at = NOW()
    WHERE account_id = p_account_id;

    INSERT INTO public.credit_ledger (
        account_id, amount, balance_after, type, description,
        idempotency_key, from_event, from_daily, from_monthly,
        from_purchased, from_free, thread_id, message_id
    ) VALUES (
        p_account_id, -p_amount, v_new_balance, 'usage', p_description,
        p_idempotency_key, v_from_event, v_from_daily, v_from_monthly,
        v_from_purchased, v_from_free, p_thread_id, p_message_id
    ) RETURNING id INTO v_ledger_id;

    RETURN jsonb_build_object(
        'success', true, 'duplicate', false,
        'ledger_id', v_ledger_id, 'new_balance', v_new_balance,
        'amount_deducted', p_amount,
        'from_event', v_from_event, 'from_daily', v_from_daily,
        'from_monthly', v_from_monthly, 'from_purchased', v_from_purchased,
        'from_free', v_from_free
    );
END;
$$;
