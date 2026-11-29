"""Real PostgreSQL concurrency and replay checks for subscription Checkout."""

import os
import uuid
from concurrent.futures import ThreadPoolExecutor

import pytest

psycopg = pytest.importorskip("psycopg")


@pytest.fixture()
def account():
    dsn = os.getenv("BILLING_TEST_POSTGRES_DSN")
    if not dsn:
        pytest.skip("BILLING_TEST_POSTGRES_DSN is not set")
    account_id = str(uuid.uuid4())
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("INSERT INTO credit_accounts (account_id, tier) VALUES (%s, 'free')",
                     (account_id,))
    try:
        yield dsn, account_id
    finally:
        with psycopg.connect(dsn, autocommit=True) as conn:
            conn.execute("DELETE FROM stripe_subscription_checkouts WHERE account_id=%s",
                         (account_id,))
            conn.execute("DELETE FROM credit_accounts WHERE account_id=%s", (account_id,))


def _claim(dsn, account_id, plan="plus", price="price_plus"):
    with psycopg.connect(dsn, autocommit=True) as conn:
        return conn.execute(
            "SELECT claim_stripe_subscription_checkout(%s::uuid,%s,%s)",
            (account_id, plan, price),
        ).fetchone()[0]


def _record(dsn, account_id, attempt_id, session_id="cs_one"):
    with psycopg.connect(dsn, autocommit=True) as conn:
        return conn.execute(
            "SELECT record_stripe_subscription_checkout(%s::uuid,%s::uuid,%s,%s,%s)",
            (account_id, attempt_id, session_id,
             "https://checkout.stripe.test/one", 4102444800),
        ).fetchone()[0]


def _finish(dsn, account_id, attempt_id, session_id, status, subscription_id=None):
    with psycopg.connect(dsn, autocommit=True) as conn:
        return conn.execute(
            "SELECT finish_stripe_subscription_checkout(%s::uuid,%s::uuid,%s,%s,%s)",
            (account_id, attempt_id, session_id, status, subscription_id),
        ).fetchone()[0]


def test_concurrent_claims_create_one_attempt(account):
    dsn, account_id = account
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda _: _claim(dsn, account_id), range(2)))
    assert sorted(result["status"] for result in results) == ["create", "in_progress"]
    with psycopg.connect(dsn) as conn:
        rows = conn.execute(
            "SELECT attempt_id FROM stripe_subscription_checkouts WHERE account_id=%s",
            (account_id,),
        ).fetchall()
    assert len(rows) == 1
    assert str(rows[0][0]) == next(r["attempt_id"] for r in results if r["status"] == "create")


def test_ready_replay_and_stripe_verified_expiry(account):
    dsn, account_id = account
    first = _claim(dsn, account_id)
    attempt = first["attempt_id"]
    assert _record(dsn, account_id, attempt)["success"] is True
    assert _record(dsn, account_id, attempt)["duplicate"] is True
    assert _claim(dsn, account_id)["status"] == "ready"
    assert _claim(dsn, account_id, plan="pro")["status"] == "in_progress"
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE stripe_subscription_checkouts SET stripe_expires_at=NOW()-INTERVAL '1 second' WHERE account_id=%s",
                     (account_id,))
    assert _claim(dsn, account_id)["status"] == "needs_check"
    assert _finish(dsn, account_id, attempt, "cs_one", "expired")["success"] is True
    assert _claim(dsn, account_id)["attempt_id"] != attempt


def test_paid_subscription_blocks_and_canceled_one_can_restart(account):
    dsn, account_id = account
    first = _claim(dsn, account_id)
    assert _record(dsn, account_id, first["attempt_id"])["success"] is True
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE credit_accounts SET stripe_subscription_status='canceled' WHERE account_id=%s",
                     (account_id,))
    assert _finish(dsn, account_id, first["attempt_id"], "cs_one", "completed", "sub_one")["success"]
    assert _claim(dsn, account_id)["status"] == "completed"
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute(
            "UPDATE credit_accounts SET stripe_subscription_id='sub_one', stripe_subscription_status='active' WHERE account_id=%s",
            (account_id,),
        )
    assert _claim(dsn, account_id)["status"] == "subscription_exists"
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE credit_accounts SET stripe_subscription_status='canceled' WHERE account_id=%s",
                     (account_id,))
    assert _claim(dsn, account_id)["status"] == "completed"
    with psycopg.connect(dsn, autocommit=True) as conn:
        closed = conn.execute(
            "SELECT close_stripe_subscription(%s::uuid,%s)",
            (account_id, "sub_one"),
        ).fetchone()[0]
    assert closed == {"success": True, "status": "canceled"}
    assert _claim(dsn, account_id)["status"] == "create"


