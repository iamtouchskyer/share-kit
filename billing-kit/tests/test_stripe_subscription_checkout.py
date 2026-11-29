"""Subscription Checkout retries must reuse one durable Stripe attempt."""

from types import SimpleNamespace

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from billing_kit import stripe_subscription_checkout as checkout
from billing_kit.api import create_billing_router


ACCOUNT = "22222222-2222-2222-2222-222222222222"
ATTEMPT = "33333333-3333-3333-3333-333333333333"


def _stripe():
    calls = []

    def create(**kwargs):
        calls.append(kwargs)
        return SimpleNamespace(
            id="cs_one", url="https://checkout.stripe.test/one", expires_at=4102444800,
        )

    session = SimpleNamespace(create=create, retrieve=lambda _id: None)
    return SimpleNamespace(checkout=SimpleNamespace(Session=session)), calls


def _args(stripe):
    async def customer():
        return "cus_one"

    return dict(stripe=stripe, account_id=ACCOUNT, customer=customer,
                plan_key="plus", price_id="price_plus", tier="plus",
                billing_period="monthly", base_url="https://poster-it.fly.dev")


@pytest.mark.asyncio
async def test_new_attempt_uses_one_stripe_idempotency_key(monkeypatch):
    stripe, calls = _stripe()
    decisions = iter(({"status": "create", "attempt_id": ATTEMPT}, {"success": True}))
    rpc_calls = []

    async def rpc(name, values):
        rpc_calls.append((name, values))
        return next(decisions)

    monkeypatch.setattr(checkout, "_rpc", rpc)
    url = await checkout.create(**_args(stripe))
    assert url == "https://checkout.stripe.test/one"
    assert len(calls) == 1
    assert calls[0]["idempotency_key"] == f"billing-subscription-checkout:{ATTEMPT}"
    assert calls[0]["metadata"]["billing_checkout_attempt"] == ATTEMPT
    assert rpc_calls[1][0] == "record_stripe_subscription_checkout"
    assert rpc_calls[1][1]["p_session_id"] == "cs_one"


@pytest.mark.asyncio
async def test_completed_attempt_records_subscription_identity(monkeypatch):
    values = []

    async def rpc(_name, payload):
        values.append(payload)
        return {"success": True}

    monkeypatch.setattr(checkout, "_rpc", rpc)
    await checkout.finish({"id": "cs_one", "subscription": "sub_one", "metadata": {
        "account_id": ACCOUNT, "billing_checkout_attempt": ATTEMPT,
    }}, "completed")
    assert values[0]["p_subscription_id"] == "sub_one"


@pytest.mark.asyncio
async def test_ready_attempt_reuses_url_without_new_session(monkeypatch):
    stripe, calls = _stripe()

    async def rpc(_name, _values):
        return {"status": "ready", "checkout_url": "https://checkout.stripe.test/one"}

    monkeypatch.setattr(checkout, "_rpc", rpc)
    assert await checkout.create(**_args(stripe)) == "https://checkout.stripe.test/one"
    assert calls == []


@pytest.mark.asyncio
async def test_active_or_pending_subscription_blocks_checkout(monkeypatch):
    stripe, calls = _stripe()
    for state in ("subscription_exists", "in_progress", "manual_review", "completed"):
        async def rpc(_name, _values):
            return {"status": state}

        monkeypatch.setattr(checkout, "_rpc", rpc)
        with pytest.raises(checkout.CheckoutBlocked):
            await checkout.create(**_args(stripe))
    assert calls == []


@pytest.mark.asyncio
async def test_expired_session_must_be_confirmed_by_stripe(monkeypatch):
    stripe, calls = _stripe()
    stripe.checkout.Session.retrieve = lambda _id: SimpleNamespace(
        id="cs_old", status="expired", url=None,
    )
    decisions = iter((
        {"status": "needs_check", "attempt_id": ATTEMPT, "session_id": "cs_old"},
        {"success": True},
        {"status": "create", "attempt_id": "44444444-4444-4444-4444-444444444444"},
        {"success": True},
    ))

    async def rpc(_name, _values):
        return next(decisions)

    monkeypatch.setattr(checkout, "_rpc", rpc)
    assert await checkout.create(**_args(stripe)) == "https://checkout.stripe.test/one"
    assert len(calls) == 1


