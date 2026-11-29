"""Payment webhooks must never acknowledge an unfinished grant."""

from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from billing_kit.external.stripe.handlers.checkout import CheckoutHandler
from billing_kit.external.stripe.handlers.invoice import InvoiceHandler
from billing_kit.external.stripe.webhooks import StripeWebhookService
from billing_kit.utils.locks import WebhookLock
from billing_kit.utils.locks.webhook_event_handlers import _retry_failed


@pytest.mark.parametrize("name,value", [
    ("FLY_APP_NAME", "lodestar-study-api"),
    ("ENVIRONMENT", "production"),
    ("APP_ENV", "prod"),
    ("ENV_MODE", "production"),
    ("POSTER_IT_PRODUCTION", "yes"),
])
def test_local_flag_cannot_skip_verification_on_a_deployment(monkeypatch, name, value):
    for marker in ("FLY_APP_NAME", "ENVIRONMENT", "APP_ENV", "ENV_MODE", "POSTER_IT_PRODUCTION"):
        monkeypatch.delenv(marker, raising=False)
    monkeypatch.setenv("BILLING_ENV", "local")
    monkeypatch.setenv(name, value)
    assert StripeWebhookService()._is_safe_to_skip_verification() is False


@pytest.mark.asyncio
@pytest.mark.parametrize("reason,success", [
    ("already_completed", True),
    ("in_progress", False),
    ("max_retries_exceeded", False),
])
async def test_only_completed_claims_are_acknowledged(monkeypatch, reason, success):
    service = StripeWebhookService()
    monkeypatch.setattr(service, "_verify_signature", lambda *_: {
        "id": "evt-1", "type": "payment_intent.succeeded",
    })
    claim = AsyncMock(return_value=(False, reason, None))
    monkeypatch.setattr(WebhookLock, "check_and_mark_processing", claim)
    result = await service.process_webhook(b"{}")
    assert result[0] is success
    assert result[1] == (None if success else f"temporary:{reason}")


def test_in_progress_claim_returns_http_500(monkeypatch):
    from fastapi import FastAPI
    from fastapi.testclient import TestClient

    from billing_kit.api import create_billing_router
    from billing_kit.external.stripe.webhooks import stripe_webhook_service

    monkeypatch.setattr(
        stripe_webhook_service, "process_webhook",
        AsyncMock(return_value=(False, "temporary:in_progress")),
    )

    async def account_id():
        return "account-1"

    app = FastAPI()
    app.include_router(create_billing_router(get_account_id=account_id))
    response = TestClient(app).post("/webhooks/stripe", content=b"{}")
    assert response.status_code == 500


class _Update:
    def __init__(self, data):
        self.data = data
        self.filters = []
        self.payload = None

    def update(self, payload):
        self.payload = payload
        return self

    def select(self, _columns):
        return self

    def eq(self, name, value):
        self.filters.append((name, value))
        return self

    async def execute(self):
        return SimpleNamespace(data=self.data)


class _Db:
    def __init__(self, data, terminal=None):
        self.query = _Update(data)
        self.terminal = _Update(terminal or [])

    def from_(self, table):
        if table == "stripe_subscription_terminals":
            return self.terminal
        return self.query


@pytest.mark.asyncio
async def test_lost_claim_cannot_mark_completed_or_cache_success(monkeypatch):
    db = _Db([])
    cache = AsyncMock()
    monkeypatch.setattr("billing_kit.utils.locks.webhook_lock.get_db", AsyncMock(return_value=db))
    monkeypatch.setattr(WebhookLock, "_cache_completed_in_redis", cache)
    with pytest.raises(RuntimeError, match="claim was lost"):
        await WebhookLock.mark_completed("evt-1", "old-claim")
    assert ("holder_id", "old-claim") in db.query.filters
    cache.assert_not_awaited()


@pytest.mark.asyncio
async def test_failed_event_can_retry_after_previous_attempt_limit():
    db = _Db([{"id": "row-1"}])
    claimed, reason = await _retry_failed(
        db, {"id": "row-1", "status": "failed", "retry_count": 99},
        "evt-1", "new-claim",
    )
    assert claimed is True and reason is None
    assert ("status", "failed") in db.query.filters
    assert db.query.payload["retry_count"] == 100


