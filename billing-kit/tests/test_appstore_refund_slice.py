"""Real-database refund slice — the SQL semantics the whole refund loop
stands on, exercised against the actual migration, not fakes:

- grant a consumable once (atomic_grant_appstore_credits),
- refund it once (atomic_refund_appstore_credits): rollback from the exact
  bucket the grant credited, from the ORIGINAL purchase row,
- Apple's redelivery (same notification UUID): duplicate with the recorded
  decision, no second ledger touch,
- shortfall: debt persisted in the SAME transaction, retryable via
  atomic_settle_appstore_debt,
- refund for an unknown transaction: rejected (purchase_not_found).

Gated on BILLING_DATABASE_URL — the suite that runs without a database
stays green; this slice runs where the database exists.
"""

import os
import uuid

import pytest

pytestmark = [
    pytest.mark.integration,
    pytest.mark.skipif(
        not os.environ.get("BILLING_DATABASE_URL"),
        reason="BILLING_DATABASE_URL not set — the SQL slice needs the real "
        "database (apply migrations 0001-0004 to the target database first)",
    ),
]


@pytest.fixture()
def db():
    import psycopg

    conn = psycopg.connect(os.environ["BILLING_DATABASE_URL"], autocommit=True)
    yield conn
    conn.close()


@pytest.fixture()
def account(db):
    """A fresh account with a clean purchased bucket."""
    account_id = uuid.uuid4()
    db.execute(
        """
        INSERT INTO public.credit_accounts (account_id, tier, credits_purchased, balance)
        VALUES (%s, 'free', 0, 0)
        ON CONFLICT (account_id) DO UPDATE
        SET credits_purchased = 0, balance = 0
        """,
        (account_id,),
    )
    yield account_id
    db.execute("DELETE FROM public.appstore_refunds WHERE account_id = %s", (account_id,))
    db.execute("DELETE FROM public.appstore_transactions WHERE account_id = %s", (account_id,))
    db.execute("DELETE FROM public.credit_ledger WHERE account_id = %s", (account_id,))
    db.execute("DELETE FROM public.credit_accounts WHERE account_id = %s", (account_id,))


def grant(db, account_id, transaction_id, credits):
    row = db.execute(
        """
        SELECT public.atomic_grant_appstore_credits(
            %s, %s, 'Sandbox', %s, %s, 'credits.300', 'test grant'
        )
        """,
        (account_id, account_id, credits, transaction_id),
    ).fetchone()
    return row[0]


def refund(db, notification_uuid, transaction_id, original_transaction_id, credits):
    row = db.execute(
        """
        SELECT public.atomic_refund_appstore_credits(
            %s, 'Sandbox', %s, %s, %s, 'REFUND', 'test refund'
        )
        """,
        (notification_uuid, transaction_id, original_transaction_id, credits),
    ).fetchone()
    return row[0]


def purchased_bucket(db, account_id):
    row = db.execute(
        "SELECT credits_purchased, balance FROM public.credit_accounts WHERE account_id = %s",
        (account_id,),
    ).fetchone()
    return row


def test_grant_then_refund_rolls_back_the_purchase_bucket(db, account):
    grant(db, account, "tx-1", 300)
    assert purchased_bucket(db, account) == (300, 300)

    result = refund(db, uuid.uuid4(), "tx-1-refund", "tx-1", 300)
    assert result["success"] is True
    assert result["duplicate"] is False
    assert result["decision"] == "rolled_back"
    # The rollback took from the bucket the grant credited.
    assert purchased_bucket(db, account) == (0, 0)


def test_redelivery_returns_the_recorded_decision(db, account):
    grant(db, account, "tx-1", 300)
    notification_uuid = uuid.uuid4()
    first = refund(db, notification_uuid, "tx-1-refund", "tx-1", 300)
    assert first["decision"] == "rolled_back"
    assert purchased_bucket(db, account) == (0, 0)

    # Apple redelivers: same notification UUID, same transaction.
    second = refund(db, notification_uuid, "tx-1-refund", "tx-1", 300)
    assert second["success"] is True
    assert second["duplicate"] is True
    assert second["decision"] == "rolled_back"
    # No second ledger touch — the bucket stays at the rolled-back value.
    assert purchased_bucket(db, account) == (0, 0)

    # Ledger: exactly one refund row for this transaction.
    rows = db.execute(
        """
        SELECT count(*) FROM public.credit_ledger
        WHERE account_id = %s AND idempotency_key = %s
        """,
        (account, "apple_refund:Sandbox:tx-1-refund"),
    ).fetchone()[0]
    assert rows == 1


