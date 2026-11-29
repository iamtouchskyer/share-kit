"""Subscription expiry and renewal must settle against current account state."""

import os
import uuid
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta

import pytest

psycopg = pytest.importorskip("psycopg")


@pytest.fixture()
def account():
    dsn = os.getenv("BILLING_TEST_POSTGRES_DSN")
    if not dsn:
        pytest.skip("BILLING_TEST_POSTGRES_DSN is not set")
    account_id = str(uuid.uuid4())
    original = f"original-{uuid.uuid4()}"
    past = datetime.now(UTC) - timedelta(days=1)
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("""INSERT INTO credit_accounts (
            account_id, tier, provider, subscription_provider,
            subscription_original_transaction_id, subscription_expires_at,
            credits_monthly_total, credits_monthly_used, credits_daily,
            credits_purchased, balance
        ) VALUES (%s, 'plus', 'appstore', 'appstore', %s, %s, 150, 40, 5, 10, 125)""",
                     (account_id, original, past))
    yield dsn, account_id, original, past


def _expire(dsn, account_id, original, observed, provider="appstore"):
    with psycopg.connect(dsn, autocommit=True) as conn:
        return conn.execute(
            "SELECT atomic_expire_subscription(%s::uuid,%s,%s,%s)",
            (account_id, provider, original, observed),
        ).fetchone()[0]


def _revoke(dsn, account_id, original, observed):
    with psycopg.connect(dsn, autocommit=True) as conn:
        return conn.execute(
            "SELECT atomic_revoke_subscription(%s::uuid,%s,%s,%s)",
            (account_id, "appstore", original, observed),
        ).fetchone()[0]


def test_expiry_removes_only_unspent_monthly_credits_and_replays(account):
    dsn, account_id, original, past = account
    result = _expire(dsn, account_id, original, past)
    assert result == {"success": True, "status": "expired", "new_balance": 15, "expired": 110}
    assert _expire(dsn, account_id, original, past)["status"] == "already_inactive"
    with psycopg.connect(dsn, autocommit=True) as conn:
        row = conn.execute("""SELECT tier, subscription_provider, credits_monthly_total,
            credits_monthly_used, credits_daily, credits_purchased, balance
            FROM credit_accounts WHERE account_id=%s""", (account_id,)).fetchone()
        ledger = conn.execute("""SELECT amount, from_monthly FROM credit_ledger
            WHERE account_id=%s AND type='expiry'""", (account_id,)).fetchall()
    assert row == ("free", None, 0, 0, 5, 10, 15)
    assert ledger == [(-110, 110)]


def test_newer_period_and_other_provider_are_stale(account):
    dsn, account_id, original, past = account
    future = datetime.now(UTC) + timedelta(days=30)
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE credit_accounts SET subscription_expires_at=%s WHERE account_id=%s",
                     (future, account_id))
    assert _expire(dsn, account_id, original, past)["status"] == "stale"
    assert _expire(dsn, account_id, original, future, provider="stripe")["status"] == "stale"
    assert _expire(dsn, account_id, original, past, provider=None)["error"] == "invalid_request"
    with psycopg.connect(dsn, autocommit=True) as conn:
        assert conn.execute("SELECT tier FROM credit_accounts WHERE account_id=%s",
                            (account_id,)).fetchone()[0] == "plus"


def test_verified_revocation_ends_future_period_once(account):
    dsn, account_id, original, past = account
    future = datetime.now(UTC) + timedelta(days=30)
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE credit_accounts SET subscription_expires_at=%s WHERE account_id=%s",
                     (future, account_id))
    assert _revoke(dsn, account_id, original, past)["status"] == "stale"
    result = _revoke(dsn, account_id, original, future)
    assert result == {"success": True, "status": "revoked", "new_balance": 15, "expired": 110}
    assert _revoke(dsn, account_id, original, future)["status"] == "already_inactive"
    with psycopg.connect(dsn, autocommit=True) as conn:
        tier = conn.execute("SELECT tier FROM credit_accounts WHERE account_id=%s",
                            (account_id,)).fetchone()[0]
        rows = conn.execute("SELECT amount FROM credit_ledger WHERE account_id=%s AND type='expiry'",
                            (account_id,)).fetchall()
    assert tier == "free"
    assert rows == [(-110,)]


