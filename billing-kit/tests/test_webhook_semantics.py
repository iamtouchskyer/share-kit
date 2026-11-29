"""Webhook HTTP semantics tests (OPC OUT-4c/OUT-7/OUT-8 route layer).

Covers the four failure-path contracts of POST /webhooks/stripe:
    - invalid signature  -> 400
    - duplicate event    -> 200, no double credit
    - handler failure    -> 500, event row marked failed
    - cache fallback     -> configure_runtime(cache_client=None) degrades safely

Uses an in-memory fake Postgrest client injected via runtime.configure(); the
fake replicates the atomic_add_credits idempotency contract so "no double
credit" is asserted through the real manager + lock + route stack.

Signed-payload tests require the stripe extra (pytest.importorskip). The
bad-signature test passes with or without stripe: the route returns 400 on
both the "signature invalid" path and the "stripe unavailable" path.
"""

from __future__ import annotations

import hashlib
import hmac
import uuid
from types import SimpleNamespace

import pytest

from billing_kit.runtime import configure, get_cache, reset
from billing_kit.utils.idempotency import make_credit_idempotency_key

try:
    import stripe as _stripe

    STRIPE_AVAILABLE = True
except ImportError:  # pragma: no cover - optional extra
    _stripe = None
    STRIPE_AVAILABLE = False

WEBHOOK_SECRET = "whsec_local_test_secret_000000000000"


# ---------------------------------------------------------------------------
# Fake Postgrest client
# ---------------------------------------------------------------------------
class FakeResult:
    def __init__(self, data):
        self.data = data
        self.error = None


class FakeTable:
    def __init__(self, db, name):
        self._db = db
        self._name = name
        self._filters: list[tuple[str, object]] = []
        self._payload = None
        self._op = "select"

    def select(self, *cols):
        self._op = "select"
        return self

    def insert(self, payload):
        self._op = "insert"
        self._payload = payload
        return self

    def update(self, payload):
        self._op = "update"
        self._payload = payload
        return self

    def upsert(self, payload, on_conflict=None, ignore_duplicates=False):
        self._op = "upsert"
        self._payload = payload
        self._on_conflict = on_conflict
        self._ignore_duplicates = ignore_duplicates
        return self

    def eq(self, col, val):
        self._filters.append((col, val))
        return self

    def _matches(self, row):
        return all(row.get(c) == v for c, v in self._filters)

    async def execute(self):
        rows = self._db.tables.setdefault(self._name, [])
        if self._op == "select":
            return FakeResult([dict(r) for r in rows if self._matches(r)])
        if self._op == "insert":
            if self._name == "webhook_events" and any(
                r.get("event_id") == self._payload.get("event_id") for r in rows
            ):
                raise Exception(
                    "duplicate key value violates unique constraint "
                    '"webhook_events_event_id_key" (23505)'
                )
            if self._name == "credit_ledger" and any(
                r.get("idempotency_key") == self._payload.get("idempotency_key")
                for r in rows
                if self._payload.get("idempotency_key")
            ):
                raise Exception(
                    "duplicate key value violates unique constraint "
                    '"idx_credit_ledger_idempotency" (23505)'
                )
            rows.append(dict(self._payload))
            return FakeResult([dict(self._payload)])
        if self._op == "update":
            updated = []
            for row in rows:
                if self._matches(row):
                    row.update(self._payload)
                    updated.append(dict(row))
            return FakeResult(updated)
        if self._op == "upsert":
            key = self._on_conflict or "id"
            if self._ignore_duplicates and any(
                r.get(key) == self._payload.get(key) for r in rows
            ):
                return FakeResult([])
            rows.append(dict(self._payload))
            return FakeResult([dict(self._payload)])
        raise AssertionError(f"unsupported op {self._op}")


class FakeRpc:
    """Mirrors supabase-py: rpc() is a sync builder; execute() is awaited."""

    def __init__(self, db, name, params):
        self._db = db
        self._name = name
        self._params = params

    async def execute(self):
        if self._name != "atomic_add_credits":
            raise AssertionError(f"unexpected rpc {self._name}")
        params = self._params
        accounts = self._db.tables["credit_accounts"]
        ledger = self._db.tables["credit_ledger"]
        account_id = params["p_account_id"]
        amount = params["p_amount"]
        key = self._db._ledger_key(
            account_id, amount, params.get("p_description", ""), params.get("p_stripe_event_id")
        )
        if params.get("p_idempotency_key") and any(r["idempotency_key"] == key for r in ledger):
            bal = next((a["balance"] for a in accounts if a["account_id"] == account_id), 0)
            return FakeResult({"success": True, "duplicate": True, "new_balance": bal})

        account = next((a for a in accounts if a["account_id"] == account_id), None)
        if account is None:
            account = {
                "account_id": account_id,
                "balance": 0,
                "credits_purchased": 0,
                "credits_event": 0,
                "credits_free": 0,
                "tier": "free",
                "provider": "stripe",
            }
            accounts.append(account)
        account["balance"] += amount
        account["credits_purchased"] += amount
        ledger.append({"idempotency_key": key, "amount": amount, "account_id": account_id})
        return FakeResult(
            {"success": True, "ledger_id": str(uuid.uuid4()), "new_balance": account["balance"]}
        )