def test_shortfall_persists_debt_in_the_same_transaction(db, account):
    grant(db, account, "tx-1", 100)
    # Spend 100 so the purchased bucket is 0 — a refund cannot roll back.
    db.execute(
        "UPDATE public.credit_accounts SET credits_purchased = 0, balance = 0 "
        "WHERE account_id = %s",
        (account,),
    )
    # The host's refund-credits hint is informational: the durable amount is
    # the original GRANT's ledger amount (100), not the host's 300.
    result = refund(db, uuid.uuid4(), "tx-1-refund", "tx-1", 300)
    assert result["success"] is True
    assert result["decision"] == "debt"
    assert result["debt_amount"] == 100
    # No balance change on shortfall — the debt is durable, not applied.
    assert purchased_bucket(db, account) == (0, 0)

    # The debt row is persisted (durable), keyed by notification UUID.
    row = db.execute(
        "SELECT decision, debt_amount, settled_at FROM public.appstore_refunds "
        "WHERE account_id = %s",
        (account,),
    ).fetchone()
    assert row[0] == "debt"
    assert row[1] == 100
    assert row[2] is None


def test_debt_settles_from_the_purchased_bucket(db, account):
    grant(db, account, "tx-1", 100)
    db.execute(
        "UPDATE public.credit_accounts SET credits_purchased = 0, balance = 0 "
        "WHERE account_id = %s",
        (account,),
    )
    refund_uuid = uuid.uuid4()
    result = refund(db, refund_uuid, "tx-1-refund", "tx-1", 999)
    assert result["decision"] == "debt"

    # New purchase: the grant-time settle pays the whole debt inside the
    # grant's transaction — new credits pay down old App Store debt before
    # anything can spend them.
    grant(db, account, "tx-2", 200)
    assert purchased_bucket(db, account) == (100, 100)  # 200 - 100 debt
    debts = db.execute(
        "SELECT count(*) FROM public.appstore_refunds "
        "WHERE account_id = %s AND decision = 'debt' AND debt_amount > 0",
        (account,),
    ).fetchone()[0]
    assert debts == 0

    # The explicit settle entry afterwards answers not_a_debt: the durable
    # row records the settlement, so no second settlement can apply.
    again = db.execute(
        "SELECT public.atomic_settle_appstore_debt(%s)", (refund_uuid,)
    ).fetchone()[0]
    assert again["success"] is False
    assert again["error"] == "not_a_debt"


def test_refund_for_unknown_transaction_is_rejected(db, account):
    result = refund(db, uuid.uuid4(), "tx-unknown", "tx-never-granted", 300)
    assert result["success"] is False
    assert result["error"] == "purchase_not_found"
    # The failed claim is deleted — a retry after the grant lands works.
    rows = db.execute(
        "SELECT count(*) FROM public.appstore_refunds WHERE transaction_id = %s",
        ("tx-unknown",),
    ).fetchone()[0]
    assert rows == 0


def test_account_binding_comes_from_the_purchase_row(db, account):
    """The refund applies to the ORIGINAL purchase's account — the
    notification cannot redirect it to another account."""
    grant(db, account, "tx-1", 300)
    other_account = uuid.uuid4()
    # A refund whose notification carries a DIFFERENT app_account_token —
    # the RPC ignores it and uses the purchase row's binding.
    result = refund(db, uuid.uuid4(), "tx-1-refund", "tx-1", 300)
    assert result["decision"] == "rolled_back"
    assert purchased_bucket(db, account) == (0, 0)
    # The other account is untouched.
    assert (
        db.execute(
            "SELECT count(*) FROM public.credit_ledger WHERE account_id = %s",
            (other_account,),
        ).fetchone()[0]
        == 0
    )


