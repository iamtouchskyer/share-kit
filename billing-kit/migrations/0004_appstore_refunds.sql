-- billing-kit 0.4: durable App Store refund transactions.
-- Append-only migration. 0001-0003 remain unchanged.
--
-- The refund loop's guarantees live HERE, in one database transaction per
-- refund notification, not in the host servers' process memory:
--   1. Claim once globally by notification UUID — Apple's redelivery (and a
--      retry after a crash, or a second host processing the same event)
--      cannot apply a refund twice.
--   2. Look up the original purchase by transaction id — the credited
--      amount and account binding come from the ledger, not from the
--      notification's self-reported values.
--   3. Roll back to the exact bucket the grant credited (credits_purchased)
--      or, on shortfall, persist a debt row — durable, retryable, never a
--      log line.

CREATE TABLE IF NOT EXISTS public.appstore_refunds (
    notification_uuid uuid PRIMARY KEY,
    environment text NOT NULL,
    transaction_id text NOT NULL,
    original_transaction_id text,
    account_id uuid NOT NULL,
    decision text NOT NULL CHECK (decision IN ('rolled_back', 'debt')),
    refund_credits integer NOT NULL CHECK (refund_credits >= 0),
    debt_amount integer NOT NULL DEFAULT 0 CHECK (debt_amount >= 0),
    settled_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_appstore_refunds_account
    ON public.appstore_refunds (account_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_appstore_refunds_transaction
    ON public.appstore_refunds (transaction_id);

-- One refund per original purchase, database-enforced: Apple may redeliver
-- the same refund under a NEW notification UUID, and two truly concurrent
-- deliveries (neither sees the other's row under READ COMMITTED) must still
-- land as one refund + one duplicate. The partial index keeps the NULL
-- original rows (the claim placeholder) out of the constraint.
CREATE UNIQUE INDEX IF NOT EXISTS uq_appstore_refunds_original
    ON public.appstore_refunds (environment, original_transaction_id)
    WHERE original_transaction_id IS NOT NULL;

-- Settle one open debt row from the account's purchased bucket. Called by
-- the public settle wrapper AND by the consumable grant (new credits pay
-- down outstanding App Store debt — the closed loop), always inside the
-- caller's transaction.
CREATE OR REPLACE FUNCTION public.appstore_settle_one_debt(
    p_notification_uuid uuid
) RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_refund appstore_refunds;
    v_new_balance integer;
    v_settled integer;
BEGIN
    SELECT * INTO v_refund
    FROM public.appstore_refunds
    WHERE notification_uuid = p_notification_uuid
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'refund_not_found');
    END IF;
    IF v_refund.decision <> 'debt' THEN
        RETURN jsonb_build_object('success', false, 'error', 'not_a_debt');
    END IF;
    IF v_refund.settled_at IS NOT NULL THEN
        RETURN jsonb_build_object('success', true, 'duplicate', true);
    END IF;

    -- Lock the account row before reading the purchased bucket: a
    -- concurrent settle (or refund) serializes here instead of racing on
    -- the read.
    v_settled := LEAST(v_refund.debt_amount, GREATEST(
        (SELECT COALESCE(credits_purchased, 0)
         FROM public.credit_accounts
         WHERE account_id = v_refund.account_id
         FOR UPDATE), 0));

    IF v_settled <= 0 THEN
        RETURN jsonb_build_object(
            'success', true, 'duplicate', false,
            'decision', 'debt', 'remaining', v_refund.debt_amount
        );
    END IF;

    UPDATE public.credit_accounts
    SET credits_purchased = credits_purchased - v_settled,
        balance = balance - v_settled,
        updated_at = now()
    WHERE account_id = v_refund.account_id
    RETURNING balance INTO v_new_balance;

    -- settled_at only on FULL settlement: a partial settle reduces
    -- debt_amount and keeps the row open for the next settle pass —
    -- writing settled_at here would make the remaining debt look
    -- processed and block every later settle.
    IF v_settled >= v_refund.debt_amount THEN
        UPDATE public.appstore_refunds
        SET decision = 'rolled_back', debt_amount = 0, settled_at = now()
        WHERE notification_uuid = p_notification_uuid;
    ELSE
        UPDATE public.appstore_refunds
        SET debt_amount = debt_amount - v_settled
        WHERE notification_uuid = p_notification_uuid;
    END IF;

    RETURN jsonb_build_object(
        'success', true, 'duplicate', false,
        'decision', CASE
            WHEN v_settled >= v_refund.debt_amount THEN 'rolled_back'
            ELSE 'debt'
        END,
        'new_balance', COALESCE(v_new_balance, 0),
        'settled', v_settled
    );
END;
$$;

-- Public settle entry: reconcile paths and scheduled jobs settle one
-- refund's open debt; idempotent per refund row (settled_at only on full
-- settlement).
CREATE OR REPLACE FUNCTION public.atomic_settle_appstore_debt(
    p_notification_uuid uuid
) RETURNS jsonb
LANGUAGE sql
AS $$
    SELECT public.appstore_settle_one_debt(p_notification_uuid)
$$;

-- The spend gate for outstanding App Store debt: while a debt row is open,
-- the account cannot spend credits it no longer owns.
CREATE OR REPLACE FUNCTION public.appstore_debt_outstanding(p_account_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
AS $$
    SELECT EXISTS (
        SELECT 1 FROM public.appstore_refunds
        WHERE account_id = p_account_id
          AND decision = 'debt'
          AND debt_amount > 0
    )
$$;

-- The refund decision transaction. One call = one claimed refund with one
-- durable decision: rolled_back (rollback applied) or debt (shortfall
-- persisted). Retries and Apple's redelivery return the recorded decision
-- with duplicate=true.
--
-- The refund amount comes from the ORIGINAL GRANT's ledger row (looked up by
-- the original transaction id), never from the host's product tables — a
-- delisted product still refunds exactly what was credited, and a tampered
-- host cannot ask for more than the grant.
CREATE OR REPLACE FUNCTION public.atomic_refund_appstore_credits(
    p_notification_uuid uuid,
    p_environment text,
    p_transaction_id text,
    p_original_transaction_id text,
    p_refund_credits integer,
    p_kind text,
    p_description text
) RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
    v_claim uuid;
    v_recorded appstore_refunds;
    v_purchase appstore_transactions;
    v_grant public.credit_ledger;
    v_new_balance integer;
    v_refund integer;
    v_from_purchased integer;
    v_debt integer;
BEGIN
    IF p_kind NOT IN ('REFUND', 'REVOCATION') THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_kind');
    END IF;

    -- 1. Claim once: by notification UUID (Apple redelivery) AND by
    --    original purchase (a redelivery under a NEW UUID, or two truly
    --    concurrent deliveries — the partial unique index makes the second
    --    INSERT a no-op whichever constraint fires).
    INSERT INTO public.appstore_refunds (
        notification_uuid, environment, transaction_id,
        original_transaction_id, account_id, decision, refund_credits
    ) VALUES (
        p_notification_uuid, p_environment, p_transaction_id,
        p_original_transaction_id, '00000000-0000-0000-0000-000000000000',
        'rolled_back', 0
    )
    ON CONFLICT DO NOTHING
    RETURNING notification_uuid INTO v_claim;

    IF v_claim IS NULL THEN
        -- Which conflict fired? Same UUID = redelivery of this refund;
        -- same purchase under a different UUID = the purchase was already
        -- refunded. Both are duplicates: return the recorded decision,
        -- never apply twice.
        SELECT * INTO v_recorded
        FROM public.appstore_refunds
        WHERE notification_uuid = p_notification_uuid;
        IF NOT FOUND THEN
            SELECT * INTO v_recorded
            FROM public.appstore_refunds
            WHERE environment = p_environment
              AND original_transaction_id = p_original_transaction_id
            LIMIT 1;
        END IF;
        RETURN jsonb_build_object(
            'success', true,
            'duplicate', true,
            'decision', v_recorded.decision,
            'new_balance', (SELECT COALESCE(balance, 0)
                            FROM public.credit_accounts
                            WHERE account_id = v_recorded.account_id)
        );
    END IF;

    -- 2. The original purchase is the source of truth for the account
    --    binding — not the notification's self-reported values.
    SELECT * INTO v_purchase
    FROM public.appstore_transactions
    WHERE transaction_id = p_original_transaction_id;

    IF NOT FOUND THEN
        DELETE FROM public.appstore_refunds
        WHERE notification_uuid = p_notification_uuid;
        RETURN jsonb_build_object(
            'success', false, 'error', 'purchase_not_found',
            'transaction_id', p_original_transaction_id
        );
    END IF;

    -- Subscriptions credit the MONTHLY bucket through a different ledger
    -- shape (type='renewal', host-supplied idempotency key) — the consumable
    -- rollback path does not apply. Return an explicit durable no-auto-action
    -- answer (the host maps it to 200 manual_required, not a retryable
    -- error) so Apple does not redeliver forever and the operator handles
    -- the subscription refund through the reconcile path.
    IF v_purchase.kind = 'subscription' THEN
        DELETE FROM public.appstore_refunds
        WHERE notification_uuid = p_notification_uuid;
        RETURN jsonb_build_object(
            'success', false, 'error', 'subscription_refund_manual_required',
            'transaction_id', p_original_transaction_id
        );
    END IF;

    -- 3. The refund amount is the original GRANT's ledger amount — the
    --    credited purchase, looked up by the grant's idempotency key.
    --    Host tables do not participate: a delisted product still refunds
    --    exactly what was credited, and no host can ask for more.
    SELECT * INTO v_grant
    FROM public.credit_ledger
    WHERE account_id = v_purchase.account_id
      AND type = 'purchase'
      AND idempotency_key = 'apple_addon:' || p_environment || ':'
          || p_original_transaction_id
    ORDER BY created_at DESC
    LIMIT 1;

    IF NOT FOUND THEN
        DELETE FROM public.appstore_refunds
        WHERE notification_uuid = p_notification_uuid;
        RETURN jsonb_build_object(
            'success', false, 'error', 'purchase_grant_not_found',
            'transaction_id', p_original_transaction_id
        );
    END IF;
    v_refund := GREATEST(v_grant.from_purchased, 0);

    UPDATE public.appstore_refunds
    SET account_id = v_purchase.account_id,
        refund_credits = v_refund
    WHERE notification_uuid = p_notification_uuid;

    -- Lock the account row BEFORE reading the purchased bucket: two
    -- concurrent refunds (different notification UUIDs, same purchase) —
    -- or a concurrent settle — serialize here, so the second one reads the
    -- post-first-refund bucket and lands reliably as debt instead of
    -- racing on the read.
    v_from_purchased := LEAST(
        v_refund,
        GREATEST((SELECT COALESCE(credits_purchased, 0)
                  FROM public.credit_accounts
                  WHERE account_id = v_purchase.account_id
                  FOR UPDATE), 0)
    );
    v_debt := v_refund - v_from_purchased;

    IF v_from_purchased > 0 THEN
        UPDATE public.credit_accounts
        SET credits_purchased = credits_purchased - v_from_purchased,
            balance = balance - v_from_purchased,
            updated_at = now()
        WHERE account_id = v_purchase.account_id
        RETURNING balance INTO v_new_balance;

        INSERT INTO public.credit_ledger (
            account_id, amount, balance_after, type, description,
            idempotency_key, from_purchased, metadata
        ) VALUES (
            v_purchase.account_id, -v_from_purchased, v_new_balance,
            'refund', p_description,
            'apple_refund:' || p_environment || ':' || p_transaction_id,
            -v_from_purchased,
            jsonb_build_object(
                'provider', 'appstore',
                'environment', p_environment,
                'transaction_id', p_transaction_id,
                'notification_uuid', p_notification_uuid,
                'kind', p_kind
            )
        );
    END IF;

    IF v_debt > 0 THEN
        UPDATE public.appstore_refunds
        SET decision = 'debt', debt_amount = v_debt
        WHERE notification_uuid = p_notification_uuid;
        RETURN jsonb_build_object(
            'success', true, 'duplicate', false,
            'decision', 'debt', 'debt_amount', v_debt,
            'new_balance', COALESCE(v_new_balance,
                (SELECT COALESCE(balance, 0) FROM public.credit_accounts
                 WHERE account_id = v_purchase.account_id))
        );
    END IF;

    RETURN jsonb_build_object(
        'success', true, 'duplicate', false,
        'decision', 'rolled_back',
        'new_balance', COALESCE(v_new_balance, 0)
    );
END;
$$;
