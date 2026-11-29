-- billing-kit core schema
-- Tables + atomic credit functions + distributed locks.
-- Apply against the host project's Postgres/Supabase instance.

-- ============================================================================
-- TABLES
-- ============================================================================

-- Credit account balances (one row per account)
CREATE TABLE IF NOT EXISTS "public"."credit_accounts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "account_id" "uuid" NOT NULL,
    "tier" character varying(50) DEFAULT 'free'::character varying,
    "provider" "text" DEFAULT 'stripe'::text,
    "stripe_customer_id" "text",
    "stripe_subscription_id" "text",
    "stripe_subscription_status" character varying(50),
    "plan_type" character varying(50),
    "payment_status" character varying(50) DEFAULT 'none'::character varying,
    "billing_cycle_anchor" bigint,
    "subscription_start_date" timestamp with time zone,
    "subscription_end_date" timestamp with time zone,
    "last_daily_refresh" timestamp with time zone,
    "last_monthly_reset" timestamp with time zone,
    "last_payment_failure" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "credits_event" integer DEFAULT 0,
    "credits_free" integer DEFAULT 0,
    "credits_monthly_total" integer DEFAULT 0,
    "credits_daily" integer DEFAULT 0,
    "credits_monthly_used" integer DEFAULT 0,
    "credits_purchased" integer DEFAULT 0,
    "balance" integer DEFAULT 0
);

-- Credit ledger with SHA256 idempotency keys
CREATE TABLE IF NOT EXISTS "public"."credit_ledger" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "account_id" "uuid" NOT NULL,
    "amount" numeric(12,4) NOT NULL,
    "balance_after" numeric(12,4),
    "type" character varying(30) NOT NULL,
    "description" "text",
    "idempotency_key" "text",
    "credit_id" "uuid",
    "stripe_event_id" "text",
    "thread_id" "text",
    "message_id" "text",
    "from_daily" numeric(12,4) DEFAULT 0,
    "from_expiring" numeric(12,4) DEFAULT 0,
    "from_non_expiring" numeric(12,4) DEFAULT 0,
    "metadata" "jsonb" DEFAULT '{}'::"jsonb",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "from_event" integer DEFAULT 0,
    "from_free" integer DEFAULT 0,
    "from_monthly" integer DEFAULT 0,
    "from_purchased" integer DEFAULT 0
);

-- Daily refresh tracking (one row per account per day)
CREATE TABLE IF NOT EXISTS "public"."daily_refresh_tracking" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "account_id" "uuid" NOT NULL,
    "refresh_date" "date" NOT NULL,
    "credits_refreshed" numeric(12,4),
    "previous_balance" numeric(12,4),
    "new_balance" numeric(12,4),
    "created_at" timestamp with time zone DEFAULT "now"()
);

-- Stripe webhook events (idempotency + stuck-event takeover)
CREATE TABLE IF NOT EXISTS "public"."webhook_events" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "event_id" "text" NOT NULL,
    "event_type" "text" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "holder_id" "text",
    "payload" "jsonb",
    "error_message" "text",
    "retry_count" integer DEFAULT 0,
    "processing_started_at" timestamp with time zone,
    "processed_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"()
);

-- PostgreSQL distributed locks
CREATE TABLE IF NOT EXISTS "public"."distributed_locks" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "lock_key" "text" NOT NULL,
    "holder_id" "text" NOT NULL,
    "acquired_at" timestamp with time zone DEFAULT "now"(),
    "expires_at" timestamp with time zone NOT NULL
);

-- Renewal processing guard (invoice.paid dedup at period level)
CREATE TABLE IF NOT EXISTS "public"."renewal_processing" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "account_id" "uuid" NOT NULL,
    "period_start" bigint NOT NULL,
    "period_end" bigint,
    "subscription_id" "text",
    "processed_by" "text" NOT NULL,
    "credits_granted" numeric(12,4),
    "stripe_event_id" "text",
    "created_at" timestamp with time zone DEFAULT "now"()
);

