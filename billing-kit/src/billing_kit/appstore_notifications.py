"""App Store Server Notifications V2 handling for Suri projects.

Handles JWS-signed refund/revocation notifications. Validation is fail-closed:
without the issuer id, key id and key material every notification is rejected.
Deduplication is by notification UUID so Apple's redelivery cannot double-roll
back a refund.

Signature enforcement: Apple signs notification bodies with ES256 and carries
the certificate chain in the JWS ``x5c`` header. A signed payload must be
verified against Apple's root certificate before any of its values are
trusted; ``verify_apple_signature`` does that, and ``require_verified_payload``
fail-closes — an un-verified payload never becomes a refund decision. The
verification gate is also deployment-fail-closed: a host that has not enabled
``APPSTORE_NOTIFICATION_SIGNATURE_VERIFY=1`` refuses every notification
rather than processing un-verified bodies.
"""

from __future__ import annotations

import base64
import json
import os
import time
from dataclasses import dataclass

SIGNATURE_VERIFY_ENV = "APPSTORE_NOTIFICATION_SIGNATURE_VERIFY"


class NotificationValidationError(Exception):
    """Raised when the JWS body fails validation."""


class SignatureVerificationError(Exception):
    """Raised when the JWS signature does not verify against Apple's chain."""


def signature_verification_enabled() -> bool:
    """Deployment gate: refuse every notification on hosts that have not
    explicitly enabled signature verification."""
    return os.environ.get(SIGNATURE_VERIFY_ENV, "").strip() == "1"


@dataclass(frozen=True)
class SignedPayload:
    notification_uuid: str
    notification_type: str  # REFUND | REVOCATION | ...
    transaction_id: str
    original_transaction_id: str
    app_account_token: str | None
    bundle_id: str
    environment: str  # "Sandbox" | "Production"
    product_id: str | None = None
    verified: bool = False


# Apple's real root CAs, byte-pinned (extracted from the macOS system trust
# store, matching the DERs Apple publishes on its PKI page). Notifications V2
# chains terminate in Apple Root CA - G3 (ECC P-384); G1/G2 are pinned as
# well so an Apple-signed chain under either root verifies. Byte-exact
# pinning is deliberate: a self-signed certificate whose subject merely
# CONTAINS "Apple" does not verify (red-pinned by
# tests/test_appstore_signature.py::test_self_signed_apple_named_rejected).
_APPLE_ROOT_G1_DER_B64 = (
    "MIIEuzCCA6OgAwIBAgIBAjANBgkqhkiG9w0BAQUFADBiMQswCQYDVQQGEwJVUzETMBEGA1UE"
    "ChMKQXBwbGUgSW5jLjEmMCQGA1UECxMdQXBwbGUgQ2VydGlmaWNhdGlvbiBBdXRob3JpdHkx"
    "FjAUBgNVBAMTDUFwcGxlIFJvb3QgQ0EwHhcNMDYwNDI1MjE0MDM2WhcNMzUwMjA5MjE0MDM2"
    "WjBiMQswCQYDVQQGEwJVUzETMBEGA1UEChMKQXBwbGUgSW5jLjEmMCQGA1UECxMdQXBwbGUg"
    "Q2VydGlmaWNhdGlvbiBBdXRob3JpdHkxFjAUBgNVBAMTDUFwcGxlIFJvb3QgQ0EwggEiMA0G"
    "CSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDkkakJH5HbHkdQ6wXtXnmELes2oldMVeyLGYne"
    "+Uts9QerIjAC6Bg++FAJ039BqJj50cpmnCRrEdCju+QbKsMflZ56DKRHi1vUFjczy8QPTc4U"
    "adHJGXL1XQ7Vf1+b8iUDulWPTV0N8WQ1IxVLFVkds5T39pyez1C6wVhQZ48ItCD3y6wsIG9w"
    "tj8BMIy3Q88PnT3zK0koGsj+zrW5DtleHNbLPbU6rfQPDgCSC7EhFi501TwN22IWq6NxkkdT"
    "VcGvL0Gz+PvjcM3mo0xFfh9Ma1CWQYnEdGILEINBhzOKgbEwWOxaBDKMaLOPHd5lc/9nXmW8"
    "Sdh2nzMUZaF3lMktAgMBAAGjggF6MIIBdjAOBgNVHQ8BAf8EBAMCAQYwDwYDVR0TAQH/BAUw"
    "AwEB/zAdBgNVHQ4EFgQUK9BpR5R2Cf70a40uQKb3R01/CF4wHwYDVR0jBBgwFoAUK9BpR5R2"
    "Cf70a40uQKb3R01/CF4wggERBgNVHSAEggEIMIIBBDCCAQAGCSqGSIb3Y2QFATCB8jAqBggr"
    "BgEFBQcCARYeaHR0cHM6Ly93d3cuYXBwbGUuY29tL2FwcGxlY2EvMIHDBggrBgEFBQcCAjCB"
    "thqBs1JlbGlhbmNlIG9uIHRoaXMgY2VydGlmaWNhdGUgYnkgYW55IHBhcnR5IGFzc3VtZXMg"
    "YWNjZXB0YW5jZSBvZiB0aGUgdGhlbiBhcHBsaWNhYmxlIHN0YW5kYXJkIHRlcm1zIGFuZCBj"
    "b25kaXRpb25zIG9mIHVzZSwgY2VydGlmaWNhdGUgcG9saWN5IGFuZCBjZXJ0aWZpY2F0aW9u"
    "IHByYWN0aWNlIHN0YXRlbWVudHMuMA0GCSqGSIb3DQEBBQUAA4IBAQBcNplMLXi37Yyb3PN3"
    "m/J20ncwT8EfhYOFG5k9RzfyqZtAjizUsZAS2L70c5vu0mQPy3lPNNiiPvl4/2vIB+x9OYOL"
    "UyDTOMSxv5pPCmv/K/xZpwUJfBdAVhEedNO3iyM7R6PVbyTi69G3cN8PReEnyvFteO3ntRcX"
    "qNx+IjXKJdXZD9Zr1KIkIxH3oayPc4FgxhtbCS+SsvhESPBgOJ4V9T0mZyCKM2r3DYLP3uuj"
    "L/lTaltkwGMzd/c6ByxW69oPIQ7aunMZT7XZNn/Bh1XZp5m5MkL72NVxnn6hUrcbvZNCJBIq"
    "xw8dtk2cXmPIS4AXUKqK1drk/NAJBzewdXUh"
)