@pytest.mark.asyncio
async def test_checkout_waits_for_paid_event(monkeypatch):
    granted = []

    async def get_db():
        return object()

    async def validate(self, account_id, client, event_id):
        return None

    async def grant(self, session, account_id, event_id):
        granted.append(event_id)

    monkeypatch.setattr("billing_kit.external.stripe.handlers.checkout.get_db", get_db)
    monkeypatch.setattr(CheckoutHandler, "_validate_account_id", validate)
    monkeypatch.setattr(CheckoutHandler, "_handle_payment_checkout", grant)
    service = StripeWebhookService()
    session = {
        "id": "cs-1", "mode": "payment", "payment_status": "unpaid",
        "metadata": {"account_id": "22222222-2222-2222-2222-222222222222"},
    }
    await service._handlers["checkout.session.completed"]({
        "id": "evt-unpaid", "data": {"object": session},
    })
    session["mode"] = "subscription"
    await service._handlers["checkout.session.completed"]({
        "id": "evt-unpaid-sub", "data": {"object": session},
    })
    assert granted == []
    session["mode"] = "payment"
    session["payment_status"] = "paid"
    await service._handlers["checkout.session.async_payment_succeeded"]({
        "id": "evt-paid", "data": {"object": session},
    })
    assert granted == ["evt-paid"]


@pytest.mark.asyncio
async def test_checkout_grant_uses_session_id_across_event_types(monkeypatch):
    calls = []

    class Manager:
        async def add_credits(self, **kwargs):
            calls.append(kwargs)
            return SimpleNamespace(success=True, duplicate=False, new_balance=500)

    monkeypatch.setattr(
        "billing_kit.external.stripe.handlers.checkout._get_credit_manager",
        lambda: Manager(),
    )
    session = {"id": "cs_paid_1", "amount_total": 500}
    await CheckoutHandler()._handle_payment_checkout(session, "account-1", "evt-completed")
    await CheckoutHandler()._handle_payment_checkout(session, "account-1", "evt-async")
    assert [call["stripe_event_id"] for call in calls] == ["cs_paid_1", "cs_paid_1"]


@pytest.mark.asyncio
async def test_subscription_checkout_only_binds_account(monkeypatch):
    class Db:
        payload = None

        def rpc(self, name, payload):
            assert name == "atomic_bind_stripe_subscription"
            self.payload = payload
            return self

        async def execute(self):
            return SimpleNamespace(data={"success": True, "status": "bound"})

    async def get_db():
        return db

    db = Db()
    module = "billing_kit.external.stripe.handlers.checkout"
    monkeypatch.setattr(f"{module}.get_db", get_db)
    monkeypatch.setattr(f"{module}.get_tier_by_name", lambda _name: SimpleNamespace(
        name="plus", display_name="Plus", monthly_credits=100,
    ))
    monkeypatch.setattr(f"{module}._get_credit_manager", lambda: pytest.fail("checkout granted credits"))
    session = {"id": "cs_sub_1", "created": 1, "metadata": {"tier": "plus"}}
    await CheckoutHandler()._handle_subscription_checkout(
        session, "account-1", "sub-1", "evt-completed",
    )
    assert db.payload["p_subscription_id"] == "sub-1"
    assert db.payload["p_tier"] == "plus"


@pytest.mark.asyncio
async def test_invoice_paid_grants_once_per_invoice_id(monkeypatch):
    calls = []
    db = _Db([])

    class Manager:
        async def apply_subscription_renewal(self, **kwargs):
            calls.append(kwargs)
            return SimpleNamespace(success=True, duplicate=False)

    async def account_id(self, subscription_id, customer_id):
        return "22222222-2222-2222-2222-222222222222"

    async def tier(self, invoice):
        return SimpleNamespace(name="plus", display_name="Plus", monthly_credits=100)

    monkeypatch.setattr(InvoiceHandler, "_get_account_id", account_id)
    monkeypatch.setattr(InvoiceHandler, "_get_tier_from_invoice", tier)
    monkeypatch.setattr(
        "billing_kit.external.stripe.handlers.invoice.get_db",
        AsyncMock(return_value=db),
    )
    monkeypatch.setattr(
        "billing_kit.external.stripe.handlers.invoice._get_credit_manager",
        lambda: Manager(),
    )
    invoice = {
        "id": "in_1", "subscription": "sub_1", "customer": "cus_1",
        "period_start": 1, "period_end": 2592001,
        "lines": {"data": [{"price": {"id": "price_1"}}]},
    }
    await InvoiceHandler().handle_invoice_paid({"id": "evt_1", "data": {"object": invoice}})
    assert calls[0]["transaction_id"] == "in_1"
    assert calls[0]["original_transaction_id"] == "sub_1"
    assert calls[0]["product_id"] == "price_1"
    assert calls[0]["idempotency_key"] == "stripe_subscription:sub_1:in_1"
    assert db.query.payload is None
    assert ("subscription_id", "sub_1") in db.terminal.filters


