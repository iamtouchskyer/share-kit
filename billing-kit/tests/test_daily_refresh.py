"""Daily-cycle orchestration and migration contracts."""

from datetime import UTC, datetime
from pathlib import Path

import pytest

from billing_kit.credits import daily_refresh
from billing_kit.credits.daily_refresh import daily_cycle_cache_key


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


@pytest.mark.asyncio
async def test_cycle_calls_expire_then_refresh(monkeypatch):
    client = _Client(
        {
            "atomic_expire_daily_credits": {
                "success": True,
                "duplicate": False,
                "expired": 40,
                "cycle_start": "2026-10-26",
            },
            "atomic_refresh_daily_credits": {
                "success": True,
                "duplicate": False,
                "new_balance": 30,
            },
        }
    )
    tier = type(
        "Tier",
        (),
        {"daily_credit_config": {"amount": 20}},
    )()

    async def fake_db():
        return client

    async def fake_invalidate(_account_id):
        return None

    account = type("AccountResult", (), {"data": [{"tier": "free"}]})()
    client.from_ = lambda _table: type(
        "Query",
        (),
        {
            "select": lambda self, _columns: self,
            "eq": lambda self, _column, _value: self,
            "execute": lambda self: _async_value(account),
        },
    )()

    monkeypatch.setattr(daily_refresh, "get_db", fake_db)
    monkeypatch.setattr(daily_refresh, "get_tier_by_name", lambda _name: tier)
    monkeypatch.setattr(daily_refresh, "invalidate_credit_cache", fake_invalidate)

    changed, amount = await daily_refresh.check_and_refresh_daily_credit_cycle("acct")

    assert changed is True
    assert amount == 20
    assert [name for name, _ in client.calls] == [
        "atomic_expire_daily_credits",
        "atomic_refresh_daily_credits",
    ]


async def _async_value(value):
    return value


def test_cycle_cache_key_changes_across_utc_day():
    same_day = datetime(2026, 11, 1, 23, 0, tzinfo=UTC)
    next_day = datetime(2026, 11, 2, 0, 1, tzinfo=UTC)
    first = daily_cycle_cache_key("acct", same_day)
    second = daily_cycle_cache_key("acct", next_day)
    assert "2026-11-01" in first
    assert "2026-11-02" in second
    assert "W" not in first
    assert first != second


def test_migration_0002_is_append_only_and_has_expiry_contract():
    root = Path(__file__).resolve().parents[1]
    original = (root / "migrations/0001_billing_core.sql").read_text()
    migration = (root / "migrations/0002_daily_expiry.sql").read_text()
    assert "atomic_refresh_daily_credits" in original
    assert "credits_daily = p_daily_amount" in original
    assert "atomic_expire_daily_credits" in migration
    assert "daily_credit_anchor" in migration
    assert "daily_credit_expiry_tracking" in migration
    assert "v_today < v_cycle_start + 7" in migration
    assert "credits_daily = COALESCE(credits_daily, 0) + p_daily_amount" in migration
    assert "'expiry'" in migration
    assert "atomic_apply_subscription_renewal" in migration
    assert "appstore_transactions" in migration
    assert "ENABLE ROW LEVEL SECURITY" in migration
    assert "REVOKE ALL ON FUNCTION public.atomic_grant_appstore_credits" in migration
    assert "atomic_refund_credits" in migration
