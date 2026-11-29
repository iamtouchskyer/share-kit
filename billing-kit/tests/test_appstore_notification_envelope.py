import base64
import json

import pytest

from billing_kit import appstore_notification_envelope as envelope
from billing_kit.appstore_notifications import NotificationValidationError, SignatureVerificationError


def make_jws(notification_type="TEST", bundle_id="com.suri.lodestar"):
    payload = {
        "notificationType": notification_type,
        "notificationUUID": "n-1",
        "data": {"bundleId": bundle_id, "environment": "Sandbox"},
    }
    body = base64.urlsafe_b64encode(json.dumps(payload).encode()).decode().rstrip("=")
    return f"header.{body}.signature"


def test_test_notification_needs_no_transaction(monkeypatch):
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    monkeypatch.setattr(envelope, "verify_apple_signature", lambda _: None)
    result = envelope.require_verified_envelope(make_jws())
    assert result.notification_type == "TEST"
    assert result.bundle_id == "com.suri.lodestar"
    assert result.environment == "Sandbox"


def test_other_signed_event_can_be_ignored(monkeypatch):
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    monkeypatch.setattr(envelope, "verify_apple_signature", lambda _: None)
    assert envelope.require_verified_envelope(make_jws("DID_RENEW")).notification_type == "DID_RENEW"


def test_missing_bundle_is_rejected(monkeypatch):
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    monkeypatch.setattr(envelope, "verify_apple_signature", lambda _: None)
    with pytest.raises(NotificationValidationError):
        envelope.require_verified_envelope(make_jws(bundle_id=""))


def test_signature_gate_and_signature_are_required(monkeypatch):
    monkeypatch.delenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", raising=False)
    with pytest.raises(SignatureVerificationError):
        envelope.require_verified_envelope(make_jws())
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    with pytest.raises(SignatureVerificationError):
        envelope.require_verified_envelope(make_jws())
