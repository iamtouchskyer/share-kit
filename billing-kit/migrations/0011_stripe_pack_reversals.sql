-- Stripe refunds and disputes can be partial, overlap and arrive out of order.
ALTER TABLE public.credit_accounts ADD COLUMN IF NOT EXISTS stripe_pack_debt integer
    NOT NULL DEFAULT 0 CHECK (stripe_pack_debt >= 0);

CREATE TABLE IF NOT EXISTS public.stripe_pack_reversals (
    object_id text PRIMARY KEY,
    charge_id text NOT NULL,
    session_id text NOT NULL,
    state_rank integer NOT NULL,
    withheld bigint NOT NULL CHECK (withheld >= 0)
);
CREATE INDEX IF NOT EXISTS idx_stripe_pack_reversals_session ON public.stripe_pack_reversals(session_id);
ALTER TABLE public.stripe_pack_reversals ENABLE ROW LEVEL SECURITY;

-- Collect the unpaid part from the next purchased credits, including a restored grant.
CREATE OR REPLACE FUNCTION public.collect_stripe_pack_debt() RETURNS trigger
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE
    collected integer := LEAST(NEW.stripe_pack_debt, NEW.credits_purchased - OLD.credits_purchased);
BEGIN
    IF collected > 0 THEN
        NEW.credits_purchased := NEW.credits_purchased - collected;
        NEW.balance := NEW.balance - collected;
        NEW.stripe_pack_debt := NEW.stripe_pack_debt - collected;
        INSERT INTO public.credit_ledger(account_id, amount, balance_after, type, description, from_purchased)
        VALUES (NEW.account_id, -collected, NEW.balance, 'refund', 'Stripe pack debt settlement', -collected);
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS collect_stripe_pack_debt ON public.credit_accounts;
CREATE TRIGGER collect_stripe_pack_debt BEFORE UPDATE OF credits_purchased ON public.credit_accounts
    FOR EACH ROW WHEN (NEW.stripe_pack_debt > 0 AND NEW.credits_purchased > OLD.credits_purchased)
    EXECUTE FUNCTION public.collect_stripe_pack_debt();

CREATE OR REPLACE FUNCTION public.stripe_pack_withheld_credits(p_session text, p_total bigint, p_grant integer)
RETURNS integer LANGUAGE sql STABLE SET search_path = public, pg_temp AS $$
    SELECT floor(LEAST(COALESCE(SUM(withheld),0), p_total) * p_grant / p_total)::integer
    FROM public.stripe_pack_reversals WHERE session_id=p_session;
$$;

CREATE OR REPLACE FUNCTION public.reconcile_stripe_pack_reversal(
    p_account uuid, p_session text, p_charge text, p_total bigint, p_object text, p_rank integer, p_withheld bigint
) RETURNS jsonb LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE
    granted integer;
    earlier integer;
    delta integer;
    available integer;
    movement integer;
    new_balance numeric;
BEGIN
    IF p_total <= 0 OR p_withheld NOT BETWEEN 0 AND p_total THEN
        RAISE EXCEPTION 'Invalid Stripe pack reversal amount';
    END IF;
    SELECT credits_purchased INTO available FROM public.credit_accounts WHERE account_id=p_account FOR UPDATE;
    SELECT amount INTO granted FROM public.credit_ledger WHERE account_id=p_account AND type='purchase'
        AND stripe_event_id=p_session AND from_purchased=amount AND amount>0;
    IF granted IS NULL OR available IS NULL THEN RETURN jsonb_build_object('success',false); END IF;
    earlier := public.stripe_pack_withheld_credits(p_session,p_total,granted);
    INSERT INTO public.stripe_pack_reversals AS r VALUES(p_object,p_charge,p_session,p_rank,p_withheld)
    ON CONFLICT(object_id) DO UPDATE SET state_rank=EXCLUDED.state_rank, withheld=EXCLUDED.withheld
        WHERE r.state_rank < EXCLUDED.state_rank AND r.session_id=EXCLUDED.session_id AND r.charge_id=EXCLUDED.charge_id;
    delta := public.stripe_pack_withheld_credits(p_session,p_total,granted) - earlier;
    IF delta <> 0 THEN
        -- Positive delta revokes credits. Restorations also pay down any outstanding debt.
        movement := LEAST(delta,available);
        UPDATE public.credit_accounts SET credits_purchased=credits_purchased-movement,
            balance=balance-movement, stripe_pack_debt=stripe_pack_debt+delta-movement, updated_at=now()
        WHERE account_id=p_account RETURNING balance INTO new_balance;
        INSERT INTO public.credit_ledger(account_id, amount, balance_after, type, description, from_purchased, metadata)
        VALUES(p_account,-movement,new_balance,'refund','Stripe pack reversal adjustment',-movement,
            jsonb_build_object('stripe_object',p_object,'checkout_session',p_session,'credit_delta',-delta));
    END IF;
    RETURN jsonb_build_object('success',true);
END;
$$;

REVOKE ALL ON TABLE public.stripe_pack_reversals FROM PUBLIC;
REVOKE ALL ON FUNCTION public.collect_stripe_pack_debt(), public.stripe_pack_withheld_credits(text,bigint,integer),
    public.reconcile_stripe_pack_reversal(uuid,text,text,bigint,text,integer,bigint) FROM PUBLIC;
DO $permissions$
DECLARE
    role_name text;
BEGIN
    FOREACH role_name IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname=role_name) THEN
            EXECUTE format('REVOKE ALL ON TABLE public.stripe_pack_reversals FROM %I', role_name);
            EXECUTE format('REVOKE ALL ON FUNCTION public.collect_stripe_pack_debt(), public.stripe_pack_withheld_credits(text,bigint,integer), public.reconcile_stripe_pack_reversal(uuid,text,text,bigint,text,integer,bigint) FROM %I',role_name);
        END IF;
    END LOOP;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN
        GRANT SELECT, INSERT, UPDATE ON public.stripe_pack_reversals TO service_role;
        GRANT EXECUTE ON FUNCTION public.stripe_pack_withheld_credits(text,bigint,integer),
            public.reconcile_stripe_pack_reversal(uuid,text,text,bigint,text,integer,bigint) TO service_role;
    END IF;
END;
$permissions$;
