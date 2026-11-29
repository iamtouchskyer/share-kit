"""Ledger reconciliation for App Store purchases in Suri projects.

Scheduled job (never a public route): compares Apple's transaction state
against the shared ledger, rolls back refunded consumables when the balance
suffices, otherwise records debt/frozen spend. A transaction is never silently
marked finished without this loop.
"""

from __future__ import annotations

from dataclasses import dataclass, field

from billing_kit.appstore_notifications import RefundDecision, SignedPayload


@dataclass
class ReconciliationReport:
    reconciled: int = 0
    rolled_back: int = 0
    debt_records: int = 0
    skipped: int = 0
    details: list[dict] = field(default_factory=list)

    def as_dict(self) -> dict:
        return {
            "reconciled": self.reconciled,
            "rolled_back": self.rolled_back,
            "debt_records": self.debt_records,
            "skipped": self.skipped,
            "details": self.details,
        }


def reconcile_refund(
    signed: SignedPayload,
    decision: str,
    ledger_entry: dict | None,
    report: ReconciliationReport,
) -> str:
    """Apply one refund/revocation to the report.

    ``ledger_entry`` is the credited ledger record for the transaction, or
    None when no credit exists — a refund with no matching credit is skipped,
    never silently marked reconciled.
    """
    if decision == RefundDecision.DUPLICATE:
        report.skipped += 1
        return RefundDecision.DUPLICATE
    if ledger_entry is None:
        report.skipped += 1
        report.details.append(
            {"transaction_id": signed.transaction_id, "reason": "no_ledger_entry"}
        )
        return RefundDecision.REJECTED
    if decision == RefundDecision.ROLLED_BACK:
        report.rolled_back += 1
        report.reconciled += 1
        return RefundDecision.ROLLED_BACK
    if decision in {RefundDecision.DEBT, RefundDecision.FROZEN}:
        report.debt_records += 1
        report.reconciled += 1
        return decision
    report.skipped += 1
    return RefundDecision.REJECTED
