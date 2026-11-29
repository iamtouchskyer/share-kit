"""Credit manager RPC contracts for refunds and App Store ownership."""

import pytest

from billing_kit.credits.manager import CreditHolds, CreditManager


class _Result:
    def __init__(self, data):
        self.data = data


class _RPC:
    def __init__(self, owner, name, params):
        self.owner = owner
        self.name = name
        self.params = params

    async def execute(self):
        self.owner.calls.append((self.name, self.params))
        return _Result(self.owner.responses[self.name])


class _Client:
    def __init__(self, responses):
        self.responses = responses
        self.calls = []

    def rpc(self, name, params):
        return _RPC(self, name, params)


async def _invalidate(_account_id):
    return None


@pytest.mark.asyncio
async def test_partial_capture_passes_exact_amount_to_rpc():
    client = _Client({
        "atomic_capture_hold_amount": {
            "success": True, "amount": 6, "new_balance": 14,
        }
    })
    result = await CreditHolds().capture("hold-1", amount=6, client=client)
    assert result.success is True and result.amount_deducted == 6
    assert client.calls == [(
        "atomic_capture_hold_amount",
        {"p_hold_id": "hold-1", "p_amount": 6, "p_description": "Credit used"},
    )]


@pytest.mark.asyncio
async def test_refund_rpc_receives_exact_bucket_breakdown(monkeypatch):
    client = _Client({
        "atomic_refund_credits": {
            "success": True,
            "ledger_id": "ledger-refund",
            "new_balance": 20,
            "amount_added": 15,
        }
    })

    async def fake_client():
        return client

    manager = CreditManager()
    monkeypatch.setattr(manager, "_get_client", fake_client)
    monkeypatch.setattr(
        "billing_kit.credits.manager.invalidate_credit_cache", _invalidate
    )

    result = await manager.refund_credits(
        "acct-1",
        from_daily=15,
        description="image refund",
        idempotency_key="refund:job-1",
    )

    assert result.success is True
    assert client.calls == [(
        "atomic_refund_credits",
        {
            "p_account_id": "acct-1",
            "p_from_event": 0,
            "p_from_daily": 15,
            "p_from_monthly": 0,
            "p_from_purchased": 0,
            "p_from_free": 0,
            "p_description": "image refund",
            "p_idempotency_key": "refund:job-1",
        },
    )]


@pytest.mark.asyncio
async def test_appstore_grant_rpc_is_globally_claimed(monkeypatch):
    client = _Client({
        "atomic_grant_appstore_credits": {
            "success": False,
            "error": "transaction_claimed_by_other_account",
        }
    })

    async def fake_client():
        return client

    manager = CreditManager()
    monkeypatch.setattr(manager, "_get_client", fake_client)
    monkeypatch.setattr(
        "billing_kit.credits.manager.invalidate_credit_cache", _invalidate
    )

    result = await manager.grant_appstore_credits(
        "acct-2",
        app_account_token="00000000-0000-0000-0000-000000000002",
        environment="Sandbox",
        credits=500,
        transaction_id="tx-1",
        product_id="product-1",
        description="purchase",
    )

    assert result.success is False
    assert result.error == "transaction_claimed_by_other_account"
    assert client.calls[0][1]["p_transaction_id"] == "tx-1"
    assert client.calls[0][1]["p_account_id"] == "acct-2"


@pytest.mark.asyncio
async def test_appstore_refund_rpc_passes_the_durable_identity(monkeypatch):
    """The refund manager call forwards the notification's identity for the
    durable claim and the original purchase lookup; redelivery replays the
    recorded decision (duplicate=True), never a second application."""
    client = _Client({
        "atomic_refund_appstore_credits": {
            "success": True,
            "duplicate": True,
            "decision": "rolled_back",
            "new_balance": 200,
        }
    })

    async def fake_client():
        return client

    manager = CreditManager()
    monkeypatch.setattr(manager, "_get_client", fake_client)
    monkeypatch.setattr(
        "billing_kit.credits.manager.invalidate_credit_cache", _invalidate
    )

    result = await manager.refund_appstore_credits(
        notification_uuid="00000000-0000-0000-0000-000000000001",
        environment="Sandbox",
        transaction_id="tx-1-refund",
        original_transaction_id="tx-1",
        refund_credits=300,
        kind="REFUND",
        description="App Store REFUND tx-1",
        account_id="acct-1",
    )

    assert result.success is True
    assert result.duplicate is True
    params = client.calls[0][1]
    assert params["p_notification_uuid"] == "00000000-0000-0000-0000-000000000001"
    assert params["p_transaction_id"] == "tx-1-refund"
    assert params["p_original_transaction_id"] == "tx-1"
    assert params["p_refund_credits"] == 300
    assert params["p_kind"] == "REFUND"


@pytest.mark.asyncio
async def test_appstore_refund_rpc_carries_the_durable_decision(monkeypatch):
    """A first-time refund carries the database's decision on the result:
    'rolled_back' with the new balance, or 'debt' with the persisted amount
    — the caller trusts this, never its own process state."""
    client = _Client({
        "atomic_refund_appstore_credits": {
            "success": True,
            "duplicate": False,
            "decision": "debt",
            "debt_amount": 300,
            "new_balance": 100,
        }
    })

    async def fake_client():
        return client

    manager = CreditManager()
    monkeypatch.setattr(manager, "_get_client", fake_client)
    monkeypatch.setattr(
        "billing_kit.credits.manager.invalidate_credit_cache", _invalidate
    )

    result = await manager.refund_appstore_credits(
        notification_uuid="00000000-0000-0000-0000-000000000001",
        environment="Sandbox",
        transaction_id="tx-1-refund",
        original_transaction_id="tx-1",
        refund_credits=300,
        kind="REFUND",
        description="App Store REFUND tx-1",
    )

    assert result.success is True
    assert result.duplicate is False
    assert result.ledger_id == "debt"
    assert result.amount_added == 300
    assert result.new_balance == 100