def test_expired_daily_grant_waits_for_verified_grace(account):
    dsn, account_id, original, past = account
    grace_end = datetime.now(UTC) + timedelta(days=1)
    with psycopg.connect(dsn, autocommit=True) as conn:
        blocked = conn.execute("SELECT atomic_refresh_daily_credits(%s::uuid, 3)",
                               (account_id,)).fetchone()[0]
        grace = conn.execute("SELECT atomic_record_subscription_grace(%s::uuid,%s,%s,%s)",
                             (account_id, "appstore", original, grace_end)).fetchone()[0]
        granted = conn.execute("SELECT atomic_refresh_daily_credits(%s::uuid, 3)",
                               (account_id,)).fetchone()[0]
    assert blocked["blocked"] == "subscription_expired"
    assert grace["status"] == "grace"
    assert granted["success"] is True and granted["duplicate"] is False
    assert _expire(dsn, account_id, original, past)["status"] == "stale"
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE credit_accounts SET subscription_grace_until=NOW()-INTERVAL '1 second' WHERE account_id=%s",
                     (account_id,))
    assert _expire(dsn, account_id, original, past)["status"] == "expired"


def test_missing_paid_expiry_cannot_grant_daily_credits(account):
    dsn, account_id, _, _ = account
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE credit_accounts SET subscription_expires_at=NULL WHERE account_id=%s",
                     (account_id,))
        result = conn.execute("SELECT atomic_refresh_daily_credits(%s::uuid, 3)",
                              (account_id,)).fetchone()[0]
    assert result["blocked"] == "subscription_expired"


def test_new_paid_period_clears_old_grace(account):
    dsn, account_id, original, _ = account
    grace_end = datetime.now(UTC) + timedelta(days=10)
    next_period = datetime.now(UTC) + timedelta(days=30)
    with psycopg.connect(dsn, autocommit=True) as conn:
        grace = conn.execute("SELECT atomic_record_subscription_grace(%s::uuid,%s,%s,%s)",
                             (account_id, "appstore", original, grace_end)).fetchone()[0]
        conn.execute("UPDATE credit_accounts SET subscription_expires_at=%s WHERE account_id=%s",
                     (next_period, account_id))
        row = conn.execute("SELECT subscription_grace_until FROM credit_accounts WHERE account_id=%s",
                           (account_id,)).fetchone()
    assert grace["status"] == "grace"
    assert row == (None,)


def test_spend_waits_for_apple_recheck_without_losing_subscription(account):
    dsn, account_id, original, _ = account
    with psycopg.connect(dsn, autocommit=True) as conn:
        used = conn.execute("""SELECT atomic_use_credits(
            %s::uuid, 10, 'test', NULL, NULL, %s
        )""", (account_id, f"usage-{uuid.uuid4()}")).fetchone()[0]
        row = conn.execute("""SELECT tier, subscription_provider,
            subscription_original_transaction_id, credits_monthly_total, credits_monthly_used,
            balance FROM credit_accounts WHERE account_id=%s""", (account_id,)).fetchone()
    assert used == {"success": False, "error": "subscription_recheck_required"}
    assert row == ("plus", "appstore", original, 150, 40, 125)


def test_hold_and_capture_wait_for_apple_recheck(account):
    dsn, account_id, _, past = account
    future = datetime.now(UTC) + timedelta(days=1)
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE credit_accounts SET subscription_expires_at=%s WHERE account_id=%s",
                     (future, account_id))
        hold = conn.execute("SELECT atomic_hold_credits(%s::uuid,100,'test',%s,1800)",
                            (account_id, f"hold-{uuid.uuid4()}")).fetchone()[0]
        conn.execute("UPDATE credit_accounts SET subscription_expires_at=%s WHERE account_id=%s",
                     (past, account_id))
        captured = conn.execute("SELECT atomic_capture_hold_amount(%s::uuid,100,'test')",
                                (hold["hold_id"],)).fetchone()[0]
        row = conn.execute("SELECT tier,credits_monthly_total,balance FROM credit_accounts WHERE account_id=%s",
                           (account_id,)).fetchone()
    assert hold["success"] is True and hold["from_monthly"] > 0
    assert captured["success"] is False
    assert captured["error"] == "subscription_recheck_required"
    assert row == ("plus", 150, 125)