@pytest.mark.asyncio
async def test_invoice_replay_does_not_restore_later_unpaid_status(monkeypatch):
    class Manager:
        async def apply_subscription_renewal(self, **_kwargs):
            return SimpleNamespace(success=True, duplicate=True)

    async def account_id(self, _subscription_id, _customer_id):
        return "22222222-2222-2222-2222-222222222222"

    async def tier(self, _invoice):
        return SimpleNamespace(name="plus", monthly_credits=100)

    db = _Db([])
    monkeypatch.setattr(InvoiceHandler, "_get_account_id", account_id)
    monkeypatch.setattr(InvoiceHandler, "_get_tier_from_invoice", tier)
    monkeypatch.setattr("billing_kit.external.stripe.handlers.invoice.get_db",
                        AsyncMock(return_value=db))
    monkeypatch.setattr("billing_kit.external.stripe.handlers.invoice._get_credit_manager",
                        lambda: Manager())
    invoice = {
        "id": "in_1", "subscription": "sub_1", "customer": "cus_1",
        "period_start": 1, "period_end": 2592001,
        "lines": {"data": [{"price": {"id": "price_1"}}]},
    }
    await InvoiceHandler().handle_invoice_paid({"id": "evt_1", "data": {"object": invoice}})
    assert db.query.payload is None


@pytest.mark.asyncio
async def test_terminated_subscription_invoice_is_ignored(monkeypatch):
    db = _Db([], terminal=[{"subscription_id": "sub_1"}])
    monkeypatch.setattr("billing_kit.external.stripe.handlers.invoice.get_db",
                        AsyncMock(return_value=db))
    monkeypatch.setattr(InvoiceHandler, "_get_account_id",
                        lambda *_: pytest.fail("terminated invoice resolved an account"))
    await InvoiceHandler().handle_invoice_paid({"id": "evt_1", "data": {"object": {
        "id": "in_1", "subscription": "sub_1", "customer": "cus_1",
    }}})


@pytest.mark.asyncio
async def test_current_stripe_invoice_shape_grants_once(monkeypatch):
    calls = []

    class Manager:
        async def apply_subscription_renewal(self, **kwargs):
            calls.append(kwargs)
            return SimpleNamespace(success=True, duplicate=False)

    async def account_id(self, subscription_id, _customer_id):
        assert subscription_id == "sub_current"
        return "22222222-2222-2222-2222-222222222222"

    module = "billing_kit.external.stripe.handlers.invoice"
    monkeypatch.setattr(InvoiceHandler, "_get_account_id", account_id)
    monkeypatch.setattr(f"{module}.get_db", AsyncMock(return_value=_Db([])))
    monkeypatch.setattr(f"{module}.get_tier_by_price_id", lambda price: (
        SimpleNamespace(name="plus", monthly_credits=100) if price == "price_current" else None))
    monkeypatch.setattr(f"{module}._get_credit_manager", lambda: Manager())
    invoice = {
        "id": "in_current", "customer": "cus_current",
        "parent": {"subscription_details": {"subscription": "sub_current"}},
        "lines": {"data": [{"period": {"start": 1, "end": 2592001},
                            "pricing": {"price_details": {"price": "price_current"}}}]},
    }
    await InvoiceHandler().handle_invoice_paid({"id": "evt_current", "data": {"object": invoice}})
    assert calls[0]["original_transaction_id"] == "sub_current"
    assert calls[0]["product_id"] == "price_current"
    assert calls[0]["expires_at"] == "1970-01-31T00:00:01+00:00"


@pytest.mark.asyncio
async def test_legacy_invoice_grant_is_not_reapplied(monkeypatch):
    async def account_id(self, subscription_id, customer_id):
        return "22222222-2222-2222-2222-222222222222"

    monkeypatch.setattr(InvoiceHandler, "_get_account_id", account_id)
    monkeypatch.setattr(
        "billing_kit.external.stripe.handlers.invoice.get_db",
        AsyncMock(return_value=_Db([{"id": "legacy-ledger"}])),
    )
    monkeypatch.setattr(
        InvoiceHandler, "_get_tier_from_invoice",
        lambda *_: pytest.fail("legacy invoice was granted again"),
    )
    invoice = {
        "id": "in_legacy", "subscription": "sub_legacy", "customer": "cus_legacy",
        "period_start": 1, "period_end": 2592001,
    }
    await InvoiceHandler().handle_invoice_paid({"id": "evt_legacy", "data": {"object": invoice}})
