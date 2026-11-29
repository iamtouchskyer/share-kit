"""Real Postgres checks for rolling expiry, App Store claims, and refunds.

Skipped unless BILLING_TEST_POSTGRES_DSN points at a disposable database with
0001 and 0002 applied. CI can provision that database with the two migrations.
"""

import os
import uuid
from datetime import UTC, datetime, timedelta

import pytest

psycopg = pytest.importorskip("psycopg")


@pytest.fixture()
def conn():
    dsn = os.getenv("BILLING_TEST_POSTGRES_DSN")
    if not dsn:
        pytest.skip("BILLING_TEST_POSTGRES_DSN is not set")
    with psycopg.connect(dsn, autocommit=True) as connection:
        yield connection


def _account(conn, *, daily=40, anchor_days_ago=8):
    account_id = str(uuid.uuid4())
    anchor = (datetime.now(UTC) - timedelta(days=anchor_days_ago)).date()
    conn.execute(
        """
        INSERT INTO credit_accounts
            (account_id, tier, credits_daily, balance, last_daily_refresh,
             daily_credit_anchor)
        VALUES (%s, 'free', %s, %s, now() - interval '8 days', %s)
        """,
        (account_id, daily, daily, anchor),
    )
    return account_id


def _row(conn, account_id):
    return conn.execute(
        """
        SELECT credits_daily, credits_event, credits_monthly_used,
               credits_monthly_total, credits_purchased, credits_free, balance
        FROM credit_accounts WHERE account_id=%s
        """,
        (account_id,),
    ).fetchone()


def test_rolling_expiry_retains_day_six_and_clears_day_eight(conn):
    account_id = _account(conn, daily=20, anchor_days_ago=6)
    day_six = conn.execute(
        "SELECT atomic_expire_daily_credits(%s)", (account_id,)
    ).fetchone()[0]
    assert day_six["expired"] == 0
    assert _row(conn, account_id)[0] == 20

    conn.execute(
        "UPDATE credit_accounts SET daily_credit_anchor=%s WHERE account_id=%s",
        ((datetime.now(UTC) - timedelta(days=8)).date(), account_id),
    )
    day_eight = conn.execute(
        "SELECT atomic_expire_daily_credits(%s)", (account_id,)
    ).fetchone()[0]
    assert day_eight["expired"] == 20
    assert _row(conn, account_id)[0] == 0

    ledger = conn.execute(
        """
        SELECT amount, type FROM credit_ledger
        WHERE account_id=%s AND type='expiry'
        """,
        (account_id,),
    ).fetchall()
    assert len(ledger) == 1
    assert int(ledger[0][0]) == -20


def test_daily_refresh_accumulates_once_per_day_and_sets_anchor(conn):
    account_id = str(uuid.uuid4())
    conn.execute(
        """
        INSERT INTO credit_accounts
            (account_id, tier, credits_daily, balance, last_daily_refresh,
             daily_credit_anchor)
        VALUES (%s, 'free', 0, 0, NULL, NULL)
        """,
        (account_id,),
    )
    first = conn.execute(
        "SELECT atomic_refresh_daily_credits(%s, 20)", (account_id,)
    ).fetchone()[0]
    second = conn.execute(
        "SELECT atomic_refresh_daily_credits(%s, 20)", (account_id,)
    ).fetchone()[0]
    row = _row(conn, account_id)
    anchor = conn.execute(
        "SELECT daily_credit_anchor FROM credit_accounts WHERE account_id=%s",
        (account_id,),
    ).fetchone()[0]
    grants = conn.execute(
        "SELECT count(*) FROM credit_ledger WHERE account_id=%s AND type='daily_grant'",
        (account_id,),
    ).fetchone()[0]

    assert first["duplicate"] is False
    assert second["duplicate"] is True
    assert row[0] == 20
    assert row[6] == 20
    assert anchor == datetime.now(UTC).date()
    assert grants == 1


def test_consumable_transaction_is_globally_owned(conn):
    first_account = _account(conn, daily=0, anchor_days_ago=0)
    second_account = _account(conn, daily=0, anchor_days_ago=0)
    transaction_id = f"tx-{uuid.uuid4()}"

    def grant(account_id):
        token = str(uuid.uuid4())
        return conn.execute(
            """SELECT atomic_grant_appstore_credits(
                %s, %s, 'Sandbox', 500, %s, 'product', 'purchase'
            )""",
            (account_id, token, transaction_id),
        ).fetchone()[0]

    first = grant(first_account)
    replay = grant(first_account)
    other = grant(second_account)

    assert first["success"] is True
    assert first["duplicate"] is False
    assert replay["duplicate"] is True
    assert other["success"] is False
    assert other["error"] == "transaction_claimed_by_other_account"
    assert _row(conn, first_account)[4] == 500
    assert _row(conn, second_account)[4] == 0