def test_renewal_racing_expiry_keeps_new_paid_period(account):
    dsn, account_id, original, past = account
    future = datetime.now(UTC) + timedelta(days=30)

    def renew():
        with psycopg.connect(dsn, autocommit=True) as conn:
            return conn.execute("""SELECT atomic_apply_subscription_renewal(
                %s::uuid, 'plus', 100, 'stripe', 'price_plus', %s, %s, %s, %s
            )""", (account_id, f"invoice-{uuid.uuid4()}", original, future,
                     f"renewal-{uuid.uuid4()}")).fetchone()[0]

    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("""UPDATE credit_accounts SET provider='stripe',
            subscription_provider='stripe', stripe_subscription_id=%s
            WHERE account_id=%s""", (original, account_id))
    with ThreadPoolExecutor(max_workers=2) as pool:
        renew_future = pool.submit(renew)
        expire_future = pool.submit(_expire, dsn, account_id, original, past, "stripe")
        assert renew_future.result()["success"] is True
        assert expire_future.result()["success"] is True
    with psycopg.connect(dsn, autocommit=True) as conn:
        row = conn.execute("SELECT tier, subscription_expires_at, credits_monthly_total FROM credit_accounts WHERE account_id=%s",
                           (account_id,)).fetchone()
    assert row == ("plus", future, 100)


def test_revoke_before_first_grant_blocks_stale_apple_transaction(account):
    dsn, _, _, _ = account
    account_id = str(uuid.uuid4())
    original = f"original-{uuid.uuid4()}"
    token = str(uuid.uuid4())
    expired_period = datetime.now(UTC) + timedelta(days=5)
    later_period = expired_period + timedelta(days=30)

    def grant(expires_at):
        with psycopg.connect(dsn, autocommit=True) as conn:
            return conn.execute("""SELECT atomic_apply_subscription_renewal(
                %s::uuid,'plus',100,'appstore','monthly',%s,%s,%s,%s,'Sandbox',%s::uuid
            )""", (account_id, f"tx-{uuid.uuid4()}", original, expires_at,
                     f"grant-{uuid.uuid4()}", token)).fetchone()[0]

    assert _revoke(dsn, account_id, original, expired_period)["status"] == "already_inactive"
    assert grant(expired_period) == {"success": True, "duplicate": True, "status": "settled"}
    assert grant(later_period)["success"] is True
    with psycopg.connect(dsn, autocommit=True) as conn:
        row = conn.execute("""SELECT subscription_provider, subscription_expires_at
            FROM credit_accounts WHERE account_id=%s""", (account_id,)).fetchone()
        grants = conn.execute("""SELECT count(*) FROM subscription_grants
            WHERE account_id=%s""", (account_id,)).fetchone()[0]
    assert row == ("appstore", later_period)
    assert grants == 1


def test_apple_grant_waits_for_existing_stripe_subscription_to_close(account):
    dsn, _, _, _ = account
    account_id = str(uuid.uuid4())
    original = f"original-{uuid.uuid4()}"
    future = datetime.now(UTC) + timedelta(days=30)
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("""INSERT INTO credit_accounts (
            account_id, tier, stripe_subscription_id, stripe_subscription_status
        ) VALUES (%s, 'free', 'sub_pending', 'active')""", (account_id,))

        def grant():
            return conn.execute("""SELECT atomic_apply_subscription_renewal(
                %s::uuid,'plus',100,'appstore','monthly',%s,%s,%s,%s,'Sandbox',%s::uuid
            )""", (account_id, f"tx-{uuid.uuid4()}", original, future,
                     f"grant-{uuid.uuid4()}", str(uuid.uuid4()))).fetchone()[0]

        assert grant() == {"success": False, "error": "provider_conflict"}
        assert conn.execute("""SELECT close_stripe_subscription(%s::uuid,'sub_pending')""",
                            (account_id,)).fetchone()[0]["status"] == "canceled"
        assert grant()["success"] is True