-- LLM model pricing per million tokens (USD), optional (fallback pricing
-- is hardcoded in billing_kit.credits.calculator)
CREATE TABLE IF NOT EXISTS "public"."model_pricing" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "model_pattern" "text" NOT NULL,
    "input_price_per_million" numeric(10,4) NOT NULL,
    "output_price_per_million" numeric(10,4) NOT NULL,
    "is_active" boolean DEFAULT true,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"()
);

-- LLM usage events (optional; used by billing_kit.credits.usage_sync).
-- Include only if the host app records token usage.
-- CREATE TABLE IF NOT EXISTS "public"."usage_events" (...);

-- ============================================================================
-- CONSTRAINTS + INDEXES
-- ============================================================================

DO $$ BEGIN
    ALTER TABLE "public"."credit_accounts"
        ADD CONSTRAINT "credit_accounts_account_id_key" UNIQUE ("account_id");
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
    ALTER TABLE "public"."distributed_locks"
        ADD CONSTRAINT "distributed_locks_lock_key_key" UNIQUE ("lock_key");
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

DO $$ BEGIN
    ALTER TABLE "public"."webhook_events"
        ADD CONSTRAINT "webhook_events_event_id_key" UNIQUE ("event_id");
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- Race-safe daily-refresh guard: one row per account per day. The atomic
-- refresh function relies on INSERT ... ON CONFLICT DO NOTHING against this
-- constraint, so the app layer never needs a read-then-write balance update.
DO $$ BEGIN
    ALTER TABLE "public"."daily_refresh_tracking"
        ADD CONSTRAINT "daily_refresh_tracking_account_date_key" UNIQUE ("account_id", "refresh_date");
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- FIX #1 (balance atomicity): the DB is the last line of defense against
-- overdraft and corrupted balances. balance and every credit layer must be
-- non-negative; only the atomic_* functions may write these columns.
DO $$ BEGIN
    ALTER TABLE "public"."credit_accounts"
        ADD CONSTRAINT "credit_accounts_balance_nonnegative" CHECK ("balance" >= 0),
        ADD CONSTRAINT "credit_accounts_event_nonnegative" CHECK ("credits_event" >= 0),
        ADD CONSTRAINT "credit_accounts_daily_nonnegative" CHECK ("credits_daily" >= 0),
        ADD CONSTRAINT "credit_accounts_monthly_used_nonnegative" CHECK ("credits_monthly_used" >= 0),
        ADD CONSTRAINT "credit_accounts_monthly_total_nonnegative" CHECK ("credits_monthly_total" >= 0),
        ADD CONSTRAINT "credit_accounts_purchased_nonnegative" CHECK ("credits_purchased" >= 0),
        ADD CONSTRAINT "credit_accounts_free_nonnegative" CHECK ("credits_free" >= 0);
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

CREATE INDEX IF NOT EXISTS "idx_credit_accounts_account_id"
    ON "public"."credit_accounts" USING "btree" ("account_id");
CREATE INDEX IF NOT EXISTS "idx_credit_accounts_provider"
    ON "public"."credit_accounts" USING "btree" ("provider");
CREATE INDEX IF NOT EXISTS "idx_credit_accounts_stripe_customer"
    ON "public"."credit_accounts" USING "btree" ("stripe_customer_id")
    WHERE ("stripe_customer_id" IS NOT NULL);
CREATE INDEX IF NOT EXISTS "idx_credit_accounts_tier"
    ON "public"."credit_accounts" USING "btree" ("tier");
CREATE INDEX IF NOT EXISTS "idx_credit_ledger_account_id"
    ON "public"."credit_ledger" USING "btree" ("account_id");
CREATE INDEX IF NOT EXISTS "idx_credit_ledger_created_at"
    ON "public"."credit_ledger" USING "btree" ("created_at");
CREATE UNIQUE INDEX IF NOT EXISTS "idx_credit_ledger_idempotency"
    ON "public"."credit_ledger" USING "btree" ("idempotency_key")
    WHERE ("idempotency_key" IS NOT NULL);
