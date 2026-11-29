"""Tests for App Store Server Notifications V2 handling.

The fixtures use the REAL V2 structure: the notification fields
(notificationType, notificationUUID) at the top level of the outer JWS
payload, and the transaction details inside data.signedTransactionInfo —
a second JWS whose payload carries the transaction fields.
"""

import base64
import json

import pytest

from billing_kit.appstore_notifications import (
    NotificationValidationError,
    RefundDecision,
    SignedPayload,
    decide_refund,
    parse_signed_payload,
)


def _b64url(value: bytes) -> str:
    return base64.urlsafe_b64encode(value).decode().rstrip("=")


def make_transaction_info(
    transaction_id: str = "555",
    original_transaction_id: str = "444",
    app_account_token: str = "tok-1",
    bundle_id: str = "com.suri.lodestar",
) -> str:
    """The inner signedTransactionInfo JWS (Apple signs it with the same
    chain; structural decoding here does not verify signatures)."""
    payload = {
        "transactionId": transaction_id,
        "originalTransactionId": original_transaction_id,
        "appAccountToken": app_account_token,
        "bundleId": bundle_id,
        "environment": "Sandbox",
        "type": "Consumable",
    }
    return f"header.{_b64url(json.dumps(payload).encode())}.signature"


def make_jws(notification_uuid: str = "n-1", notification_type: str = "REFUND") -> str:
    """The outer notification JWS with the REAL V2 structure."""
    payload = {
        "notificationType": notification_type,
        "subtype": "SUMMARY",
        "notificationUUID": notification_uuid,
        "data": {
            "bundleId": "com.suri.lodestar",
            "environment": "Sandbox",
            "signedTransactionInfo": make_transaction_info(),
            "status": 1,
        },
    }
    return f"header.{_b64url(json.dumps(payload).encode())}.signature"


def test_parse_signed_payload() -> None:
    signed = parse_signed_payload(make_jws())
    assert signed.notification_uuid == "n-1"
    assert signed.notification_type == "REFUND"
    assert signed.transaction_id == "555"
    assert signed.original_transaction_id == "444"
    assert signed.app_account_token == "tok-1"
    assert signed.bundle_id == "com.suri.lodestar"


def test_parse_rejects_malformed_jws() -> None:
    with pytest.raises(NotificationValidationError):
        parse_signed_payload("header.signature")
    with pytest.raises(NotificationValidationError):
        parse_signed_payload("header.@@@bad@@@.signature")


def test_parse_requires_notification_uuid() -> None:
    jws = make_jws(notification_uuid="")
    with pytest.raises(NotificationValidationError):
        parse_signed_payload(jws)


def test_refund_rolls_back_when_balance_suffices() -> None:
    signed = parse_signed_payload(make_jws())
    assert decide_refund(signed, ledger_balance=500, refund_credits=300, seen_uuids=set()) == RefundDecision.ROLLED_BACK


def test_refund_records_debt_when_balance_insufficient() -> None:
    signed = parse_signed_payload(make_jws())
    assert decide_refund(signed, ledger_balance=100, refund_credits=300, seen_uuids=set()) == RefundDecision.DEBT


def test_notification_uuid_dedup() -> None:
    signed = parse_signed_payload(make_jws())
    seen = {"n-1"}
    assert decide_refund(signed, ledger_balance=500, refund_credits=300, seen_uuids=seen) == RefundDecision.DUPLICATE


def test_non_refund_type_rejected() -> None:
    signed = parse_signed_payload(make_jws(notification_type="SUBSCRIPTION_RENEWED"))
    assert decide_refund(signed, ledger_balance=500, refund_credits=300, seen_uuids=set()) == RefundDecision.REJECTED


def test_revocation_uses_same_loop() -> None:
    signed = parse_signed_payload(make_jws(notification_type="REVOCATION"))
    assert decide_refund(signed, ledger_balance=500, refund_credits=300, seen_uuids=set()) == RefundDecision.ROLLED_BACK