@pytest.mark.asyncio
async def test_paid_attempt_mismatch_retries_but_legacy_checkout_is_allowed(monkeypatch):
    calls = []

    async def rpc(name, _values):
        calls.append(name)
        return {"success": False, "error": "attempt_mismatch"}

    monkeypatch.setattr(checkout, "_rpc", rpc)
    await checkout.finish({"id": "cs_legacy", "metadata": {"account_id": ACCOUNT}}, "completed")
    assert calls == []
    session = {"id": "cs_one", "metadata": {
        "account_id": ACCOUNT, "billing_checkout_attempt": ATTEMPT,
    }}
    with pytest.raises(RuntimeError):
        await checkout.finish(session, "completed")
    await checkout.finish(session, "expired")
    assert len(calls) == 2


@pytest.mark.parametrize("provider,tier", [("stripe", "plus"), (None, "free")])
@pytest.mark.parametrize("config", ["", "bpc_poster"])
def test_portal_uses_only_the_authenticated_stripe_customer(monkeypatch, provider, tier, config):
    monkeypatch.setenv("STRIPE_PORTAL_CONFIGURATION_ID", config)
    import stripe
    from billing_kit import runtime

    class Query:
        def select(self, _fields):
            return self

        def eq(self, _field, value):
            assert value == ACCOUNT
            return self

        async def execute(self):
            return SimpleNamespace(data=[{
                "subscription_provider": provider, "tier": tier,
                "stripe_subscription_id": "sub_one", "stripe_customer_id": "cus_one",
            }])

    class Db:
        def from_(self, name):
            assert name == "credit_accounts"
            return Query()

    async def get_db():
        return Db()

    async def account_id():
        return ACCOUNT

    calls = []

    def create_portal(**kwargs):
        calls.append(kwargs)
        return SimpleNamespace(url="https://billing.stripe.test/portal")

    monkeypatch.setenv("STRIPE_SECRET_KEY", "sk_test_local")
    monkeypatch.setenv("BILLING_FRONTEND_URL", "https://poster-it.fly.dev")
    monkeypatch.setattr(runtime, "get_db", get_db)
    monkeypatch.setattr(stripe.billing_portal.Session, "create", create_portal)
    app = FastAPI()
    app.include_router(create_billing_router(get_account_id=account_id))
    response = TestClient(app).post("/billing/subscriptions/portal")
    assert response.status_code == 200
    assert response.json() == {"portal_url": "https://billing.stripe.test/portal"}
    assert calls == [{"customer": "cus_one", "return_url": "https://poster-it.fly.dev/billing",
                      **({"configuration": config} if config else {})}]


def test_portal_rejects_account_without_current_stripe_subscription(monkeypatch):
    import stripe
    from billing_kit import runtime

    class Query:
        def select(self, _fields):
            return self

        def eq(self, _field, _value):
            return self

        async def execute(self):
            return SimpleNamespace(data=[{
                "subscription_provider": "appstore", "tier": "plus",
                "stripe_subscription_id": None, "stripe_customer_id": "cus_one",
            }])

    async def get_db():
        return SimpleNamespace(from_=lambda _name: Query())

    async def account_id():
        return ACCOUNT

    monkeypatch.setenv("STRIPE_SECRET_KEY", "sk_test_local")
    monkeypatch.setattr(runtime, "get_db", get_db)
    monkeypatch.setattr(stripe.billing_portal.Session, "create", lambda **_: pytest.fail("portal opened"))
    app = FastAPI()
    app.include_router(create_billing_router(get_account_id=account_id))
    assert TestClient(app).post("/billing/subscriptions/portal").status_code == 404


def test_subscription_route_rejects_pending_before_creating_customer(monkeypatch):
    from billing_kit import config
    from billing_kit.credits.manager import credit_manager

    async def account_id():
        return ACCOUNT

    async def ensure(_account_id):
        return None

    async def blocked(**_kwargs):
        raise checkout.CheckoutBlocked("A subscription or Checkout already exists")

    async def forbidden_customer(*_args, **_kwargs):
        raise AssertionError("Stripe customer must not be touched for a blocked Checkout")

    monkeypatch.setenv("STRIPE_SECRET_KEY", "sk_test_local")
    monkeypatch.setattr(config, "TIERS", {"plus": config.TierConfig(
        name="plus", display_name="Plus", monthly_credits=2000,
        price_ids={"monthly": "price_plus"},
    )})
    monkeypatch.setattr(credit_manager, "ensure_account", ensure)
    monkeypatch.setattr(credit_manager, "get_balance", forbidden_customer)
    monkeypatch.setattr(checkout, "create", blocked)
    app = FastAPI()
    app.include_router(create_billing_router(get_account_id=account_id))
    response = TestClient(app).post("/billing/checkout/subscription", json={"tier": "plus"})
    assert response.status_code == 409
