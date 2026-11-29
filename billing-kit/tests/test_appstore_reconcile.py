"""Tests for ledger reconciliation against App Store refunds."""

from billing_kit.appstore_notifications import RefundDecision, SignedPayload
from billing_kit.appstore_reconcile import ReconciliationReport, reconcile_refund


def make_signed(transaction_id: str = "555") -> SignedPayload:
    return SignedPayload(
        notification_uuid="n-1",
        notification_type="REFUND",
        transaction_id=transaction_id,
        original_transaction_id="444",
        app_account_token="tok-1",
        bundle_id="com.suri.lodestar",
        environment="Sandbox",
    )


def test_refund_rolls_back_ledger_entry() -> None:
    report = ReconciliationReport()
    entry = {"transaction_id": "555", "credits": 300}
    outcome = reconcile_refund(make_signed(), RefundDecision.ROLLED_BACK, entry, report)
    assert outcome == RefundDecision.ROLLED_BACK
    assert report.rolled_back == 1
    assert report.reconciled == 1
    assert report.debt_records == 0


def test_refund_records_debt_when_balance_short() -> None:
    report = ReconciliationReport()
    entry = {"transaction_id": "555", "credits": 300}
    outcome = reconcile_refund(make_signed(), RefundDecision.DEBT, entry, report)
    assert outcome == RefundDecision.DEBT
    assert report.debt_records == 1
    assert report.rolled_back == 0


def test_refund_without_ledger_entry_is_not_reconciled() -> None:
    report = ReconciliationReport()
    outcome = reconcile_refund(make_signed(), RefundDecision.ROLLED_BACK, None, report)
    assert outcome == RefundDecision.REJECTED
    assert report.skipped == 1
    assert report.reconciled == 0
    assert report.details[0]["reason"] == "no_ledger_entry"


def test_duplicate_notification_is_skipped_not_reconciled() -> None:
    report = ReconciliationReport()
    entry = {"transaction_id": "555", "credits": 300}
    outcome = reconcile_refund(make_signed(), RefundDecision.DUPLICATE, entry, report)
    assert outcome == RefundDecision.DUPLICATE
    assert report.skipped == 1
    assert report.reconciled == 0


def test_report_serializes_machine_readable_json() -> None:
    import json

    report = ReconciliationReport()
    reconcile_refund(make_signed(), RefundDecision.ROLLED_BACK, {"transaction_id": "555", "credits": 300}, report)
    raw = report.as_dict()
    # Round-trips as JSON with the documented keys.
    encoded = json.dumps(raw)
    decoded = json.loads(encoded)
    assert decoded["rolled_back"] == 1
    assert decoded["debt_records"] == 0
    assert decoded["skipped"] == 0