class FakeDb:
    """In-memory supabase-style client with atomic_add_credits semantics."""

    def __init__(self):
        self.tables: dict[str, list[dict]] = {"credit_accounts": [], "credit_ledger": []}

    def from_(self, name):
        return FakeTable(self, name)

    def rpc(self, name, params):
        return FakeRpc(self, name, params)

    def _ledger_key(self, account_id, amount, description, sequence):
        return make_credit_idempotency_key(
            account_id, "add_credits", str(amount), description, sequence=sequence
        )


@pytest.fixture(autouse=True)
def _clean_runtime(monkeypatch):
    # Force the mandatory-verification path: default LOCAL mode skips
    # signature checks entirely, which would turn bad-signature tests into 200s.
    monkeypatch.setenv("BILLING_ENV", "dev")
    monkeypatch.delenv("ENVIRONMENT", raising=False)
    reset()
    yield
    reset()


@pytest.fixture
def fake_db():
    return FakeDb()


@pytest.fixture
def client(fake_db):
    configure(db_factory=lambda: fake_db, cache_client=None)
    from fastapi import FastAPI
    from fastapi.testclient import TestClient

    from billing_kit.api import create_billing_router

    async def fake_account_id():
        return str(TEST_ACCOUNT_ID)

    app = FastAPI()
    app.include_router(create_billing_router(get_account_id=fake_account_id))
    return TestClient(app, raise_server_exceptions=False)


TEST_ACCOUNT_ID = "22222222-2222-2222-2222-222222222222"


def _signed_payload(event: dict) -> tuple[bytes, str]:
    import json
    import time

    payload = json.dumps(event).encode()
    t = int(time.time())
    sig = hmac.new(
        WEBHOOK_SECRET.encode(), f"{t}.{payload.decode()}".encode(), hashlib.sha256
    ).hexdigest()
    return payload, f"t={t},v1={sig}"


def _credit_event(event_id: str) -> dict:
    return {
        "id": event_id,
        "type": "payment_intent.succeeded",
        "data": {
            "object": {
                "id": f"pi_{event_id}",
                "amount": 5000,
                "metadata": {
                    "account_id": TEST_ACCOUNT_ID,
                    "purchase_type": "credits",
                    "credit_amount": "100",
                },
            }
        },
    }


@pytest.fixture
def signed_service(monkeypatch):
    if not STRIPE_AVAILABLE:
        pytest.skip("stripe extra required for signed webhook tests")
    from billing_kit.external.stripe.webhooks import stripe_webhook_service

    monkeypatch.setattr(stripe_webhook_service, "_webhook_secret", WEBHOOK_SECRET)
    return stripe_webhook_service


# ---------------------------------------------------------------------------
# a. invalid signature -> 400
# ---------------------------------------------------------------------------
def test_invalid_signature_returns_400(client):
    r = client.post(
        "/webhooks/stripe",
        content=b'{"id": "evt_x"}',
        headers={"Stripe-Signature": "t=1,v1=deadbeef"},
    )
    assert r.status_code == 400
    assert "signature" in r.json()["detail"].lower()


def test_missing_signature_returns_400(client):
    r = client.post("/webhooks/stripe", content=b'{"id": "evt_x"}')
    assert r.status_code == 400


# ---------------------------------------------------------------------------
# b. duplicate event -> 200, no double credit (signed, full stack)
# ---------------------------------------------------------------------------
def test_duplicate_event_returns_200_without_double_credit(client, signed_service):
    payload, sig = _signed_payload(_credit_event("evt_dup_1"))

    r1 = client.post("/webhooks/stripe", content=payload, headers={"Stripe-Signature": sig})
    assert r1.status_code == 200

    ledger_after_first = len(fake_ledger_rows(client))

    r2 = client.post("/webhooks/stripe", content=payload, headers={"Stripe-Signature": sig})
    assert r2.status_code == 200
    assert r2.json() == {"received": True}

    assert len(fake_ledger_rows(client)) == ledger_after_first


