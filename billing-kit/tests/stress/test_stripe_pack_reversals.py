import os
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4

import pytest

psycopg = pytest.importorskip("psycopg")


@pytest.fixture
def pack():
    dsn = os.getenv("BILLING_TEST_POSTGRES_DSN")
    if not dsn:
        pytest.skip("Disposable Postgres required")
    account = str(uuid4())
    session = "cs_test_" + uuid4().hex
    with psycopg.connect(dsn, autocommit=True) as conn:
        def add(n, ident):
            conn.execute("select atomic_add_credits(%s,%s,'purchased','QA','purchase',%s,%s)",
                         (account, n, ident, ident))
        add(2100, session)
        yield conn, account, session, add


def settle(pack, object_id, rank, amount):
    _, account, session, _ = pack
    with psycopg.connect(os.environ["BILLING_TEST_POSTGRES_DSN"], autocommit=True) as worker:
        return worker.execute("select reconcile_stripe_pack_reversal(%s,%s,%s,2000,%s,%s,%s)",
                              (account, session, 'ch_' + session, object_id, rank, amount)).fetchone()[0]


def balance(pack):
    conn, account, *_ = pack
    return conn.execute("select credits_purchased,stripe_pack_debt,balance from credit_accounts "
                        "where account_id=%s", (account,)).fetchone()


def test_concurrent_partial_refunds_and_dispute_capped_and_restored(pack):
    rid = 're_' + uuid4().hex
    did = 'dp_' + uuid4().hex
    with ThreadPoolExecutor(4) as pool:
        assert all(x['success'] for x in pool.map(lambda _: settle(pack, rid, 2, 500), range(4)))
    assert balance(pack) == (1575, 0, 1575)
    settle(pack, did, 3, 2000)
    assert balance(pack) == (0, 0, 0)
    settle(pack, did, 5, 0)
    settle(pack, did, 3, 2000)
    assert balance(pack) == (1575, 0, 1575)
    settle(pack, rid, 3, 0)
    assert balance(pack) == (2100, 0, 2100)


def test_spent_pack_creates_debt_and_collects_from_later_purchase(pack):
    conn, account, session, add = pack
    conn.execute("update credit_accounts set credits_purchased=100,balance=100 where account_id=%s", (account,))
    did = 'dp_' + uuid4().hex
    settle(pack, did, 3, 2000)
    assert balance(pack) == (0, 2000, 0)
    add(500, session + 'new')
    assert balance(pack) == (0, 1500, 0)
    settle(pack, did, 5, 0)
    assert balance(pack) == (600, 0, 600)


def test_refund_before_grant_and_wrong_account_retry(pack):
    conn, account, session, add = pack
    late = session + 'later'
    args = (account, late, 'ch_test', 500, 're_' + uuid4().hex, 2, 500)
    def call():
        return conn.execute("select reconcile_stripe_pack_reversal(%s,%s,%s,%s,%s,%s,%s)", args).fetchone()[0]
    assert call() == {'success': False}
    add(500, late)
    assert call() == {'success': True}
    assert balance(pack) == (2100, 0, 2100)
