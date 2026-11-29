"""First billing read and Stripe checkout must use one durable account."""

from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from billing_kit.api import create_billing_router
from billing_kit.credits.integration import billing_integration
from billing_kit.credits.manager import credit_manager
from billing_kit.shared.models import CreditBalance


ACCOUNT = "22222222-2222-2222-2222-222222222222"


def _client():
    app = FastAPI()

    async def account_id():
        return ACCOUNT

    app.include_router(create_billing_router(get_account_id=account_id))
    return TestClient(app)


def test_checkout_provisions_account_and_reuses_customer(monkeypatch):
    import stripe

    calls = []
    customer_id = None

    async def ensure(account_id):
        calls.append(("ensure", account_id))

    async def balance(account_id, use_cache=True):
        calls.append(("balance", use_cache))
        return CreditBalance(total=0, stripe_customer_id=customer_id)

    async def save(account_id, value):
        nonlocal customer_id
        customer_id = value
        calls.append(("save", value))
        return True

    def create_customer(**kwargs):
        calls.append(("create", kwargs["idempotency_key"]))
        return SimpleNamespace(id="cus_one")

    def create_session(**kwargs):
        calls.append(("checkout", kwargs["customer"]))
        return SimpleNamespace(url="https://checkout.stripe.test/session")

    monkeypatch.setenv("STRIPE_SECRET_KEY", "sk_test_local")
    monkeypatch.setattr(credit_manager, "ensure_account", ensure)
    monkeypatch.setattr(credit_manager, "get_balance", balance)
    monkeypatch.setattr(credit_manager, "update_stripe_customer_id", save)
    monkeypatch.setattr(stripe.Customer, "create", create_customer)
    monkeypatch.setattr(stripe.checkout.Session, "create", create_session)
    client = _client()
    for _ in range(2):
        assert client.post("/billing/purchase-credits", json={"credits": 500}).status_code == 200
    assert calls.count(("create", f"billing-customer:{ACCOUNT}")) == 1
    assert calls.count(("balance", False)) == 2
    assert calls.count(("checkout", "cus_one")) == 2


@pytest.mark.asyncio
async def test_can_run_provisions_missing_account_before_balance(monkeypatch):
    calls = []

    async def ensure(_account_id):
        calls.append("ensure")

    async def refresh(_account_id):
        calls.append("refresh")
        return False, 0

    async def balance(_account_id, use_cache=True):
        calls.append("balance")
        return CreditBalance(total=1)

    monkeypatch.setattr(credit_manager, "ensure_account", ensure)
    monkeypatch.setattr(credit_manager, "get_balance", balance)
    monkeypatch.setattr(
        "billing_kit.credits.daily_refresh.check_and_refresh_daily_credit_cycle",
        refresh,
    )
    allowed, _message = await billing_integration.check_and_reserve_credits(ACCOUNT)
    assert allowed is True
    assert calls == ["ensure", "refresh", "balance"]


def test_account_state_reads_balance_after_daily_check(monkeypatch):
    calls = []

    async def check(_account_id):
        calls.append("refresh")
        return True, "ready"

    async def balance(_account_id, use_cache=True):
        calls.append("balance")
        return CreditBalance(total=5, daily=5)

    monkeypatch.setattr(billing_integration, "check_and_reserve_credits", check)
    monkeypatch.setattr(credit_manager, "get_balance", balance)
    response = _client().get("/billing/account-state")
    assert response.status_code == 200
    assert response.json()["credits"]["total"] == 5
    assert calls == ["refresh", "balance"]


@pytest.mark.parametrize("subscription_provider", ["appstore", "stripe"])
def test_paid_account_reports_subscription_source(monkeypatch, subscription_provider):
    from billing_kit import runtime

    class Query:
        def select(self, _fields):
            return self

        def eq(self, _field, _value):
            return self

        async def execute(self):
            return SimpleNamespace(data=[{
                "subscription_provider": subscription_provider,
                "subscription_expires_at": "2030-01-01T00:00:00Z",
            }])

    async def get_db():
        return SimpleNamespace(from_=lambda _name: Query())

    async def check(_account_id):
        return True, "ready"

    async def balance(_account_id, use_cache=True):
        return CreditBalance(total=5, tier="plus", provider="stripe")

    monkeypatch.setattr(runtime, "get_db", get_db)
    monkeypatch.setattr(billing_integration, "check_and_reserve_credits", check)
    monkeypatch.setattr(credit_manager, "get_balance", balance)
    response = _client().get("/billing/account-state")
    assert response.status_code == 200
    assert response.json()["provider"] == subscription_provider


@pytest.mark.parametrize("status,expected", [("ready", True), ("canceled", False)])
def test_account_state_reports_stripe_checkout_pending(monkeypatch, status, expected):
    from billing_kit import runtime

    class Query:
        def __init__(self, table):
            self.table = table

        def select(self, _fields):
            return self

        def eq(self, _field, _value):
            return self

        async def execute(self):
            rows = [{"status": status}] if self.table == "stripe_subscription_checkouts" else [{}]
            return SimpleNamespace(data=rows)

    async def get_db():
        return SimpleNamespace(from_=lambda table: Query(table))

    async def check(_account_id):
        return True, "ready"

    async def balance(_account_id, use_cache=True):
        return CreditBalance(total=5, tier="free")

    monkeypatch.setattr(runtime, "get_db", get_db)
    monkeypatch.setattr(billing_integration, "check_and_reserve_credits", check)
    monkeypatch.setattr(credit_manager, "get_balance", balance)
    response = _client().get("/billing/account-state")
    assert response.status_code == 200
    assert response.json()["subscription_checkout_pending"] is expected


@pytest.mark.parametrize("status,expected", [
    ("active", True), ("unpaid", True), ("paused", True), ("canceled", False),
])
def test_account_state_exposes_stripe_subscription_block(monkeypatch, status, expected):
    from billing_kit import runtime

    class Query:
        def __init__(self, table):
            self.table = table

        def select(self, _fields):
            return self

        def eq(self, _field, _value):
            return self

        async def execute(self):
            rows = ([{"stripe_subscription_id": "sub_one",
                      "stripe_subscription_status": status}]
                    if self.table == "credit_accounts" else [])
            return SimpleNamespace(data=rows)

    monkeypatch.setattr(runtime, "get_db", AsyncMock(
        return_value=SimpleNamespace(from_=lambda table: Query(table))))
    monkeypatch.setattr(billing_integration, "check_and_reserve_credits",
                        AsyncMock(return_value=(True, "ready")))
    monkeypatch.setattr(credit_manager, "get_balance", AsyncMock(
        return_value=CreditBalance(total=5, tier="free")))
    response = _client().get("/billing/account-state")
    assert response.status_code == 200
    assert response.json()["stripe_subscription_blocks_checkout"] is expected
    assert response.json()["subscription_checkout_pending"] is expected
