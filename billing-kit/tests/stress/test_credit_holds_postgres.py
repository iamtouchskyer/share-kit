"""Real Postgres checks for hold / capture / release.

Skipped unless BILLING_TEST_POSTGRES_DSN points at a disposable database with
0001..0006 applied. These exercise the SQL, not a fake client: the Python-level
tests cannot prove FOR UPDATE, the available-balance math, or the ledger rows.
"""

import os
import uuid

import pytest

psycopg = pytest.importorskip("psycopg")


@pytest.fixture()
def conn():
    dsn = os.getenv("BILLING_TEST_POSTGRES_DSN")
    if not dsn:
        pytest.skip("BILLING_TEST_POSTGRES_DSN is not set")
    with psycopg.connect(dsn, autocommit=True) as connection:
        yield connection


def _account(conn, *, daily=100, purchased=0):
    account_id = str(uuid.uuid4())
    conn.execute(
        """
        INSERT INTO credit_accounts
            (account_id, tier, credits_daily, credits_purchased, balance, last_daily_refresh)
        VALUES (%s, 'free', %s, %s, %s, now())
        """,
        (account_id, daily, purchased, daily + purchased),
    )
    return account_id


def _hold(conn, account_id, amount, key=None, ttl=1800):
    return conn.execute(
        "SELECT atomic_hold_credits(%s::uuid, %s, %s, %s, %s)",
        (account_id, amount, "test hold", key or f"hold:{uuid.uuid4()}", ttl),
    ).fetchone()[0]


def _use(conn, account_id, amount, key=None):
    return conn.execute(
        "SELECT atomic_use_credits(%s::uuid, %s, %s, NULL, NULL, %s)",
        (account_id, amount, "test use", key or f"use:{uuid.uuid4()}"),
    ).fetchone()[0]


def _capture(conn, hold_id):
    return conn.execute(
        "SELECT atomic_capture_hold(%s::uuid, %s)", (hold_id, "test capture")
    ).fetchone()[0]


def _capture_amount(conn, hold_id, amount):
    return conn.execute(
        "SELECT atomic_capture_hold_amount(%s::uuid, %s, %s)",
        (hold_id, amount, "test capture"),
    ).fetchone()[0]


def _release(conn, hold_id):
    return conn.execute("SELECT atomic_release_hold(%s::uuid)", (hold_id,)).fetchone()[0]


def _balance(conn, account_id):
    return conn.execute(
        "SELECT balance, credits_daily FROM credit_accounts WHERE account_id = %s",
        (account_id,),
    ).fetchone()


def test_hold_does_not_move_balance(conn):
    account = _account(conn, daily=100)
    result = _hold(conn, account, 15)
    assert result["success"] is True
    assert result["from_daily"] == 15
    balance, daily = _balance(conn, account)
    assert balance == 100, "a hold must not deduct"
    assert daily == 100


def test_capture_deducts_the_reserved_bucket(conn):
    account = _account(conn, daily=100)
    hold = _hold(conn, account, 15)
    captured = _capture(conn, hold["hold_id"])
    assert captured["success"] is True
    balance, daily = _balance(conn, account)
    assert balance == 85
    assert daily == 85


def test_release_restores_availability_without_touching_balance(conn):
    account = _account(conn, daily=100)
    hold = _hold(conn, account, 15)
    assert _release(conn, hold["hold_id"])["success"] is True
    balance, daily = _balance(conn, account)
    assert (balance, daily) == (100, 100)
    # After release the money is spendable again.
    assert _use(conn, account, 15)["success"] is True
    assert _balance(conn, account)[0] == 85


def test_direct_spend_cannot_consume_held_credit(conn):
    """The property a host-local reservation could not provide."""
    account = _account(conn, daily=100)
    _hold(conn, account, 90)
    spend = _use(conn, account, 50)
    assert spend["success"] is False, "held credit must be invisible to spenders"
    assert spend.get("held") == 90


def test_available_is_balance_minus_all_active_holds(conn):
    account = _account(conn, daily=100)
    _hold(conn, account, 40)
    _hold(conn, account, 50)
    # 100 - 90 leaves 10; a 15 spend must fail.
    assert _use(conn, account, 15)["success"] is False
    assert _use(conn, account, 10)["success"] is True