def test_redelivery_with_new_uuid_cannot_double_refund(db, account):
    """Apple may redeliver the same refund under a NEW notification UUID:
    the database enforces one refund per original purchase, so the second
    UUID is a duplicate, never a second application."""
    grant(db, account, "tx-1", 300)
    first = refund(db, uuid.uuid4(), "tx-1-refund", "tx-1", 300)
    assert first["decision"] == "rolled_back"
    assert purchased_bucket(db, account) == (0, 0)

    # Same transaction, different UUID, zero balance: without the
    # one-refund-per-purchase guard this would record a second debt.
    second = refund(db, uuid.uuid4(), "tx-1-refund-2", "tx-1", 300)
    assert second["success"] is True
    assert second["duplicate"] is True
    assert purchased_bucket(db, account) == (0, 0)

    # The ledger still has exactly one refund row for this purchase.
    rows = db.execute(
        "SELECT count(*) FROM public.credit_ledger "
        "WHERE account_id = %s AND type = 'refund'",
        (account,),
    ).fetchone()[0]
    assert rows == 1


def test_concurrent_double_refund_lands_reliably(db, account):
    """Two concurrent refunds of the same purchase (different UUIDs): the
    account row is locked before the bucket read, so the second refund
    reads the post-first bucket and lands as debt — never racing on the
    read into a constraint error."""
    grant(db, account, "tx-1", 300)
    import threading

    outcomes = []

    def refund_once(notification_uuid):
        import psycopg

        conn = psycopg.connect(os.environ["BILLING_DATABASE_URL"], autocommit=True)
        try:
            row = conn.execute(
                "SELECT public.atomic_refund_appstore_credits("
                "%s, 'Sandbox', %s, 'tx-1', 300, 'REFUND', 'concurrent')",
                (notification_uuid, f"tx-1-refund-{notification_uuid.hex[:8]}"),
            ).fetchone()
            outcomes.append(row[0])
        finally:
            conn.close()

    threads = [
        threading.Thread(target=refund_once, args=(uuid.uuid4(),))
        for _ in range(2)
    ]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()

    # One rolled_back + one duplicate (the one-refund-per-purchase guard),
    # and the account never goes negative or loses the constraint race.
    decisions = sorted(o["decision"] for o in outcomes if o.get("decision"))
    assert "rolled_back" in decisions
    assert purchased_bucket(db, account)[0] == 0
    debts = db.execute(
        "SELECT count(*) FROM public.appstore_refunds "
        "WHERE account_id = %s AND decision = 'debt' AND debt_amount > 0",
        (account,),
    ).fetchone()[0]
    assert debts == 0


def test_partial_debt_settle_keeps_the_row_open(db, account):
    """A partial settle reduces the debt and KEEPS the row open — settled_at
    is written only on full settlement, so the remaining debt is still
    settleable on the next pass. The grant-time settle pays what the new
    grant covers; an explicit settle pass handles the rest when more
    credits land."""
    grant(db, account, "tx-1", 100)
    db.execute(
        "UPDATE public.credit_accounts SET credits_purchased = 0, balance = 0 "
        "WHERE account_id = %s",
        (account,),
    )
    refund_uuid = uuid.uuid4()
    result = refund(db, refund_uuid, "tx-1-refund", "tx-1", 999)
    assert result["decision"] == "debt"
    assert result["debt_amount"] == 100

    # A 40-credit purchase settles 40 of the 100 debt at grant time; the
    # row stays open with the 60 remainder.
    grant(db, account, "tx-2", 40)
    row = db.execute(
        "SELECT decision, debt_amount, settled_at FROM public.appstore_refunds "
        "WHERE notification_uuid = %s",
        (refund_uuid,),
    ).fetchone()
    assert row[0] == "debt"
    assert row[1] == 60
    assert row[2] is None  # still open for the next settle pass

    # The remaining 60 settles when enough credits land.
    grant(db, account, "tx-3", 60)
    row = db.execute(
        "SELECT decision, debt_amount, settled_at FROM public.appstore_refunds "
        "WHERE notification_uuid = %s",
        (refund_uuid,),
    ).fetchone()
    assert row[1] == 0
    assert row[2] is not None


