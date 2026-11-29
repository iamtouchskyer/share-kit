-- A hold reserves total capacity. Other holds and direct spends can change
-- which buckets still contain that capacity, so capture must use the current
-- bucket balances. Store the actual split for replay and refunds.

ALTER TABLE public.credit_holds
    ADD COLUMN IF NOT EXISTS captured_amount INTEGER;

CREATE OR REPLACE FUNCTION public.atomic_capture_hold_amount(
    p_hold_id UUID,
    p_amount INTEGER,
    p_description TEXT DEFAULT 'Credit used'
) RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    v_hold RECORD;
    v_account RECORD;
    v_ledger RECORD;
    v_amount INTEGER;
    v_remaining INTEGER;
    v_from_event INTEGER := 0;
    v_from_daily INTEGER := 0;
    v_from_monthly INTEGER := 0;
    v_from_purchased INTEGER := 0;
    v_from_free INTEGER := 0;
    v_new_balance INTEGER;
    v_ledger_id UUID;
BEGIN
    SELECT * INTO v_hold FROM public.credit_holds WHERE id = p_hold_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'hold_not_found');
    END IF;

    v_amount := COALESCE(p_amount, v_hold.amount);
    IF v_amount <= 0 OR v_amount > v_hold.amount THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_amount');
    END IF;
    IF v_hold.status = 'captured' THEN
        IF v_amount <> COALESCE(v_hold.captured_amount, v_hold.amount) THEN
            RETURN jsonb_build_object('success', false, 'error', 'capture_amount_mismatch');
        END IF;
        SELECT * INTO v_ledger FROM public.credit_ledger
        WHERE account_id = v_hold.account_id
          AND idempotency_key = 'capture:' || p_hold_id::TEXT;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('success', false, 'error', 'capture_ledger_missing');
        END IF;
        RETURN jsonb_build_object(
            'success', true, 'duplicate', true, 'ledger_id', v_ledger.id,
            'amount', v_amount, 'new_balance', v_ledger.balance_after,
            'from_event', v_ledger.from_event, 'from_daily', v_ledger.from_daily,
            'from_monthly', v_ledger.from_monthly,
            'from_purchased', v_ledger.from_purchased,
            'from_free', v_ledger.from_free
        );
    END IF;
    IF v_hold.status = 'released' THEN
        RETURN jsonb_build_object('success', false, 'error', 'hold_released');
    END IF;
    IF v_hold.expires_at <= NOW() THEN
        UPDATE public.credit_holds SET status = 'released', updated_at = NOW()
        WHERE id = p_hold_id;
        RETURN jsonb_build_object('success', false, 'error', 'hold_expired');
    END IF;

    SELECT * INTO v_account FROM public.credit_accounts
    WHERE account_id = v_hold.account_id FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;
    v_remaining := v_amount;
    v_from_event := LEAST(v_remaining, COALESCE(v_account.credits_event, 0));
    v_remaining := v_remaining - v_from_event;
    v_from_daily := LEAST(v_remaining, COALESCE(v_account.credits_daily, 0));
    v_remaining := v_remaining - v_from_daily;
    v_from_monthly := LEAST(v_remaining, GREATEST(
        COALESCE(v_account.credits_monthly_total, 0)
        - COALESCE(v_account.credits_monthly_used, 0), 0));
    v_remaining := v_remaining - v_from_monthly;
    v_from_purchased := LEAST(v_remaining, COALESCE(v_account.credits_purchased, 0));
    v_remaining := v_remaining - v_from_purchased;
    v_from_free := LEAST(v_remaining, COALESCE(v_account.credits_free, 0));
    v_remaining := v_remaining - v_from_free;
    IF v_remaining > 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'insufficient_credits');
    END IF;

    UPDATE public.credit_accounts
    SET credits_event = COALESCE(credits_event, 0) - v_from_event,
        credits_daily = COALESCE(credits_daily, 0) - v_from_daily,
        credits_monthly_used = COALESCE(credits_monthly_used, 0) + v_from_monthly,
        credits_purchased = COALESCE(credits_purchased, 0) - v_from_purchased,
        credits_free = COALESCE(credits_free, 0) - v_from_free,
        balance = balance - v_amount,
        updated_at = NOW()
    WHERE account_id = v_hold.account_id
    RETURNING balance INTO v_new_balance;

    INSERT INTO public.credit_ledger (
        account_id, amount, balance_after, type, description,
        idempotency_key, from_event, from_daily, from_monthly,
        from_purchased, from_free
    ) VALUES (
        v_hold.account_id, -v_amount, v_new_balance, 'usage', p_description,
        'capture:' || p_hold_id::TEXT, v_from_event, v_from_daily,
        v_from_monthly, v_from_purchased, v_from_free
    ) RETURNING id INTO v_ledger_id;

    UPDATE public.credit_holds
    SET status = 'captured', captured_amount = v_amount,
        from_event = v_from_event, from_daily = v_from_daily,
        from_monthly = v_from_monthly, from_purchased = v_from_purchased,
        from_free = v_from_free, updated_at = NOW()
    WHERE id = p_hold_id;

    RETURN jsonb_build_object(
        'success', true, 'duplicate', false, 'ledger_id', v_ledger_id,
        'new_balance', v_new_balance, 'amount', v_amount,
        'from_event', v_from_event, 'from_daily', v_from_daily,
        'from_monthly', v_from_monthly, 'from_purchased', v_from_purchased,
        'from_free', v_from_free
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.atomic_capture_hold(
    p_hold_id UUID,
    p_description TEXT DEFAULT 'Credit used'
) RETURNS JSONB
LANGUAGE sql
AS $$
    SELECT public.atomic_capture_hold_amount(p_hold_id, NULL, p_description);
$$;

REVOKE ALL ON FUNCTION public.atomic_capture_hold_amount(UUID, INTEGER, TEXT)
    FROM PUBLIC;
DO $permissions$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        EXECUTE 'GRANT EXECUTE ON FUNCTION public.atomic_capture_hold_amount(UUID, INTEGER, TEXT) TO service_role';
    END IF;
END;
$permissions$;
