"""Terminal Stripe events cannot preserve credits or revive old subscriptions."""

import os
import uuid
from datetime import UTC, datetime, timedelta

import pytest

psycopg = pytest.importorskip("psycopg")


@pytest.fixture()
def account():
    dsn = os.getenv("BILLING_TEST_POSTGRES_DSN")
    if not dsn:
        pytest.skip("BILLING_TEST_POSTGRES_DSN is not set")
    account_id = str(uuid.uuid4())
    subscription_id = f"sub_{uuid.uuid4().hex}"
    future = datetime.now(UTC) + timedelta(days=30)
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("""INSERT INTO credit_accounts (
            account_id, tier, provider, subscription_provider,
            subscription_original_transaction_id, subscription_expires_at,
            stripe_subscription_id, stripe_subscription_status,
            credits_monthly_total, credits_monthly_used, credits_purchased, balance
        ) VALUES (%s, 'plus', 'stripe', 'stripe', %s, %s, %s, 'active',
                  150, 40, 10, 120)""",
                     (account_id, subscription_id, future, subscription_id))
    return dsn, account_id, subscription_id, future


def _terminal(dsn, account_id, subscription_id, status):
    with psycopg.connect(dsn, autocommit=True) as conn:
        return conn.execute("SELECT atomic_set_stripe_subscription_terminal(%s::uuid,%s,%s)",
                            (account_id, subscription_id, status)).fetchone()[0]


def _bind(dsn, account_id, subscription_id, status="active", tier=None):
    with psycopg.connect(dsn, autocommit=True) as conn:
        return conn.execute("""SELECT atomic_bind_stripe_subscription(
            %s::uuid,%s,%s,'monthly',NULL,%s
        )""", (account_id, subscription_id, status, tier)).fetchone()[0]


def test_canceled_subscription_clears_monthly_and_cannot_rebind(account):
    dsn, account_id, subscription_id, future = account
    result = _terminal(dsn, account_id, subscription_id, "canceled")
    assert result == {"success": True, "status": "canceled"}
    assert _bind(dsn, account_id, subscription_id) == {"success": True, "status": "stale"}
    with psycopg.connect(dsn, autocommit=True) as conn:
        row = conn.execute("""SELECT tier, subscription_provider,
            stripe_subscription_id, credits_monthly_total, balance
            FROM credit_accounts WHERE account_id=%s""", (account_id,)).fetchone()
        ledger = conn.execute("SELECT amount,from_monthly FROM credit_ledger WHERE account_id=%s AND type='expiry'",
                              (account_id,)).fetchall()
        late = conn.execute("""SELECT atomic_apply_subscription_renewal(
            %s::uuid,'plus',100,'stripe','price_plus',%s,%s,%s,%s
        )""", (account_id, f"in_{uuid.uuid4().hex}", subscription_id,
                 future, f"grant_{uuid.uuid4().hex}")).fetchone()[0]
    assert row == ("free", None, None, 0, 10)
    assert ledger == [(-110, 110)]
    assert late == {"success": True, "duplicate": True, "status": "terminated"}
    assert _bind(dsn, account_id, f"sub_{uuid.uuid4().hex}", tier="plus")["status"] == "bound"


def test_unpaid_suspends_but_new_paid_invoice_can_restore(account):
    dsn, account_id, subscription_id, future = account
    assert _terminal(dsn, account_id, subscription_id, "unpaid")["status"] == "unpaid"
    with psycopg.connect(dsn, autocommit=True) as conn:
        before = conn.execute("SELECT tier,stripe_subscription_id,balance FROM credit_accounts WHERE account_id=%s",
                              (account_id,)).fetchone()
        late = conn.execute("""SELECT atomic_apply_subscription_renewal(
            %s::uuid,'plus',100,'stripe','price_plus',%s,%s,%s,%s
        )""", (account_id, f"in_{uuid.uuid4().hex}", subscription_id,
                 future, f"grant_{uuid.uuid4().hex}")).fetchone()[0]
        renewed = conn.execute("""SELECT atomic_apply_subscription_renewal(
            %s::uuid,'plus',100,'stripe','price_plus',%s,%s,%s,%s
        )""", (account_id, f"in_{uuid.uuid4().hex}", subscription_id,
                 future + timedelta(days=30), f"grant_{uuid.uuid4().hex}")).fetchone()[0]
    assert before == ("free", subscription_id, 10)
    assert late == {"success": True, "duplicate": True, "status": "settled"}
    assert renewed["success"] is True


