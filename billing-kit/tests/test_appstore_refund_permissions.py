"""Refund storage and RPCs are private to the server's service role."""
import os
from pathlib import Path

import pytest


@pytest.mark.skipif(not os.environ.get('BILLING_DATABASE_URL'), reason='requires isolated Postgres')
def test_refund_permissions_reject_clients_and_allow_service_role():
    import psycopg

    migrations = Path(__file__).parents[1] / 'migrations'
    with psycopg.connect(os.environ['BILLING_DATABASE_URL'], autocommit=True) as db:
        db.execute('BEGIN')
        try:
            for role in ['anon', 'authenticated', 'service_role']:
                if not db.execute('SELECT 1 FROM pg_roles WHERE rolname=%s', (role,)).fetchone():
                    db.execute(f'CREATE ROLE {role}' + (' BYPASSRLS' if role == 'service_role' else ''))
            for migration in sorted(migrations.glob("*.sql"))[1:]:
                db.execute(migration.read_text())
            reversal = 'public.reconcile_stripe_pack_reversal(uuid,text,text,bigint,text,integer,bigint)'
            assert db.execute("SELECT has_function_privilege('service_role', %s, 'EXECUTE')", (reversal,)).fetchone()[0]
            for role in ['anon', 'authenticated']:
                assert not db.execute("SELECT has_function_privilege(%s, %s, 'EXECUTE')", (role, reversal)).fetchone()[0]
                assert not db.execute("SELECT has_table_privilege(%s, 'public.stripe_pack_reversals', 'SELECT')", (role,)).fetchone()[0]
                assert not db.execute("SELECT has_table_privilege(%s, 'public.appstore_refunds', 'SELECT')", (role,)).fetchone()[0]
                assert not db.execute("SELECT has_function_privilege(%s, 'public.atomic_settle_appstore_debt(uuid)', 'EXECUTE')", (role,)).fetchone()[0]
                assert not db.execute("SELECT has_function_privilege(%s, 'public.atomic_refund_appstore_credits(uuid,text,text,text,integer,text,text)', 'EXECUTE')", (role,)).fetchone()[0]
            assert db.execute("SELECT has_table_privilege('service_role', 'public.appstore_refunds', 'UPDATE')").fetchone()[0]
            db.execute('SET LOCAL ROLE service_role')
            assert not db.execute("SELECT public.appstore_debt_outstanding('00000000-0000-0000-0000-000000000000')").fetchone()[0]
            result = db.execute("SELECT public.atomic_refund_appstore_credits(gen_random_uuid(),'Sandbox','missing','missing',0,'REFUND','permission probe')").fetchone()[0]
            assert result['success'] is False
        finally:
            db.execute('ROLLBACK')