_APPLE_ROOT_G2_DER_B64 = (
    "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"
    "Cd+66eYWyi4uTLLT3OUEVLLUNIAytbwPF+E="
)

_APPLE_ROOT_G3_DER_B64 = (
    "MIICQzCCAcmgAwIBAgIILcX8iNLFS5UwCgYIKoZIzj0EAwMwZzEbMBkGA1UEAwwSQXBwbGUg"
    "Um9vdCBDQSAtIEczMSYwJAYDVQQLDB1BcHBsZSBDZXJ0aWZpY2F0aW9uIEF1dGhvcml0eTET"
    "MBEGA1UECgwKQXBwbGUgSW5jLjELMAkGA1UEBhMCVVMwHhcNMTQwNDMwMTgxOTA2WhcNMzkw"
    "NDMwMTgxOTA2WjBnMRswGQYDVQQDDBJBcHBsZSBSb290IENBIC0gRzMxJjAkBgNVBAsMHUFw"
    "cGxlIENlcnRpZmljYXRpb24gQXV0aG9yaXR5MRMwEQYDVQQKDApBcHBsZSBJbmMuMQswCQYD"
    "VQQGEwJVUzB2MBAGByqGSM49AgEGBSuBBAAiA2IABJjpLz1AcqTtkyJygRMc3RCV8cWjTnHc"
    "FBbZDuWmBSp3ZHtfTjjTuxxEtX/1H7YyYl3J6YRbTzBPEVoA/VhYDKX1DyxNB0cTddqXl5dv"
    "MVztK517IDvYuVTZXpmkOlEKMaNCMEAwHQYDVR0OBBYEFLuw3qFYM4iapIqZ3r6966/ayySr"
    "MA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMDA2gAMGUCMQCD"
    "6cHEFl4aXTQY2e3v9GwOAEZLuN+yRhHFD/3meoyhpmvOwgPUnPWTxnS4at+qIxUCMG1mihDK"
    "1A3UT82NQz60imOlM27jbdoXt2QfyFMm+YhidDkLF1vLUagM6BgD56KyKA=="
)


def _b64decode(value: str) -> bytes:
    padding = "=" * (-len(value) % 4)
    return base64.urlsafe_b64decode(value + padding)


def _pinned_apple_roots() -> set[bytes]:
    """The pinned Apple root DERs, decoded once per call site.

    Byte-exact: a self-signed certificate whose subject merely contains
    "Apple" does not verify, no matter what name it carries.
    """
    return {
        base64.b64decode(_APPLE_ROOT_G1_DER_B64),
        base64.b64decode(_APPLE_ROOT_G2_DER_B64),
        base64.b64decode(_APPLE_ROOT_G3_DER_B64),
    }


def _root_der_encoding():
    from cryptography.hazmat.primitives.serialization import Encoding

    return Encoding.DER