CREATE INDEX IF NOT EXISTS "idx_credit_ledger_stripe_event"
    ON "public"."credit_ledger" USING "btree" ("stripe_event_id")
    WHERE ("stripe_event_id" IS NOT NULL);
CREATE INDEX IF NOT EXISTS "idx_daily_refresh_account_date"
    ON "public"."daily_refresh_tracking" USING "btree" ("account_id", "refresh_date");
CREATE INDEX IF NOT EXISTS "idx_renewal_processing_account_period"
    ON "public"."renewal_processing" USING "btree" ("account_id", "period_start");

-- FIX #2 (webhook idempotency ops): fast scan for pending/stuck/failed events
-- (stuck takeover + retry sweeps) and housekeeping of completed history.
CREATE INDEX IF NOT EXISTS "idx_webhook_events_status_started"
    ON "public"."webhook_events" USING "btree" ("status", "processing_started_at")
    WHERE ("status" IN ('pending', 'processing', 'failed'));

-- ============================================================================
-- ATOMIC CREDIT FUNCTIONS
-- ============================================================================

-- atomic_add_credits (three-tier, SHA256 idempotency)
CREATE OR REPLACE FUNCTION "public"."atomic_add_credits"(
    "p_account_id" "uuid",
    "p_amount" integer,
    "p_credit_type" "text" DEFAULT 'purchased'::"text",
    "p_description" "text" DEFAULT 'Credit added'::"text",
    "p_type" "text" DEFAULT 'purchase'::"text",
    "p_stripe_event_id" "text" DEFAULT NULL::"text",
    "p_idempotency_key" "text" DEFAULT NULL::"text"
) RETURNS "jsonb"
    LANGUAGE "plpgsql"
    AS $$
DECLARE
    v_new_balance INTEGER;
    v_ledger_id UUID;
BEGIN
    IF p_idempotency_key IS NOT NULL THEN
        IF EXISTS (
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
    END IF;

    IF p_credit_type = 'event' THEN
        UPDATE public.credit_accounts
        SET credits_event = credits_event + p_amount,
            balance = balance + p_amount,
            updated_at = NOW()
        WHERE account_id = p_account_id
        RETURNING balance INTO v_new_balance;
    ELSIF p_credit_type = 'free' THEN
        UPDATE public.credit_accounts
        SET credits_free = credits_free + p_amount,
            balance = balance + p_amount,
            updated_at = NOW()
        WHERE account_id = p_account_id
        RETURNING balance INTO v_new_balance;
    ELSIF p_credit_type = 'purchased' THEN
        UPDATE public.credit_accounts
        SET credits_purchased = credits_purchased + p_amount,
            balance = balance + p_amount,
            updated_at = NOW()
        WHERE account_id = p_account_id
        RETURNING balance INTO v_new_balance;
    ELSE
        RETURN jsonb_build_object('success', false, 'error', 'invalid_credit_type');
    END IF;

    IF NOT FOUND THEN
        INSERT INTO public.credit_accounts (account_id, tier, credits_purchased, balance)
        VALUES (p_account_id, 'free', p_amount, p_amount)
        ON CONFLICT (account_id) DO UPDATE
        SET credits_purchased = credit_accounts.credits_purchased + p_amount,
            balance = credit_accounts.balance + p_amount
        RETURNING balance INTO v_new_balance;
    END IF;

    INSERT INTO public.credit_ledger (
        account_id, amount, balance_after, type, description,
        stripe_event_id, idempotency_key,
        from_event, from_free, from_purchased,
        metadata
    ) VALUES (
        p_account_id, p_amount, v_new_balance, p_type, p_description,
        p_stripe_event_id, p_idempotency_key,
        CASE WHEN p_credit_type = 'event' THEN p_amount ELSE 0 END,
        CASE WHEN p_credit_type = 'free' THEN p_amount ELSE 0 END,
        CASE WHEN p_credit_type = 'purchased' THEN p_amount ELSE 0 END,
        jsonb_build_object('credit_type', p_credit_type)
    )
    RETURNING id INTO v_ledger_id;

    RETURN jsonb_build_object(
        'success', true,
        'ledger_id', v_ledger_id,
        'new_balance', v_new_balance
    );
END;
$$;

-- atomic_reset_monthly_credits (preserves daily/non-expiring)
CREATE OR REPLACE FUNCTION "public"."atomic_reset_monthly_credits"(
    "p_account_id" "uuid",
    "p_monthly_total" integer,
    "p_description" "text" DEFAULT 'Monthly credit renewal'::"text",
    "p_stripe_event_id" "text" DEFAULT NULL::"text"
) RETURNS "jsonb"
    LANGUAGE "plpgsql"
    AS $$
DECLARE
    v_old_monthly_used INTEGER;
    v_new_balance INTEGER;
    v_ledger_id UUID;
BEGIN
    SELECT credits_monthly_used
    INTO v_old_monthly_used
    FROM public.credit_accounts
    WHERE account_id = p_account_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;

    UPDATE public.credit_accounts
    SET
        credits_monthly_used = 0,
        credits_monthly_total = p_monthly_total,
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
        stripe_event_id, from_monthly, metadata
    ) VALUES (
        p_account_id, p_monthly_total - COALESCE(v_old_monthly_used, 0), v_new_balance,
        'renewal', p_description, p_stripe_event_id, p_monthly_total,
        jsonb_build_object(
            'monthly_total', p_monthly_total,
            'previous_used', COALESCE(v_old_monthly_used, 0)
        )
    )
    RETURNING id INTO v_ledger_id;

    RETURN jsonb_build_object(
        'success', true,
        'ledger_id', v_ledger_id,
        'new_balance', v_new_balance
    );
