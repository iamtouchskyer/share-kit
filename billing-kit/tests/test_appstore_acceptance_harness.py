"""Tests for the shared parameterized IAP acceptance harness."""

import json
from pathlib import Path

from billing_kit.appstore_acceptance_harness import (
    HarnessCase,
    run_case,
    emit_report,
)


def make_case(tmp_path: Path, storekit: bool = True) -> HarnessCase:
    path = None
    if storekit:
        path = tmp_path / "Lodestar.storekit"
        path.write_text('<?xml version="1.0" encoding="UTF-8"?>\n')
    return HarnessCase(
        app="lodestar",
        bundle_id="com.suri.lodestar",
        storekit_config=str(path) if path else None,
        products=["credits.300"],
        consumable_mode=True,
        subscription_mode=False,
    )


def test_blocked_when_provenance_is_not_asc(tmp_path: Path) -> None:
    case = make_case(tmp_path)
    result = run_case(case, asc_reachable=True, manifest_provenance="blocked")
    assert result.status == "blocked"
    assert "App Store Connect" in result.reasons[0]


def test_failed_when_storekit_missing(tmp_path: Path) -> None:
    case = make_case(tmp_path, storekit=False)
    result = run_case(case, asc_reachable=True, manifest_provenance="asc")
    assert result.status == "failed"
    assert any(".storekit" in reason for reason in result.reasons)


def test_manual_required_when_asc_unreachable(tmp_path: Path) -> None:
    case = make_case(tmp_path)
    result = run_case(case, asc_reachable=False, manifest_provenance="asc")
    assert result.status == "manual_required"
    assert "TestFlight" in result.reasons[0]


def test_passed_with_full_evidence_checklist(tmp_path: Path) -> None:
    case = make_case(tmp_path)
    result = run_case(case, asc_reachable=True, manifest_provenance="asc")
    assert result.status == "passed"
    # Consumable idempotency is on the checklist when the app is consumable-only.
    assert any("apple:<transactionId>" in item for item in result.evidence_checklist)


def test_subscription_checklist_entry(tmp_path: Path) -> None:
    case = make_case(tmp_path)
    case.subscription_mode = True
    result = run_case(case, asc_reachable=True, manifest_provenance="asc")
    assert result.status == "passed"
    assert any(
        "appstore_subscription:" in item for item in result.evidence_checklist
    )


def test_report_serializes_machine_readable_json(tmp_path: Path) -> None:
    case = make_case(tmp_path)
    result = run_case(case, asc_reachable=True, manifest_provenance="asc")
    path = tmp_path / "report.json"
    emit_report([result], path)
    raw = json.loads(path.read_text())
    assert raw["harness"] == "suri-iap-acceptance"
    assert raw["label"].startswith("local StoreKit Testing")
    assert raw["results"][0]["app"] == "lodestar"
    assert raw["results"][0]["status"] in {
        "passed", "failed", "manual_required", "blocked",
    }