@pytest.mark.asyncio
async def test_appstore_refund_rpc_rejects_unknown_purchase(monkeypatch):
    """purchase_not_found (no original grant row) is a failed refund, not a
    silent no-op — the claim is rolled back inside the RPC so a retry after
    the grant lands works."""
    client = _Client({
        "atomic_refund_appstore_credits": {
            "success": False,
            "error": "purchase_not_found",
        }
    })

    async def fake_client():
        return client

    manager = CreditManager()
    monkeypatch.setattr(manager, "_get_client", fake_client)

    result = await manager.refund_appstore_credits(
        notification_uuid="00000000-0000-0000-0000-000000000001",
        environment="Sandbox",
        transaction_id="tx-1-refund",
        original_transaction_id="tx-missing",
        refund_credits=300,
        kind="REFUND",
        description="App Store REFUND tx-1",
    )

    assert result.success is False
    assert result.error == "purchase_not_found"


@pytest.mark.asyncio
async def test_subscription_rpc_passes_account_binding(monkeypatch):
    client = _Client({
        "atomic_apply_subscription_renewal": {
            "success": True,
            "ledger_id": "ledger-sub",
            "new_balance": 2000,
        }
    })

    async def fake_client():
        return client

    manager = CreditManager()
    monkeypatch.setattr(manager, "_get_client", fake_client)
    monkeypatch.setattr(
        "billing_kit.credits.manager.invalidate_credit_cache", _invalidate
    )

    result = await manager.apply_subscription_renewal(
        "acct-1",
        tier="plus",
        monthly_total=2000,
        provider="appstore",
        product_id="product.sub",
        transaction_id="tx-sub",
        original_transaction_id="orig-1",
        expires_at="2030-01-01T00:00:00+00:00",
        idempotency_key="appstore_subscription:orig-1:tx-sub",
        environment="Sandbox",
        app_account_token="00000000-0000-0000-0000-000000000001",
    )

    assert result.success is True
    params = client.calls[0][1]
    assert params["p_environment"] == "Sandbox"
    assert params["p_app_account_token"] == "00000000-0000-0000-0000-000000000001"


@pytest.mark.asyncio
async def test_duplicate_deduction_replays_the_original_bucket_split(monkeypatch):
    """A replayed charge must report the buckets that were actually spent."""
    manager = CreditManager()

    class FakeRPC:
        def __init__(self):
            self.data = {
                "success": True,
                "duplicate": True,
                "new_balance": 85,
                "amount_deducted": 15,
                "from_daily": 15,
                "from_event": 0,
                "from_monthly": 0,
                "from_purchased": 0,
                "from_free": 0,
            }

        def execute(self):
            payload = self.data

            async def _done():
                return type("Result", (), {"data": payload})()

            return _done()

    class FakeClient:
        def rpc(self, name, payload):
            return FakeRPC()

    async def fake_get_client():
        return FakeClient()

    async def fake_invalidate(_account):
        return None

    monkeypatch.setattr(manager, "_get_client", fake_get_client, raising=False)
    monkeypatch.setattr(
        "billing_kit.credits.manager.invalidate_credit_cache", fake_invalidate, raising=False
    )

    result = await manager.use_credits("acct", 15, message_id="job-1")
    assert result.success and result.duplicate is True
    assert result.from_daily == 15, "replay must keep the original daily bucket"
    assert result.from_purchased == 0
    assert result.amount_deducted == 15


@pytest.mark.asyncio
async def test_hold_reports_the_reserved_bucket_split(monkeypatch):
    """A hold must return the split that capture will consume."""
    from billing_kit.credits.manager import CreditHolds

    class FakeRPC:
        def execute(self):
            payload = {
                "success": True,
                "hold_id": "h-1",
                "amount": 15,
                "from_daily": 15,
                "from_event": 0,
                "from_monthly": 0,
                "from_purchased": 0,
                "from_free": 0,
            }

            async def _done():
                return type("Result", (), {"data": payload})()

            return _done()

    class FakeClient:
        def rpc(self, name, payload):
            assert name == "atomic_hold_credits"
            assert payload["p_ttl_seconds"] == 1800
            return FakeRPC()

    result = await CreditHolds().hold("acct", 15, client=FakeClient())
    assert result.success and result.hold_id == "h-1"
    assert result.breakdown == {
        "from_event": 0, "from_daily": 15, "from_monthly": 0,
        "from_purchased": 0, "from_free": 0,
    }


@pytest.mark.asyncio
async def test_hold_failure_reports_insufficient(monkeypatch):
    from billing_kit.credits.manager import CreditHolds

    class FakeRPC:
        def execute(self):
            async def _done():
                return type("Result", (), {"data": {"success": False, "error": "insufficient_credits"}})()

            return _done()

    class FakeClient:
        def rpc(self, name, payload):
            return FakeRPC()

    result = await CreditHolds().hold("acct", 15, client=FakeClient())
    assert result.success is False
    assert "insufficient" in (result.error or "")


@pytest.mark.asyncio
async def test_release_is_idempotent(monkeypatch):
    from billing_kit.credits.manager import CreditHolds

    class FakeRPC:
        def execute(self):
            async def _done():
                return type("Result", (), {"data": {"success": True, "duplicate": True}})()

            return _done()

    class FakeClient:
        def rpc(self, name, payload):
            return FakeRPC()

    assert await CreditHolds().release("h-1", client=FakeClient()) is True