def test_hold_replay_is_idempotent(conn):
    account = _account(conn, daily=100)
    first = _hold(conn, account, 15, key="hold:same")
    second = _hold(conn, account, 15, key="hold:same")
    assert first["hold_id"] == second["hold_id"]
    assert second["duplicate"] is True
    assert _balance(conn, account)[0] == 100


def test_capture_replay_does_not_double_charge(conn):
    account = _account(conn, daily=100)
    hold = _hold(conn, account, 15)
    _capture(conn, hold["hold_id"])
    again = _capture(conn, hold["hold_id"])
    assert again["duplicate"] is True
    assert _balance(conn, account)[0] == 85


def test_release_after_capture_is_refused(conn):
    account = _account(conn, daily=100)
    hold = _hold(conn, account, 15)
    _capture(conn, hold["hold_id"])
    assert _release(conn, hold["hold_id"])["success"] is False
    assert _balance(conn, account)[0] == 85


def test_expired_hold_stops_blocking(conn):
    account = _account(conn, daily=100)
    hold = _hold(conn, account, 90, ttl=60)
    conn.execute(
        "UPDATE credit_holds SET expires_at = now() - interval '1 minute' WHERE id = %s",
        (hold["hold_id"],),
    )
    spend = _use(conn, account, 90)
    assert spend["success"] is True, "an expired hold must not block spending"
    assert _balance(conn, account)[0] == 10


def test_hold_idempotency_is_scoped_per_account(conn):
    account_a = _account(conn, daily=100)
    account_b = _account(conn, daily=100)
    first = _hold(conn, account_a, 15, key="hold:shared-request")
    second = _hold(conn, account_b, 15, key="hold:shared-request")
    assert first["hold_id"] != second["hold_id"]
    assert second["duplicate"] is False
    assert _balance(conn, account_a)[0] == 100
    assert _balance(conn, account_b)[0] == 100


def test_expired_hold_cannot_be_captured_after_credit_is_reused(conn):
    account = _account(conn, daily=100)
    hold = _hold(conn, account, 90, ttl=60)
    conn.execute(
        "UPDATE credit_holds SET expires_at = now() - interval '1 minute' WHERE id = %s",
        (hold["hold_id"],),
    )
    assert _use(conn, account, 90)["success"] is True
    captured = _capture(conn, hold["hold_id"])
    assert captured["success"] is False
    assert captured["error"] == "hold_expired"
    assert _balance(conn, account)[0] == 10


def test_capture_returns_the_deducted_amount(conn):
    account = _account(conn, daily=100)
    hold = _hold(conn, account, 15)
    captured = _capture(conn, hold["hold_id"])
    assert captured["success"] is True
    assert captured["amount"] == 15


def test_two_holds_capture_from_current_buckets(conn):
    account = _account(conn, daily=100, purchased=100)
    first = _hold(conn, account, 100)
    second = _hold(conn, account, 100)
    assert first["from_daily"] == second["from_daily"] == 100
    assert _capture(conn, first["hold_id"])["from_daily"] == 100
    captured = _capture(conn, second["hold_id"])
    assert captured["success"] is True
    assert captured["from_purchased"] == 100
    assert conn.execute(
        "SELECT balance, credits_daily, credits_purchased FROM credit_accounts WHERE account_id=%s",
        (account,),
    ).fetchone() == (0, 0, 0)


def test_direct_spend_can_change_a_holds_capture_bucket(conn):
    account = _account(conn, daily=100, purchased=100)
    held = _hold(conn, account, 100)
    assert _use(conn, account, 100)["success"] is True
    captured = _capture(conn, held["hold_id"])
    assert captured["success"] is True
    assert captured["from_purchased"] == 100
    assert _balance(conn, account)[0] == 0


def test_partial_capture_releases_remainder_and_replays_exact_amount(conn):
    account = _account(conn, daily=100, purchased=100)
    held = _hold(conn, account, 150)
    first = _capture_amount(conn, held["hold_id"], 60)
    replay = _capture_amount(conn, held["hold_id"], 60)
    mismatch = _capture_amount(conn, held["hold_id"], 70)
    assert first["success"] is True and first["amount"] == 60
    assert replay["duplicate"] is True and replay["ledger_id"] == first["ledger_id"]
    assert mismatch == {"success": False, "error": "capture_amount_mismatch"}
    assert conn.execute("SELECT held_credits(%s)", (account,)).fetchone()[0] == 0
    assert _use(conn, account, 140)["success"] is True
    assert _balance(conn, account)[0] == 0