def test_subscription_original_chain_cannot_move_accounts(conn):
    first_account = _account(conn, daily=0, anchor_days_ago=0)
    second_account = _account(conn, daily=0, anchor_days_ago=0)
    original = f"orig-{uuid.uuid4()}"
    expires = datetime.now(UTC) + timedelta(days=30)

    def apply(account_id, transaction_id):
        return conn.execute(
            """SELECT atomic_apply_subscription_renewal(
                %s, 'plus', 2000, 'appstore', 'prod.sub', %s, %s, %s, %s,
                'Sandbox', %s
            )""",
            (
                account_id,
                transaction_id,
                original,
                expires,
                f"appstore_subscription:{original}:{transaction_id}",
                str(uuid.uuid4()),
            ),
        ).fetchone()[0]

    first = apply(first_account, f"tx-{uuid.uuid4()}")
    replay_other = apply(second_account, f"tx-{uuid.uuid4()}")

    assert first["success"] is True
    assert replay_other["success"] is False
    assert replay_other["error"] == "subscription_claimed_by_other_account"
    assert _row(conn, first_account)[3] == 2000
    assert _row(conn, second_account)[3] == 0


def test_stripe_invoice_replay_does_not_restore_spent_monthly_credits(conn):
    account = _account(conn, daily=0, anchor_days_ago=0)
    invoice_id = f"in-{uuid.uuid4()}"
    subscription_id = f"sub-{uuid.uuid4()}"
    expires = datetime.now(UTC) + timedelta(days=30)
    bound = conn.execute("""SELECT atomic_bind_stripe_subscription(
        %s,%s,'active','monthly',NULL,'plus'
    )""", (account, subscription_id)).fetchone()[0]
    assert bound["success"] is True

    def apply():
        return conn.execute(
            """SELECT atomic_apply_subscription_renewal(
                %s, 'plus', 100, 'stripe', 'price_1', %s, %s, %s, %s
            )""",
            (account, invoice_id, subscription_id, expires,
             f"stripe_subscription:{subscription_id}:{invoice_id}"),
        ).fetchone()[0]

    first = apply()
    spent = conn.execute(
        "SELECT atomic_use_credits(%s, 40, 'test', NULL, NULL, %s)",
        (account, f"usage:{uuid.uuid4()}"),
    ).fetchone()[0]
    replay = apply()
    assert first["success"] is True and first["duplicate"] is False
    assert spent["success"] is True
    assert replay["duplicate"] is True
    assert _row(conn, account)[6] == 60


def test_refund_restores_original_daily_bucket(conn):
    account_id = str(uuid.uuid4())
    usage_key = f"usage:{account_id}"
    refund_key = f"refund:{account_id}"
    conn.execute(
        """
        INSERT INTO credit_accounts
            (account_id, tier, credits_daily, balance,
             credits_monthly_total, credits_monthly_used, credits_purchased)
        VALUES (%s, 'plus', 20, 45, 100, 90, 15)
        """,
        (account_id,),
    )
    used = conn.execute(
        """SELECT atomic_use_credits(
            %s, 15, 'job', NULL, 'job-daily-refund', %s
        )""",
        (account_id, usage_key),
    ).fetchone()[0]
    assert used["from_daily"] == 15

    refunded = conn.execute(
        """SELECT atomic_refund_credits(
            %s, 0, 15, 0, 0, 0, 'refund', %s
        )""",
        (account_id, refund_key),
    ).fetchone()[0]
    row = _row(conn, account_id)

    assert refunded["success"] is True
    assert row[0] == 20
    assert row[4] == 15
    assert row[6] == 45
    ledger = conn.execute(
        """SELECT amount, type, from_daily FROM credit_ledger
        WHERE account_id=%s AND idempotency_key=%s""",
        (account_id, refund_key),
    ).fetchone()
    assert int(ledger[0]) == 15
    assert str(ledger[1]) == "refund"
    assert int(ledger[2]) == 15
