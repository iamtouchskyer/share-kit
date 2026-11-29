"""Shared parameterized IAP acceptance harness for Suri projects.

Runs the StoreKit 2 billing evidence checks per app and emits machine-readable
JSON with ``passed`` / ``failed`` / ``manual_required`` / ``blocked`` reasons,
plus the TestFlight/sandbox evidence checklist. Local StoreKit Testing (Xcode)
is labeled as such and never claimed as TestFlight evidence.
"""

from __future__ import annotations

import json
from dataclasses import dataclass, field
from pathlib import Path


@dataclass
class HarnessCase:
    app: str
    bundle_id: str
    storekit_config: str | None
    products: list[str]
    consumable_mode: bool
    subscription_mode: bool


@dataclass
class HarnessResult:
    app: str
    status: str  # passed | failed | manual_required | blocked
    reasons: list[str] = field(default_factory=list)
    evidence_checklist: list[str] = field(default_factory=list)

    def as_dict(self) -> dict:
        return {
            "app": self.app,
            "status": self.status,
            "reasons": self.reasons,
            "evidence_checklist": self.evidence_checklist,
        }


TESTFLIGHT_CHECKLIST = [
    "commit/build identifier for the TestFlight build",
    "ASC transaction id returned by Apple",
    "Apple environment (Sandbox or Production) recorded",
    "server log excerpt showing the credit entry for that transaction id",
    "ledger readback before and after the purchase",
    "xcresult or screenshot per purchase state transition",
]

LOCAL_STOREKIT_LABEL = (
    "local StoreKit Testing (Xcode) — plumbing only, never TestFlight evidence"
)


def run_case(case: HarnessCase, asc_reachable: bool, manifest_provenance: str) -> HarnessResult:
    """Run one app's evidence checks. Fail-closed on missing authority."""
    if manifest_provenance != "asc":
        return HarnessResult(
            app=case.app,
            status="blocked",
            reasons=[
                f"manifest provenance '{manifest_provenance}': product ids must come from App Store Connect"
            ],
            evidence_checklist=TESTFLIGHT_CHECKLIST,
        )
    reasons: list[str] = []
    manual_required: list[str] = []
    if not case.products:
        reasons.append("no current-sale products in the manifest")
    if case.storekit_config is None or not Path(case.storekit_config).exists():
        reasons.append("per-app .storekit file missing")
    if not asc_reachable:
        manual_required.append(
            "ASC unreachable in this environment: real-device TestFlight evidence is required"
        )
    evidence_checklist = list(TESTFLIGHT_CHECKLIST)
    if case.consumable_mode:
        evidence_checklist.append("consumable apple:<transactionId> idempotency confirmed")
    if case.subscription_mode:
        evidence_checklist.append(
            "subscription appstore_subscription:<originalTransactionId>:<transactionId> idempotency confirmed"
        )
    if reasons:
        return HarnessResult(
            app=case.app,
            status="failed",
            reasons=reasons + manual_required,
            evidence_checklist=evidence_checklist,
        )
    if manual_required:
        return HarnessResult(
            app=case.app,
            status="manual_required",
            reasons=manual_required,
            evidence_checklist=evidence_checklist,
        )
    return HarnessResult(
        app=case.app,
        status="passed",
        evidence_checklist=evidence_checklist,
    )


def emit_report(results: list[HarnessResult], path: str | Path) -> None:
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w") as handle:
        json.dump(
            {
                "harness": "suri-iap-acceptance",
                "label": LOCAL_STOREKIT_LABEL,
                "results": [result.as_dict() for result in results],
            },
            handle,
            indent=2,
        )
        handle.write("\n")
