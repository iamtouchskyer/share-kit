# billing-kit

Shared billing engine for Suri projects: credit ledger, LLM token pricing,
and Stripe integration.

## Architecture

```
billing-kit/
├── src/billing_kit/
│   ├── config.py            # BillingDefaults + tier registry (env/DB loaders)
│   ├── runtime.py           # Host-injected DB/cache clients
│   ├── api.py               # FastAPI router factory (webhooks + billing API)
│   ├── credits/
│   │   ├── manager.py       # CreditManager: add/use/reset via atomic RPCs
│   │   ├── calculator.py    # Token -> USD cost (in/out/cache-read/cache-write)
│   │   ├── pricing_cache.py # model_pricing table cache (Redis + memory)
│   │   ├── daily_refresh.py # Daily tier refresh via atomic RPC
│   │   ├── integration.py   # Pre-run credit check + usage deduction
│   │   └── usage_sync.py    # usage_events -> credit deduction reconciliation
│   ├── external/
│   │   ├── base.py          # PaymentProvider ABC
│   │   └── stripe/          # Provider + webhook service + event handlers
│   ├── shared/              # models, exceptions, cache utils, metrics
│   └── utils/               # idempotency keys, webhook/distributed/renewal locks
├── migrations/
│   ├── 0001_billing_core.sql  # Core tables + atomic functions + indexes
│   ├── 0002_daily_expiry.sql  # rolling daily expiry, refunds, App Store grants
│   └── 0003_credit_holds.sql  # reserve, capture, and release credits
└── tests/
```

## Design invariants

1. **Balance atomicity** — `credit_accounts.balance` is only written by the
   `atomic_*` SQL functions under row lock. App code never does
   read-modify-write on balances. DB CHECK constraints make negative
   balances impossible (no overdraft).
2. **Idempotency everywhere** — SHA-256 idempotency keys on the credit
   ledger (unique partial index); Stripe webhooks claimed exactly once via
   the `webhook_events` unique `event_id` + pending/processing/failed state
   machine with stuck-event takeover. Only completed events return 200;
   unfinished claims return 500 for Stripe redelivery. Paid Checkout sessions
   grant one-time credits; `invoice.paid` grants subscription credits once per
   invoice through `subscription_grants`.
3. **Configurable tiers** — the kit ships example tiers only. Hosts load
   production tiers from `BILLING_TIERS_JSON` env or a `billing_tiers`
   table via `load_tiers()`. Prices are never hardcoded per app.
4. **Optional dependencies** — core has zero hard deps; `stripe`, `supabase`,
   `redis`, `fastapi`, `prometheus-client` are extras.

## Installation

```bash
pip install -e 'billing-kit[all]'      # everything
pip install -e 'billing-kit[stripe,supabase,redis,fastapi]'  # typical host
```

## Host integration (Route A)

```python
from billing_kit import configure_runtime, load_tiers
from billing_kit.api import create_billing_router

# 1. At startup: inject your DB/cache clients
configure_runtime(
    db_factory=lambda: build_supabase_async_client(),   # zero-arg -> client
    cache_client=redis_cache,                            # optional
)

# 2. Load production tiers (env var first, then billing_tiers table)
await load_tiers()

# 3. Mount the API (host supplies the auth dependency)
app.include_router(
    create_billing_router(get_account_id=my_auth_dependency),
)
```

### Endpoints mounted

| Route | Semantics |
|---|---|
| `POST /webhooks/stripe` | 400 bad signature, 200 duplicate/permanent, 500 retriable |
| `GET /billing/catalog` | host catalog when `catalog_provider` is supplied |
| `GET /billing/account-state` | 5-layer balance breakdown, tier, entitlement + can_run |
| `GET /billing/can-run` | lightweight pre-run gate |
| `POST /billing/purchase-credits` | Stripe checkout; fixed `pack_id` in catalog mode |
| `POST /billing/checkout/subscription` | tier checkout; fixed `plan_key` in catalog mode |
| `POST /billing/subscriptions/cancel` | cancel at period end |

### Realtime deduction from an agent loop

```python
from billing_kit.credits.integration import billing_integration

# Before a run: gate on balance (also triggers the daily refresh RPC)
can_run, message = await billing_integration.check_and_reserve_credits(account_id)

# After each LLM call:
result = await billing_integration.deduct_usage(
    account_id=account_id,
    prompt_tokens=usage.prompt_tokens,
    completion_tokens=usage.completion_tokens,
    model=usage.model,
    thread_id=thread_id,
    message_id=message_id,   # idempotency: replays never double-charge
)
```

## Database

Apply `migrations/0001_billing_core.sql` through
`migrations/0006_capture_current_buckets.sql` in numeric order
against the host project's Postgres/Supabase instance. All migrations are
append-only. The first two create:

- Tables: `credit_accounts`, `credit_ledger`, `daily_refresh_tracking`,
  `webhook_events`, `distributed_locks`, `renewal_processing`,
  `model_pricing`, `daily_credit_expiry_tracking`, `subscription_grants`,
  `appstore_transactions`, `appstore_subscription_owners`
- Atomic functions: `atomic_add_credits`, `atomic_use_credits`,
  `atomic_reset_monthly_credits`, `atomic_expire_daily_credits`,
  `atomic_refresh_daily_credits`, `atomic_refund_credits`,
  `atomic_grant_appstore_credits`, `atomic_apply_subscription_renewal`
- Daily credits accumulate once per UTC day. The account's first grant sets a
  rolling seven-day anchor; day 6 retains the bucket, day 7 starts a new cycle,
  and expiry writes a negative `expiry` ledger row.
- App Store transaction ids are globally unique claims; both consumables and
  subscription chains are permanently bound to one account UUID.
- Locks: `acquire_distributed_lock`, `release_distributed_lock`
- Guards: `check_renewal_already_processed`, `cleanup_old_webhook_events`

The third migration adds `credit_holds` plus `atomic_hold_credits`,
`atomic_capture_hold`, `atomic_release_hold`, and `atomic_expire_holds`.
Install the current package and apply all six in order before enabling a host
that uses `CreditHolds`.

For the 0.4.1 refund upgrade, reapply the pinned `0002_daily_expiry.sql`
and `0003_credit_holds.sql` function definitions, then apply `0004_appstore_refunds.sql`
and `0005_appstore_refund_permissions.sql` in one transaction. Earlier 0.4 releases
updated grant and spend functions in migrations 0002/0003, so applying 0004 alone
is insufficient. Migration 0005 restricts refund tables and RPCs to the service role.
Migration 0006 captures from the account's current buckets, records the actual
split, and allows `CreditHolds.capture(hold_id, amount=actual)` for partial use.

Schedule `SELECT cleanup_old_webhook_events(30);` from cron/pg_cron.

## Environment variables

| Var | Purpose |
|---|---|
| `STRIPE_SECRET_KEY` | `sk_...` server key |
| `STRIPE_WEBHOOK_SECRET` | `whsec_...`; mandatory outside LOCAL |
| `STRIPE_PRICE_{TIER}_MONTHLY/_YEARLY` | fallback price-id mapping |
| `BILLING_TIERS_JSON` | full tier table as JSON (wins over DB) |
| `BILLING_ENV` | `local` / `dev` / `staging` / `production` |
| `BILLING_ADMIN_USER_IDS` | comma-separated admin account IDs |
| `SUPABASE_URL` + `SUPABASE_SERVICE_ROLE_KEY` | default DB client |
| `BILLING_REDIS_URL` / `REDIS_URL` | default cache client |

## Tests

```bash
cd billing-kit && python3 -m pytest tests/ -q
```