END;
$$;

-- atomic_use_credits (priority: event>daily>monthly>purchased>free, no overdraft)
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
BEGIN
    SELECT * INTO v_account
    FROM public.credit_accounts
    WHERE account_id = p_account_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;

    -- Idempotency check (same key = same deduction, return previous result shape)
    IF p_idempotency_key IS NOT NULL THEN
        IF EXISTS (
            SELECT 1 FROM public.credit_ledger
            WHERE idempotency_key = p_idempotency_key
        ) THEN
            -- Replay must return the ORIGINAL split, not zeroes: callers refund
            -- by bucket, and a missing split would refund the wrong bucket.
            RETURN (
                SELECT jsonb_build_object(
                    'success', true,
                    'duplicate', true,
                    'new_balance', v_account.balance,
                    'amount_deducted', ledger.amount,
                    'from_event', ledger.from_event,
                    'from_daily', ledger.from_daily,
                    'from_monthly', ledger.from_monthly,
                    'from_purchased', ledger.from_purchased,
                    'from_free', ledger.from_free
                )
                FROM public.credit_ledger ledger
                WHERE ledger.idempotency_key = p_idempotency_key
                LIMIT 1
            );
        END IF;
    END IF;

    v_event := COALESCE(v_account.credits_event, 0);
    v_daily := COALESCE(v_account.credits_daily, 0);
    v_monthly_total := COALESCE(v_account.credits_monthly_total, 0);
    v_monthly_used := COALESCE(v_account.credits_monthly_used, 0);
    v_purchased := COALESCE(v_account.credits_purchased, 0);
    v_free := COALESCE(v_account.credits_free, 0);
    v_remaining := p_amount;

    -- 1. event credits
    IF v_remaining > 0 AND v_event > 0 THEN
        v_from_event := LEAST(v_remaining, v_event);
        v_remaining := v_remaining - v_from_event;
        v_event := v_event - v_from_event;
    END IF;

    -- 2. daily credits
    IF v_remaining > 0 AND v_daily > 0 THEN
        v_from_daily := LEAST(v_remaining, v_daily);
        v_remaining := v_remaining - v_from_daily;
        v_daily := v_daily - v_from_daily;
    END IF;

    -- 3. monthly credits (track used)
    IF v_remaining > 0 THEN
        DECLARE
            v_monthly_available INTEGER := v_monthly_total - v_monthly_used;
        BEGIN
            IF v_monthly_available > 0 THEN
                v_from_monthly := LEAST(v_remaining, v_monthly_available);
                v_remaining := v_remaining - v_from_monthly;
                v_monthly_used := v_monthly_used + v_from_monthly;
            END IF;
        END;
    END IF;

    -- 4. purchased credits
    IF v_remaining > 0 AND v_purchased > 0 THEN
        v_from_purchased := LEAST(v_remaining, v_purchased);
        v_remaining := v_remaining - v_from_purchased;
        v_purchased := v_purchased - v_from_purchased;
    END IF;

    -- 5. free credits
    IF v_remaining > 0 AND v_free > 0 THEN
        v_from_free := LEAST(v_remaining, v_free);
        v_remaining := v_remaining - v_from_free;
        v_free := v_free - v_from_free;
    END IF;

    IF v_remaining > 0 THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'insufficient_balance',
            'shortfall', v_remaining
        );
    END IF;

    v_new_balance := v_event + v_daily + (v_monthly_total - v_monthly_used) + v_purchased + v_free;

    UPDATE public.credit_accounts
    SET
        credits_event = v_event,
        credits_daily = v_daily,
        credits_monthly_used = v_monthly_used,
        credits_purchased = v_purchased,
        credits_free = v_free,
        balance = v_new_balance,
        updated_at = NOW()
    WHERE account_id = p_account_id;

    INSERT INTO public.credit_ledger (
        account_id, amount, balance_after, type, description,
        thread_id, message_id, idempotency_key,
        from_event, from_daily, from_monthly, from_purchased, from_free,
        metadata
    ) VALUES (
        p_account_id, -p_amount, v_new_balance, 'usage', p_description,
        p_thread_id, p_message_id, p_idempotency_key,
        v_from_event, v_from_daily, v_from_monthly, v_from_purchased, v_from_free,
        jsonb_build_object(
            'deduction_breakdown', jsonb_build_object(
                'from_event', v_from_event,
                'from_daily', v_from_daily,
                'from_monthly', v_from_monthly,
                'from_purchased', v_from_purchased,
                'from_free', v_from_free
            )
        )
    )
    RETURNING id INTO v_ledger_id;

    RETURN jsonb_build_object(
        'success', true,
        'ledger_id', v_ledger_id,
        'new_balance', v_new_balance,
        'amount_deducted', p_amount,
        'from_event', v_from_event,
        'from_daily', v_from_daily,
        'from_monthly', v_from_monthly,
        'from_purchased', v_from_purchased,
        'from_free', v_from_free
    );