def fake_ledger_rows(client):
    db = client.app.state.fake_db if hasattr(client.app.state, "fake_db") else _LAST_DB[0]
    return db.tables["credit_ledger"]


_LAST_DB = []


@pytest.fixture(autouse=True)
def _track_db(fake_db):
    _LAST_DB.clear()
    _LAST_DB.append(fake_db)
    yield


# ---------------------------------------------------------------------------
# c. handler failure -> 500, event marked failed
# ---------------------------------------------------------------------------
def test_handler_failure_returns_500_and_marks_failed(client, signed_service, monkeypatch):
    async def boom(event):
        raise RuntimeError("temporary:db_down")

    monkeypatch.setitem(signed_service._handlers, "payment_intent.succeeded", boom)

    payload, sig = _signed_payload(_credit_event("evt_fail_1"))
    r = client.post("/webhooks/stripe", content=payload, headers={"Stripe-Signature": sig})
    assert r.status_code == 500

    events = _LAST_DB[0].tables.get("webhook_events", [])
    row = next(e for e in events if e["event_id"] == "evt_fail_1")
    assert row["status"] == "failed"
    assert "db_down" in row["error_message"]


def test_permanent_failure_returns_200_to_stop_retries(client, signed_service, monkeypatch):
    async def permanent(event):
        raise RuntimeError("permanent:missing_account_id")

    monkeypatch.setitem(signed_service._handlers, "payment_intent.succeeded", permanent)

    payload, sig = _signed_payload(_credit_event("evt_perm_1"))
    r = client.post("/webhooks/stripe", content=payload, headers={"Stripe-Signature": sig})
    assert r.status_code == 200
    assert r.json() == {"received": True, "permanent": True}


def test_claim_db_error_returns_500(client, signed_service, monkeypatch):
    """A database outage during the idempotency claim must answer 500 (Stripe
    retries), never a 200 ack that silently drops the event."""
    class BrokenDb(FakeDb):
        def from_(self, name):
            if name == "webhook_events":
                raise RuntimeError("connection refused")

            return super().from_(name)

    configure(db_factory=lambda: BrokenDb(), cache_client=None)

    payload, sig = _signed_payload(_credit_event("evt_dbout_1"))
    r = client.post("/webhooks/stripe", content=payload, headers={"Stripe-Signature": sig})
    assert r.status_code == 500


def test_unset_billing_env_verifies_signatures(client, signed_service, monkeypatch):
    """Fail-closed default: with BILLING_ENV/ENV_MODE unset (a misconfigured
    production deployment), signature verification MUST run — an unsigned
    payload is rejected, never treated as a trusted local event."""
    monkeypatch.delenv("BILLING_ENV", raising=False)
    monkeypatch.delenv("ENV_MODE", raising=False)
    monkeypatch.delenv("ENVIRONMENT", raising=False)

    payload, _sig = _signed_payload(_credit_event("evt_unsetenv_1"))
    r = client.post("/webhooks/stripe", content=payload, headers={"Stripe-Signature": "t=1,v1=deadbeef"})
    assert r.status_code == 400

    r = client.post("/webhooks/stripe", content=payload)  # no header at all
    assert r.status_code == 400


def test_ensure_account_is_idempotent_upsert(fake_db):
    """ensure_account must create a missing credit_accounts row exactly once —
    without provisioning, every legacy user reads as a zero balance and the
    gate locks them out."""
    import asyncio

    from billing_kit.credits.manager import credit_manager
    from billing_kit.runtime import configure

    configure(db_factory=lambda: fake_db, cache_client=None)

    async def run():
        await credit_manager.ensure_account("acc-ensure-1")
        await credit_manager.ensure_account("acc-ensure-1")  # second call: no-op

    asyncio.run(run())

    rows = fake_db.tables["credit_accounts"]
    assert len(rows) == 1
    assert rows[0]["account_id"] == "acc-ensure-1"
    assert rows[0]["tier"] == "free"


# ---------------------------------------------------------------------------
# d. cache fallback: cache_client=None degrades safely
# ---------------------------------------------------------------------------
def test_cache_fallback_no_cache_configured():
    import asyncio

    configure(db_factory=None, cache_client=None)
    assert asyncio.run(get_cache()) is None

    from billing_kit.shared.cache_utils import get_cached_balance, set_cached_balance

    assert asyncio.run(get_cached_balance("some-account")) is None
    asyncio.run(set_cached_balance("some-account", {"total": 5}))  # no-op, no raise


def test_unconfigured_runtime_fails_closed():
    import asyncio

    reset()
    from billing_kit.runtime import get_db

    with pytest.raises(RuntimeError, match="not configured"):
        asyncio.run(get_db())