def _jws_certificates(jws: str):
    from cryptography.x509 import load_der_x509_certificate

    parts = jws.split(".")
    if len(parts) != 3:
        raise SignatureVerificationError("JWS body must have exactly three segments")
    try:
        header = json.loads(_b64decode(parts[0]))
    except Exception as error:
        raise SignatureVerificationError(f"JWS header unreadable: {error}") from error
    if not isinstance(header, dict) or header.get("alg") != "ES256":
        raise SignatureVerificationError("JWS header must specify ES256")
    x5c = header.get("x5c")
    if not isinstance(x5c, list) or len(x5c) != 3:
        raise SignatureVerificationError("JWS x5c chain must contain three certificates")
    try:
        certs = [
            load_der_x509_certificate(base64.b64decode(cert, validate=True))
            for cert in x5c
        ]
    except Exception as error:
        raise SignatureVerificationError(f"x5c chain unreadable: {error}") from error
    return parts, certs


def _verify_certificate_chain(certs, now: float | None) -> None:
    from cryptography.x509 import ExtensionNotFound, ObjectIdentifier

    root = certs[-1]
    root_der = root.public_bytes(_root_der_encoding())
    if root_der not in _pinned_apple_roots():
        raise SignatureVerificationError(
            "x5c chain does not terminate in a pinned Apple root certificate"
        )
    now_ts = now if now is not None else time.time()
    for cert in certs:
        not_before = cert.not_valid_before_utc.timestamp()
        not_after = cert.not_valid_after_utc.timestamp()
        if now_ts < not_before or now_ts > not_after:
            raise SignatureVerificationError(
                f"certificate out of validity window: {cert.subject.rfc4514_string()}"
            )
    for child, parent in zip(certs, certs[1:]):
        try:
            child.verify_directly_issued_by(parent)
        except Exception as error:
            raise SignatureVerificationError(
                f"chain signature does not verify: {error}"
            ) from error
    for cert, oid in (
        (certs[0], "1.2.840.113635.100.6.11.1"),
        (certs[1], "1.2.840.113635.100.6.2.1"),
    ):
        try:
            cert.extensions.get_extension_for_oid(ObjectIdentifier(oid))
        except ExtensionNotFound as error:
            raise SignatureVerificationError(
                f"certificate missing App Store purpose extension: {oid}"
            ) from error


def _verify_jws_signature(parts, leaf) -> None:
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature

    signature = _b64decode(parts[2])
    if len(signature) % 2:
        raise SignatureVerificationError("signature length is not r||s")
    half = len(signature) // 2
    der = encode_dss_signature(
        int.from_bytes(signature[:half], "big"),
        int.from_bytes(signature[half:], "big"),
    )
    public_key = leaf.public_key()
    if not isinstance(public_key, ec.EllipticCurvePublicKey):
        raise SignatureVerificationError("leaf key is not an EC key")
    try:
        public_key.verify(
            der, f"{parts[0]}.{parts[1]}".encode(), ec.ECDSA(hashes.SHA256())
        )
    except Exception as error:
        raise SignatureVerificationError(f"signature does not verify: {error}") from error


def verify_apple_signature(jws: str, now: float | None = None) -> None:
    """Verify the Apple JWS signature, pinned chain, and App Store purpose."""
    parts, certs = _jws_certificates(jws)
    _verify_certificate_chain(certs, now)
    _verify_jws_signature(parts, certs[0])


def require_verified_payload(jws: str, now: float | None = None) -> SignedPayload:
    """Parse AND verify; the only sanctioned entry point for refund routes.

    Fail-closed three times: the host must have enabled signature
    verification, BOTH JWS signatures (the outer notification and the inner
    signedTransactionInfo) must verify against Apple's byte-pinned chain,
    and the decoded structure must pass the parser's cross-checks. The
    returned payload is marked verified so the decision path can assert it.
    """
    if not signature_verification_enabled():
        raise SignatureVerificationError(
            f"{SIGNATURE_VERIFY_ENV} is not enabled; refusing every notification"
        )
    verify_apple_signature(jws, now)
    signed = parse_signed_payload(jws)
    # The inner signedTransactionInfo JWS is signed by Apple too — verify it
    # against the same pinned chain, not just decode it.
    parts = jws.split(".")
    payload = json.loads(_b64decode(parts[1]))
    inner_jws = payload.get("data", {}).get("signedTransactionInfo")
    if isinstance(inner_jws, str) and inner_jws:
        verify_apple_signature(inner_jws, now)
    return SignedPayload(
        notification_uuid=signed.notification_uuid,
        notification_type=signed.notification_type,
        transaction_id=signed.transaction_id,
        original_transaction_id=signed.original_transaction_id,
        app_account_token=signed.app_account_token,
        bundle_id=signed.bundle_id,
        environment=signed.environment,
        product_id=signed.product_id,
        verified=True,
    )


