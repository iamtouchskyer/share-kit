"""Verify Apple notification routing fields before refund processing."""

import base64
import binascii
import json
from dataclasses import dataclass

from billing_kit.appstore_notifications import (
    NotificationValidationError,
    SignatureVerificationError,
    signature_verification_enabled,
    verify_apple_signature,
)


@dataclass(frozen=True)
class VerifiedEnvelope:
    notification_type: str
    notification_uuid: str
    bundle_id: str
    environment: str


def require_verified_envelope(jws: str) -> VerifiedEnvelope:
    if not signature_verification_enabled():
        raise SignatureVerificationError("notification signature verification is disabled")
    verify_apple_signature(jws)
    try:
        parts = jws.split(".")
        payload_bytes = base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4))
        payload = json.loads(payload_bytes)
        data = payload["data"]
        notification_type = payload["notificationType"]
        notification_uuid = payload["notificationUUID"]
        bundle_id = data["bundleId"]
        environment = data["environment"]
    except (IndexError, KeyError, TypeError, ValueError, binascii.Error) as error:
        raise NotificationValidationError("invalid notification envelope") from error
    if not isinstance(data, dict) or not all(
        isinstance(value, str) and value
        for value in (notification_type, notification_uuid, bundle_id, environment)
    ) or environment not in {"Sandbox", "Production"}:
        raise NotificationValidationError("invalid notification envelope")
    return VerifiedEnvelope(notification_type, notification_uuid, bundle_id, environment)