def test_apple_subscription_blocks_checkout_and_survives_stale_stripe_delete(account):
    dsn, account_id = account
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute(
            """UPDATE credit_accounts SET tier='plus', subscription_provider='appstore',
               subscription_expires_at=NOW()+INTERVAL '1 day',
               stripe_subscription_id='sub_old', stripe_subscription_status='active'
               WHERE account_id=%s""",
            (account_id,),
        )
    assert _claim(dsn, account_id)["status"] == "subscription_exists"
    with psycopg.connect(dsn, autocommit=True) as conn:
        assert conn.execute("SELECT close_stripe_subscription(%s::uuid,%s)",
                            (account_id, "sub_wrong")).fetchone()[0]["status"] == "stale"
        assert conn.execute("SELECT close_stripe_subscription(%s::uuid,%s)",
                            (account_id, "sub_old")).fetchone()[0]["status"] == "canceled"
        tier, provider = conn.execute(
            "SELECT tier,subscription_provider FROM credit_accounts WHERE account_id=%s",
            (account_id,),
        ).fetchone()
    assert (tier, provider) == ("plus", "appstore")
    assert _claim(dsn, account_id)["status"] == "subscription_exists"


def test_apple_subscription_cannot_be_overwritten_by_paid_stripe_checkout(account):
    dsn, account_id = account
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("""UPDATE credit_accounts SET tier='plus',
            subscription_provider='appstore', subscription_expires_at=NOW()+INTERVAL '1 day'
            WHERE account_id=%s""", (account_id,))
        result = conn.execute("""SELECT atomic_bind_stripe_subscription(
            %s::uuid,'sub_late','active','monthly',NULL,'plus'
        )""", (account_id,)).fetchone()[0]
        row = conn.execute("SELECT subscription_provider FROM credit_accounts WHERE account_id=%s",
                           (account_id,)).fetchone()[0]
    assert result == {"success": False, "error": "provider_conflict"}
    assert row == "appstore"


def test_unverified_expired_apple_subscription_blocks_checkout(account):
    dsn, account_id = account
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("""UPDATE credit_accounts SET tier='plus',
            subscription_provider='appstore', subscription_expires_at=NOW()-INTERVAL '1 day'
            WHERE account_id=%s""", (account_id,))
    assert _claim(dsn, account_id)["status"] == "subscription_exists"
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE credit_accounts SET subscription_provider=NULL WHERE account_id=%s",
                     (account_id,))
    assert _claim(dsn, account_id)["status"] == "create"


def test_expired_incomplete_subscription_can_start_new_checkout(account):
    dsn, account_id = account
    first = _claim(dsn, account_id)
    assert _record(dsn, account_id, first["attempt_id"])["success"] is True
    assert _finish(dsn, account_id, first["attempt_id"], "cs_one", "failed")["success"]
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute(
            """UPDATE credit_accounts SET stripe_subscription_id='sub_incomplete',
               stripe_subscription_status='incomplete_expired' WHERE account_id=%s""",
            (account_id,),
        )
    assert _claim(dsn, account_id)["status"] == "create"


def test_crash_replay_uses_same_attempt_until_idempotency_window(account):
    dsn, account_id = account
    first = _claim(dsn, account_id)
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE stripe_subscription_checkouts SET claim_until=NOW()-INTERVAL '1 second' WHERE account_id=%s",
                     (account_id,))
    replay = _claim(dsn, account_id)
    assert replay == {"status": "create", "attempt_id": first["attempt_id"], "duplicate": True}
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE stripe_subscription_checkouts SET created_at=NOW()-INTERVAL '24 hours' WHERE account_id=%s",
                     (account_id,))
    assert _claim(dsn, account_id)["status"] == "manual_review"