def test_old_terminal_event_cannot_close_new_subscription(account):
    dsn, account_id, subscription_id, _ = account
    new_id = f"sub_{uuid.uuid4().hex}"
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE credit_accounts SET stripe_subscription_id=%s WHERE account_id=%s",
                     (new_id, account_id))
    assert _terminal(dsn, account_id, subscription_id, "canceled")["status"] == "stale"
    with psycopg.connect(dsn, autocommit=True) as conn:
        row = conn.execute("SELECT tier,stripe_subscription_id FROM credit_accounts WHERE account_id=%s",
                           (account_id,)).fetchone()
    assert row == ("plus", new_id)


def test_old_paid_invoice_cannot_replace_newer_period(account):
    dsn, account_id, subscription_id, future = account
    newer = future + timedelta(days=30)

    def grant(expires_at):
        with psycopg.connect(dsn, autocommit=True) as conn:
            return conn.execute("""SELECT atomic_apply_subscription_renewal(
                %s::uuid,'plus',100,'stripe','price_plus',%s,%s,%s,%s
            )""", (account_id, f"in_{uuid.uuid4().hex}", subscription_id,
                     expires_at, f"grant_{uuid.uuid4().hex}")).fetchone()[0]

    assert grant(newer)["success"] is True
    assert grant(future) == {"success": True, "duplicate": True, "status": "stale"}
    with psycopg.connect(dsn, autocommit=True) as conn:
        row = conn.execute("""SELECT subscription_expires_at, credits_monthly_total
            FROM credit_accounts WHERE account_id=%s""", (account_id,)).fetchone()
    assert row == (newer, 100)


def test_legacy_stripe_subscription_without_expiry_still_closes(account):
    dsn, account_id, subscription_id, _ = account
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("UPDATE credit_accounts SET subscription_expires_at=NULL WHERE account_id=%s",
                     (account_id,))
    assert _terminal(dsn, account_id, subscription_id, "canceled")["status"] == "canceled"
    with psycopg.connect(dsn, autocommit=True) as conn:
        row = conn.execute("""SELECT tier, subscription_provider, balance,
            credits_monthly_total FROM credit_accounts WHERE account_id=%s""",
                           (account_id,)).fetchone()
    assert row == ("free", None, 10, 0)


def test_late_checkout_completion_cannot_leave_terminated_attempt_open(account):
    dsn, account_id, subscription_id, _ = account
    assert _terminal(dsn, account_id, subscription_id, "canceled")["status"] == "canceled"
    with psycopg.connect(dsn, autocommit=True) as conn:
        conn.execute("""INSERT INTO stripe_subscription_checkouts (
            account_id, attempt_id, plan_key, price_id, status,
            session_id, subscription_id, claim_until
        ) VALUES (%s,%s,'plus','price_plus','completed',%s,%s,NOW())""",
                     (account_id, str(uuid.uuid4()), f"cs_{uuid.uuid4().hex}",
                      subscription_id))
    assert _bind(dsn, account_id, subscription_id)["status"] == "stale"
    with psycopg.connect(dsn, autocommit=True) as conn:
        status = conn.execute("""SELECT status FROM stripe_subscription_checkouts
            WHERE account_id=%s""", (account_id,)).fetchone()[0]
    assert status == "canceled"


def test_stripe_subscription_id_belongs_to_one_account(account):
    dsn, _, subscription_id, _ = account
    other_account = str(uuid.uuid4())
    with pytest.raises(psycopg.errors.UniqueViolation):
        _bind(dsn, other_account, subscription_id)
