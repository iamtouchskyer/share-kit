"""Subscription webhooks must not treat unpaid or stale events as entitlement."""

from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from billing_kit.external.stripe.handlers import subscription as module
from billing_kit.external.stripe.provider import StripeProvider


@pytest.mark.asyncio
async def test_created_subscription_only_binds_without_grant(monkeypatch):
    calls = []

    class Db:
        def rpc(self, name, values):
            calls.append((name, values))
            return self

        async def execute(self):
            return SimpleNamespace(data={"success": True, "status": "bound"})

    monkeypatch.setattr(module, "get_db", AsyncMock(return_value=Db()))
    monkeypatch.setattr(module.stripe_provider, "get_subscription", AsyncMock(
        return_value=SimpleNamespace(status=SimpleNamespace(value="incomplete"),
                                     plan_type="monthly", current_period_start=1)))
    monkeypatch.setattr(module, "invalidate_credit_cache", AsyncMock())
    event = {"id": "evt_created", "data": {"object": {
        "id": "sub_pending", "status": "incomplete",
        "metadata": {"account_id": "22222222-2222-2222-2222-222222222222"},
    }}}
    await module.SubscriptionHandler().handle_subscription_created(event)
    assert calls == [("atomic_bind_stripe_subscription", {
        "p_account_id": "22222222-2222-2222-2222-222222222222",
        "p_subscription_id": "sub_pending", "p_status": "incomplete",
        "p_plan_type": "monthly", "p_billing_cycle_anchor": 1,
        "p_tier": None,
    })]


@pytest.mark.asyncio
@pytest.mark.parametrize("live_status,expected_rpc", [
    ("active", "atomic_bind_stripe_subscription"),
    ("unpaid", "atomic_set_stripe_subscription_terminal"),
    ("canceled", "atomic_set_stripe_subscription_terminal"),
])
async def test_updated_subscription_uses_current_stripe_state(
    monkeypatch, live_status, expected_rpc,
):
    calls = []

    class Db:
        def rpc(self, name, values):
            calls.append((name, values))
            return self

        async def execute(self):
            return SimpleNamespace(data={"success": True, "status": live_status})

    monkeypatch.setattr(module, "get_db", AsyncMock(return_value=Db()))
    monkeypatch.setattr(module.stripe_provider, "get_subscription", AsyncMock(
        return_value=SimpleNamespace(status=SimpleNamespace(value=live_status),
                                     plan_type="monthly", current_period_start=1)))
    monkeypatch.setattr(module, "invalidate_credit_cache", AsyncMock())
    event = {"id": "evt_old", "data": {"object": {
        "id": "sub_one", "status": "active",
        "metadata": {"account_id": "22222222-2222-2222-2222-222222222222"},
    }}}
    await module.SubscriptionHandler().handle_subscription_updated(event)
    assert calls[0][0] == expected_rpc
    assert calls[0][1]["p_status"] == live_status
    assert calls[0][1]["p_subscription_id"] == "sub_one"


@pytest.mark.asyncio
async def test_stripe_subscription_reads_item_period_from_current_api(monkeypatch):
    import stripe

    monkeypatch.setenv("STRIPE_SECRET_KEY", "rk_test_local")
    monkeypatch.setattr(stripe.Subscription, "retrieve", lambda _id: stripe.Subscription.construct_from({
        "id": "sub_one", "customer": "cus_one", "status": "active",
        "items": {"data": [{"current_period_start": 1,
                            "current_period_end": 2592001,
                            "price": {"id": "price_one",
                                      "recurring": {"interval": "month"}}}]},
    }, "rk_test_local"))
    current = await StripeProvider().get_subscription("sub_one")
    assert current is not None
    assert current.current_period_end == 2592001
    assert current.plan_type == "monthly"


@pytest.mark.asyncio
async def test_deleted_subscription_uses_guarded_close_rpc(monkeypatch):
    calls = []

    class Query:
        async def execute(self):
            calls.append("executed")
            return SimpleNamespace(data={"success": True, "stale": False})

    class Db:
        def rpc(self, name, values):
            calls.append((name, values))
            return Query()

    async def get_db():
        return Db()

    monkeypatch.setattr(module, "get_db", get_db)
    monkeypatch.setattr(module, "invalidate_credit_cache", AsyncMock())
    event = {"id": "evt_deleted", "data": {"object": {
        "id": "sub_one",
        "metadata": {"account_id": "22222222-2222-2222-2222-222222222222"},
    }}}
    await module.SubscriptionHandler().handle_subscription_deleted(event)
    assert calls[0] == ("close_stripe_subscription", {
        "p_account_id": "22222222-2222-2222-2222-222222222222",
        "p_subscription_id": "sub_one",
    })