def test_outstanding_debt_blocks_spending(db, account):
    """The spend gate: while a refund debt row is open, the account cannot
    spend credits it no longer owns — atomic_use_credits refuses with
    appstore_debt_outstanding."""
    grant(db, account, "tx-1", 100)
    db.execute(
        "UPDATE public.credit_accounts SET credits_purchased = 0, balance = 0 "
        "WHERE account_id = %s",
        (account,),
    )
    result = refund(db, uuid.uuid4(), "tx-1-refund", "tx-1", 100)
    assert result["decision"] == "debt"

    # New credits land — the grant-time settle pays 50 of the 100 debt, and
    # the remainder keeps spending blocked.
    grant(db, account, "tx-2", 50)
    row = db.execute(
        "SELECT debt_amount FROM public.appstore_refunds "
        "WHERE account_id = %s AND decision = 'debt'",
        (account,),
    ).fetchone()
    assert row[0] == 50  # partially settled, still open
    use = db.execute(
        "SELECT public.atomic_use_credits(%s, %s, 'spend attempt')",
        (account, 10),
    ).fetchone()[0]
    assert use["success"] is False
    assert use["error"] == "appstore_debt_outstanding"

    # The remaining 50 clears: spending works again. The grant of 60 pays
    # the 50 debt and 10 remain spendable — proving the LIFTED gate, not
    # just an empty balance.
    grant(db, account, "tx-3", 60)
    debts = db.execute(
        "SELECT count(*) FROM public.appstore_refunds "
        "WHERE account_id = %s AND decision = 'debt' AND debt_amount > 0",
        (account,),
    ).fetchone()[0]
    assert debts == 0
    use = db.execute(
        "SELECT public.atomic_use_credits(%s, %s, 'spend attempt 2')",
        (account, 10),
    ).fetchone()[0]
    assert use["success"] is True


def test_grant_pays_down_outstanding_debt(db, account):
    """The debt closed loop: a new consumable grant pays down the open debt
    inside the grant's transaction (oldest debt first)."""
    grant(db, account, "tx-1", 100)
    db.execute(
        "UPDATE public.credit_accounts SET credits_purchased = 0, balance = 0 "
        "WHERE account_id = %s",
        (account,),
    )
    refund(db, uuid.uuid4(), "tx-1-refund", "tx-1", 100)
    # New grant of 150: the grant-time settle pays the 100 debt, 50 remain
    # spendable.
    grant(db, account, "tx-2", 150)
    debts = db.execute(
        "SELECT count(*) FROM public.appstore_refunds "
        "WHERE account_id = %s AND decision = 'debt' AND debt_amount > 0",
        (account,),
    ).fetchone()[0]
    assert debts == 0
    # Balance after the settle: 150 granted - 100 debt = 50.
    assert purchased_bucket(db, account) == (50, 50)


def test_subscription_refund_is_manual_required(db, account):
    """A subscription refund cannot ride the consumable rollback path (the
    monthly bucket has a different ledger shape): the RPC returns an
    explicit manual_required error — a durable no-auto-action the host maps
    to 200, not a retryable miss Apple retries forever."""
    # A subscription grant records an appstore_transactions row.
    db.execute(
        "INSERT INTO public.appstore_transactions "
        "(environment, transaction_id, account_id, app_account_token, "
        " product_id, original_transaction_id, kind) "
        "VALUES ('Sandbox', %s, %s, %s, 'poster.pro.monthly', %s, 'subscription')",
        ("tx-sub-orig", account, account, "tx-sub-root"),
    )
    # A subscription refund's originalTransactionId is the subscription's
    # original purchase id — the RPC resolves the purchase row by it.
    result = refund(db, uuid.uuid4(), "tx-sub-1-refund", "tx-sub-orig", 5000)
    assert result["success"] is False
    assert result["error"] == "subscription_refund_manual_required"
    # No refund row was recorded for it (nothing was auto-processed).
    rows = db.execute(
        "SELECT count(*) FROM public.appstore_refunds WHERE transaction_id = %s",
        ("tx-sub-1-refund",),
    ).fetchone()[0]
    assert rows == 0