END;
$$;

-- check_renewal_already_processed (period-level dedup guard)
CREATE OR REPLACE FUNCTION "public"."check_renewal_already_processed"(
    "p_account_id" "uuid",
    "p_period_start" bigint
) RETURNS boolean
    LANGUAGE "plpgsql"
    AS $$
BEGIN
    RETURN EXISTS (
        SELECT 1 FROM public.renewal_processing
        WHERE account_id = p_account_id AND period_start = p_period_start
    );
END;
$$;

-- FIX #1: atomic daily refresh. Race-safe against concurrent invocations via
-- INSERT ... ON CONFLICT DO NOTHING on the (account_id, refresh_date) unique
-- constraint, and balance-safe by computing the new balance under FOR UPDATE
-- in a single statement. The app layer must call this RPC instead of doing
-- read-modify-write updates on credit_accounts.balance.
CREATE OR REPLACE FUNCTION "public"."atomic_refresh_daily_credits"(
    "p_account_id" "uuid",
    "p_daily_amount" integer
) RETURNS "jsonb"
    LANGUAGE "plpgsql"
    AS $$
DECLARE
    v_today DATE := (NOW() AT TIME ZONE 'UTC')::DATE;
    v_claimed UUID;
    v_current_daily INTEGER;
    v_current_total INTEGER;
    v_new_balance INTEGER;