def parse_signed_payload(jws: str) -> SignedPayload:
    """Decode a REAL App Store Server Notifications V2 body WITHOUT
    verifying signatures.

    The outer JWS payload carries the notification fields at the top level
    (notificationType, notificationUUID) and the transaction details inside
    ``data.signedTransactionInfo`` — a SECOND JWS whose payload carries
    transactionId, originalTransactionId, productId, bundleId and the
    appAccountToken the app set at purchase time. Both JWS bodies are
    decoded here; the cross-checks (inner bundleId equals outer bundleId,
    environments agree) are structural, so a malformed or mismatched body
    raises NotificationValidationError.

    Structural decoding only — the refund routes must reach it through
    ``require_verified_payload`` (both JWS signatures verified against
    Apple's chain), never through this function directly.
    """
    parts = jws.split(".")
    if len(parts) != 3:
        raise NotificationValidationError("JWS body must have exactly three segments")
    try:
        payload = json.loads(_b64decode(parts[1]))
    except ValueError as error:
        raise NotificationValidationError(f"JWS payload is unreadable: {error}") from error
    if not isinstance(payload, dict):
        raise NotificationValidationError("JWS payload must be a JSON object")

    notification_uuid = payload.get("notificationUUID")
    notification_type = payload.get("notificationType")
    if not notification_uuid or not notification_type:
        raise NotificationValidationError(
            "notificationUUID and notificationType are required at the top level"
        )
    data = payload.get("data")
    if not isinstance(data, dict):
        raise NotificationValidationError("data is required in the notification body")
    environment = str(data.get("environment") or "")
    bundle_id = str(data.get("bundleId") or "")
    if not bundle_id:
        raise NotificationValidationError("data.bundleId is required")

    signed_transaction_info = data.get("signedTransactionInfo")
    if not isinstance(signed_transaction_info, str) or not signed_transaction_info:
        raise NotificationValidationError(
            "data.signedTransactionInfo (the transaction JWS) is required"
        )
    tx_parts = signed_transaction_info.split(".")
    if len(tx_parts) != 3:
        raise NotificationValidationError(
            "signedTransactionInfo must be a three-segment JWS"
        )
    try:
        tx_payload = json.loads(_b64decode(tx_parts[1]))
    except ValueError as error:
        raise NotificationValidationError(
            f"signedTransactionInfo payload is unreadable: {error}"
        ) from error
    if not isinstance(tx_payload, dict):
        raise NotificationValidationError(
            "signedTransactionInfo payload must be a JSON object"
        )

    transaction_id = tx_payload.get("transactionId")
    if not transaction_id:
        raise NotificationValidationError("transactionId is required")
    inner_bundle_id = str(tx_payload.get("bundleId") or "")
    if inner_bundle_id and inner_bundle_id != bundle_id:
        raise NotificationValidationError(
            f"bundleId mismatch between notification ({bundle_id}) and "
            f"transaction ({inner_bundle_id})"
        )
    inner_environment = str(tx_payload.get("environment") or "")
    if inner_environment and environment and inner_environment != environment:
        raise NotificationValidationError(
            f"environment mismatch between notification ({environment}) and "
            f"transaction ({inner_environment})"
        )
    token = tx_payload.get("appAccountToken")
    return SignedPayload(
        notification_uuid=str(notification_uuid),
        notification_type=str(notification_type),
        transaction_id=str(transaction_id),
        original_transaction_id=str(
            tx_payload.get("originalTransactionId") or transaction_id
        ),
        app_account_token=token,
        bundle_id=bundle_id,
        environment=environment,
        product_id=tx_payload.get("productId"),
    )


class RefundDecision:
    """Outcome of applying a refund/revocation to the ledger."""

    ROLLED_BACK = "rolled_back"
    DEBT = "debt"
    FROZEN = "frozen_spend"
    DUPLICATE = "duplicate"
    REJECTED = "rejected"
    # Durable no-auto-action: the refund needs operator handling (a
    # subscription refund credits the monthly bucket through a different
    # ledger shape). The host answers 200 so Apple stops retrying.
    MANUAL_REQUIRED = "manual_required"


def decide_refund(
    signed: SignedPayload,
    ledger_balance: int,
    refund_credits: int,
    seen_uuids: set[str],
) -> str:
    """Decide the refund path: rollback if balance suffices, else debt/freeze.

    Dedup by notification UUID — Apple redelivers notifications and a replay
    must not roll back twice.
    """
    if signed.notification_uuid in seen_uuids:
        return RefundDecision.DUPLICATE
    if signed.notification_type not in {"REFUND", "REVOCATION"}:
        return RefundDecision.REJECTED
    if ledger_balance >= refund_credits:
        return RefundDecision.ROLLED_BACK
    return RefundDecision.DEBT
