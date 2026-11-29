"""Apple signs notification certificate chains with SHA-384."""

import base64
import json
from datetime import datetime, timedelta, timezone

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
from cryptography.hazmat.primitives.serialization import Encoding
from cryptography.x509.oid import NameOID

from billing_kit import appstore_notifications as notifications
from billing_kit.appstore_notification_envelope import require_verified_envelope


def _b64(value: bytes) -> str:
    return base64.urlsafe_b64encode(value).decode().rstrip("=")


def _certificate(subject: str, issuer: str, public_key, signing_key, purpose=None):
    now = datetime.now(timezone.utc)
    builder = (
        x509.CertificateBuilder()
        .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, subject)]))
        .issuer_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, issuer)]))
        .public_key(public_key)
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - timedelta(days=1))
        .not_valid_after(now + timedelta(days=1))
    )
    if purpose:
        builder = builder.add_extension(
            x509.UnrecognizedExtension(x509.ObjectIdentifier(purpose), b"\x05\x00"),
            critical=False,
        )
    return builder.sign(signing_key, hashes.SHA384())


def _test_jws(leaf_key, certificates, algorithm="ES256") -> str:
    header = {"alg": algorithm, "x5c": [base64.b64encode(cert.public_bytes(Encoding.DER)).decode()
                                    for cert in certificates]}
    payload = {"notificationType": "TEST", "notificationUUID": "sha384-test",
               "data": {"bundleId": "com.example.test", "environment": "Sandbox"}}
    signing = _b64(json.dumps(header).encode()) + "." + _b64(json.dumps(payload).encode())
    signature = leaf_key.sign(signing.encode(), ec.ECDSA(hashes.SHA256()))
    r, s = decode_dss_signature(signature)
    return signing + "." + _b64(r.to_bytes(32, "big") + s.to_bytes(32, "big"))


def _chain(*, leaf_oid=True, inter_oid=True):
    root_key = ec.generate_private_key(ec.SECP384R1())
    inter_key = ec.generate_private_key(ec.SECP384R1())
    leaf_key = ec.generate_private_key(ec.SECP256R1())
    root = _certificate("root", "root", root_key.public_key(), root_key)
    intermediate = _certificate(
        "intermediate", "root", inter_key.public_key(), root_key,
        "1.2.840.113635.100.6.2.1" if inter_oid else None,
    )
    leaf = _certificate(
        "leaf", "intermediate", leaf_key.public_key(), inter_key,
        "1.2.840.113635.100.6.11.1" if leaf_oid else None,
    )
    return leaf_key, [leaf, intermediate, root]


def _trust_test_root(monkeypatch, certificates):
    root = certificates[-1]
    monkeypatch.setattr(notifications, "_pinned_apple_roots",
                        lambda: {root.public_bytes(Encoding.DER)})
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")


def test_sha384_certificate_chain_accepts_signed_test_notification(monkeypatch):
    leaf_key, certificates = _chain()
    _trust_test_root(monkeypatch, certificates)

    envelope = require_verified_envelope(_test_jws(leaf_key, certificates))

    assert envelope.notification_type == "TEST"
    assert envelope.bundle_id == "com.example.test"
    assert envelope.environment == "Sandbox"


@pytest.mark.parametrize(
    ("leaf_oid", "inter_oid", "missing_oid"),
    [
        (False, True, "1.2.840.113635.100.6.11.1"),
        (True, False, "1.2.840.113635.100.6.2.1"),
    ],
)
def test_trusted_chain_with_wrong_purpose_is_rejected(
    monkeypatch, leaf_oid, inter_oid, missing_oid
):
    leaf_key, certificates = _chain(leaf_oid=leaf_oid, inter_oid=inter_oid)
    _trust_test_root(monkeypatch, certificates)

    with pytest.raises(notifications.SignatureVerificationError, match=missing_oid):
        require_verified_envelope(_test_jws(leaf_key, certificates))


@pytest.mark.parametrize("extra_root", [False, True])
def test_wrong_chain_length_is_rejected(monkeypatch, extra_root):
    leaf_key, certificates = _chain()
    _trust_test_root(monkeypatch, certificates)
    wrong_length = (
        [*certificates, certificates[-1]]
        if extra_root else [certificates[0], certificates[-1]]
    )

    with pytest.raises(notifications.SignatureVerificationError, match="three certificates"):
        require_verified_envelope(_test_jws(leaf_key, wrong_length))


def test_non_es256_header_is_rejected(monkeypatch):
    leaf_key, certificates = _chain()
    _trust_test_root(monkeypatch, certificates)

    with pytest.raises(notifications.SignatureVerificationError, match="ES256"):
        require_verified_envelope(_test_jws(leaf_key, certificates, "HS256"))