BEGIN
    IF p_daily_amount < 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'invalid_amount');
    END IF;

    -- Claim today's refresh slot. Second caller for the same day gets no row
    -- back and is reported as a duplicate.
    INSERT INTO public.daily_refresh_tracking (account_id, refresh_date, credits_refreshed)
    VALUES (p_account_id, v_today, p_daily_amount)
    ON CONFLICT (account_id, refresh_date) DO NOTHING
    RETURNING id INTO v_claimed;

    IF v_claimed IS NULL THEN
        RETURN jsonb_build_object('success', true, 'duplicate', true);
    END IF;

    -- Recompute balance from layer columns under row lock so concurrent
    -- deductions cannot be lost or double-counted.
    UPDATE public.credit_accounts
    SET credits_daily = p_daily_amount,
        balance = COALESCE(credits_event, 0)
                  + p_daily_amount
                  + (COALESCE(credits_monthly_total, 0) - COALESCE(credits_monthly_used, 0))
                  + COALESCE(credits_purchased, 0)
                  + COALESCE(credits_free, 0),
        last_daily_refresh = NOW(),
        updated_at = NOW()
    WHERE account_id = p_account_id
    RETURNING credits_daily, balance INTO v_current_daily, v_new_balance;

    IF NOT FOUND THEN
        -- Account row vanished between claim and update; release the claim so
        -- a retry after account creation is not blocked for the whole day.
        DELETE FROM public.daily_refresh_tracking WHERE id = v_claimed;
        RETURN jsonb_build_object('success', false, 'error', 'account_not_found');
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'duplicate', false,
        'daily_amount', v_current_daily,
        'new_balance', v_new_balance
    );
END;
$$;

-- FIX #2 ops: housekeeping for completed webhook events. Completed events are
-- kept briefly as an idempotency tombstone against Stripe replays, then
-- pruned. Call from a cron job / pg_cron schedule.
CREATE OR REPLACE FUNCTION "public"."cleanup_old_webhook_events"(
    "p_keep_days" integer DEFAULT 30
) RETURNS integer
    LANGUAGE "plpgsql"
    AS $$
DECLARE
    v_deleted INTEGER;
BEGIN
    DELETE FROM public.webhook_events
    WHERE status = 'completed'
      AND created_at < NOW() - (p_keep_days || ' days')::INTERVAL;
    GET DIAGNOSTICS v_deleted = ROW_COUNT;
    RETURN v_deleted;
END;
$$;

-- ============================================================================
-- DISTRIBUTED LOCK FUNCTIONS
-- ============================================================================

CREATE OR REPLACE FUNCTION "public"."acquire_distributed_lock"(
    "p_lock_key" "text",
    "p_holder_id" "text",
    "p_timeout_seconds" integer DEFAULT 300
) RETURNS boolean
    LANGUAGE "plpgsql"
    AS $$
DECLARE
    v_now TIMESTAMPTZ := NOW();
    v_expires_at TIMESTAMPTZ := v_now + (p_timeout_seconds || ' seconds')::INTERVAL;
BEGIN
    -- Clean up expired locks
    DELETE FROM public.distributed_locks WHERE expires_at < v_now;

    -- Try to acquire
    INSERT INTO public.distributed_locks (lock_key, holder_id, acquired_at, expires_at)
    VALUES (p_lock_key, p_holder_id, v_now, v_expires_at)
    ON CONFLICT (lock_key) DO NOTHING;

    -- Check if acquisition succeeded
    RETURN EXISTS (
        SELECT 1 FROM public.distributed_locks
        WHERE lock_key = p_lock_key AND holder_id = p_holder_id
    );
END;
$$;

CREATE OR REPLACE FUNCTION "public"."release_distributed_lock"(
    "p_lock_key" "text",
    "p_holder_id" "text"
) RETURNS boolean
    LANGUAGE "plpgsql"
    AS $$
BEGIN
    DELETE FROM public.distributed_locks
    WHERE lock_key = p_lock_key AND holder_id = p_holder_id;

    RETURN FOUND;
END;
$$;

-- ============================================================================
-- GRANTS (service role only; host apps adjust to their auth model)
-- ============================================================================

-- Note: For Supabase, keep these functions locked to service_role. For plain
-- Postgres behind a trusted backend, adjust grants to your app's DB role.
