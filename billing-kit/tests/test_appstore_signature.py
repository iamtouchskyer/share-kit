"""Tests for Apple notification signature enforcement.

The refund routes must fail-closed twice: the deployment env flag must be on,
and the ES256 signature must verify against the Apple-terminated x5c chain.
An un-verified payload never reaches the refund decision.
"""

import base64
import datetime
import json

import pytest
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
from cryptography.hazmat.primitives.serialization import Encoding
from cryptography.x509 import (
    CertificateBuilder, Name, NameAttribute, ObjectIdentifier,
    UnrecognizedExtension, random_serial_number,
)
from cryptography.x509.oid import NameOID

from billing_kit.appstore_notifications import (
    SignatureVerificationError,
    require_verified_payload,
    signature_verification_enabled,
)


def _test_certificate(subject, issuer, public_key, signing_key, purpose=None):
    builder = (
        CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(public_key)
        .serial_number(random_serial_number())
        .not_valid_before(datetime.datetime.now(datetime.UTC) - datetime.timedelta(hours=1))
        .not_valid_after(datetime.datetime.now(datetime.UTC) + datetime.timedelta(days=365))
    )
    if purpose:
        builder = builder.add_extension(
            UnrecognizedExtension(ObjectIdentifier(purpose), b"\x05\x00"),
            critical=False,
        )
    return builder.sign(signing_key, hashes.SHA256())


def _make_chain(root_issuer_cn: str = "Apple Root CA - G3", *, leaf_oid=True, inter_oid=True):
    """Test leaf, intermediate, and root with optional App Store purposes."""
    root_key = ec.generate_private_key(ec.SECP256R1())
    root_name = Name([NameAttribute(NameOID.COMMON_NAME, root_issuer_cn)])
    root_cert = _test_certificate(root_name, root_name, root_key.public_key(), root_key)
    inter_key = ec.generate_private_key(ec.SECP256R1())
    inter_name = Name([NameAttribute(NameOID.COMMON_NAME, "App Store intermediate")])
    inter_cert = _test_certificate(
        inter_name, root_name, inter_key.public_key(), root_key,
        "1.2.840.113635.100.6.2.1" if inter_oid else None,
    )
    leaf_key = ec.generate_private_key(ec.SECP256R1())
    leaf_cert = _test_certificate(
        Name([NameAttribute(NameOID.COMMON_NAME, "leaf")]),
        inter_name, leaf_key.public_key(), inter_key,
        "1.2.840.113635.100.6.11.1" if leaf_oid else None,
    )
    return leaf_key, [leaf_cert, inter_cert, root_cert]


def _b64url(value: bytes) -> str:
    return base64.urlsafe_b64encode(value).decode().rstrip("=")


def _b64std(value: bytes) -> str:
    """Apple's x5c entries are standard base64 (with padding)."""
    return base64.b64encode(value).decode()


def make_transaction_jws(
    transaction: dict | None = None,
    key: ec.EllipticCurvePrivateKey | None = None,
    x5c: list | None = None,
) -> str:
    """Build the INNER signedTransactionInfo JWS.

    Real V2: Apple signs the inner JWS with the SAME certificate chain as
    the outer notification, so its header carries the same x5c. The key
    argument lets a test forge the inner with a DIFFERENT key to pin the
    both-signatures-verified rule.
    """
    body = transaction or {
        "transactionId": "555",
        "originalTransactionId": "444",
        "bundleId": "com.suri.posterit",
        "productId": "credits.300",
        "appAccountToken": "tok-1",
        "environment": "Sandbox",
        "type": "Consumable",
    }
    if key is None:
        key = _CURRENT_OUTER_KEY
    header = {"alg": "ES256", "x5c": x5c or []}
    signing_input = (
        _b64url(json.dumps(header).encode())
        + "."
        + _b64url(json.dumps(body).encode())
    )
    der = key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256()))
    raw_r, raw_s = decode_dss_signature(der)
    signature = raw_r.to_bytes(32, "big") + raw_s.to_bytes(32, "big")
    return signing_input + "." + _b64url(signature)


_CURRENT_OUTER_KEY = None


def make_v2_notification(
    leaf_key: ec.EllipticCurvePrivateKey,
    x5c: list,
    transaction: dict | None = None,
    notification_type: str = "REFUND",
    environment: str = "Sandbox",
    bundle_id: str = "com.suri.posterit",
) -> str:
    """Build the OUTER notification JWS with the REAL V2 structure: the
    notification fields at the top level, transaction details inside
    data.signedTransactionInfo (the inner transaction JWS)."""
    global _CURRENT_OUTER_KEY
    _CURRENT_OUTER_KEY = leaf_key
    tx_jws = make_transaction_jws(transaction, x5c=x5c)
    body = {
        "notificationType": notification_type,
        "subtype": "SUMMARY",
        "notificationUUID": "n-1",
        "data": {
            "bundleId": bundle_id,
            "environment": environment,
            "signedTransactionInfo": tx_jws,
            "status": 1,
        },
    }
    header = {"alg": "ES256", "x5c": x5c}
    signing_input = (
        _b64url(json.dumps(header).encode())
        + "."
        + _b64url(json.dumps(body).encode())
    )
    der = leaf_key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256()))
    raw_r, raw_s = decode_dss_signature(der)
    signature = raw_r.to_bytes(32, "big") + raw_s.to_bytes(32, "big")
    return signing_input + "." + _b64url(signature)


def make_jws(
    leaf_key: ec.EllipticCurvePrivateKey,
    x5c: list,
    payload: dict | None = None,
    forge_header: dict | None = None,
) -> str:
    """Build an outer notification JWS; defaults to the REAL V2 structure
    via make_v2_notification. The payload argument overrides the body for
    structural-failure tests (missing x5c, tampered body)."""
    if payload is None and forge_header is None:
        return make_v2_notification(leaf_key, x5c)
    body = payload or {
        "notificationType": "REFUND",
        "notificationUUID": "n-1",
        "data": {"bundleId": "com.suri.posterit", "environment": "Sandbox"},
    }
    header = forge_header if forge_header is not None else {"alg": "ES256", "x5c": x5c}
    signing_input = (
        _b64url(json.dumps(header).encode())
        + "."
        + _b64url(json.dumps(body).encode())
    )
    der = leaf_key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256()))
    from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

    raw_r, raw_s = decode_dss_signature(der)
    signature = raw_r.to_bytes(32, "big") + raw_s.to_bytes(32, "big")
    return signing_input + "." + _b64url(signature)


def test_verification_disabled_by_default(monkeypatch):
    monkeypatch.delenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", raising=False)
    assert signature_verification_enabled() is False


def test_require_verified_payload_refuses_when_flag_off(monkeypatch):
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "0")
    leaf_key, x5c = _make_chain()
    jws = make_jws(leaf_key, [_b64std(c.public_bytes(Encoding.DER)) for c in x5c])
    with pytest.raises(SignatureVerificationError):
        require_verified_payload(jws)


def test_require_verified_payload_accepts_well_signed_body(monkeypatch):
    """Positive path: chain verification (validity windows, chain
    signatures, leaf ES256 over the exact bytes) with the root pin as an
    injectable trust anchor — Apple's real root private key does not exist
    outside Apple, so the test root is pinned for this test only. The
    negative tests below run against the REAL pin unpatched."""
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    from cryptography.hazmat.primitives.serialization import Encoding

    leaf_key, x5c = _make_chain("Apple Root CA - G3")
    x5c_b64 = [_b64std(cert.public_bytes(Encoding.DER)) for cert in x5c]
    jws = make_jws(leaf_key, x5c_b64)

    import billing_kit.appstore_notifications as notifications

    test_root_der = x5c[-1].public_bytes(Encoding.DER)
    monkeypatch.setattr(
        notifications, "_pinned_apple_roots", lambda: {test_root_der}
    )
    signed = require_verified_payload(jws)
    assert signed.verified is True
    assert signed.notification_uuid == "n-1"
    assert signed.transaction_id == "555"


def test_forged_chain_is_rejected(monkeypatch):
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    from cryptography.hazmat.primitives.serialization import Encoding

    # Body signed by a leaf whose root is NOT Apple.
    leaf_key, x5c = _make_chain("Evil Root CA")
    x5c_b64 = [_b64std(cert.public_bytes(Encoding.DER)) for cert in x5c]
    jws = make_jws(leaf_key, x5c_b64)
    with pytest.raises(SignatureVerificationError):
        require_verified_payload(jws)


def test_missing_x5c_is_rejected(monkeypatch):
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    leaf_key, _ = _make_chain()
    jws = make_jws(leaf_key, [], forge_header={"alg": "ES256"})
    with pytest.raises(SignatureVerificationError):
        require_verified_payload(jws)


def test_tampered_body_is_rejected(monkeypatch):
    """Tamper: change the transaction id INSIDE the inner transaction JWS,
    keeping the outer signature segment — the verifier must reject because
    it verifies BOTH JWS signatures over their exact bytes."""
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    from cryptography.hazmat.primitives.serialization import Encoding

    leaf_key, x5c = _make_chain("Apple Root CA - G3")
    x5c_b64 = [_b64std(cert.public_bytes(Encoding.DER)) for cert in x5c]
    import billing_kit.appstore_notifications as notifications

    test_root_der = x5c[-1].public_bytes(Encoding.DER)
    monkeypatch.setattr(
        notifications, "_pinned_apple_roots", lambda: {test_root_der}
    )
    jws = make_v2_notification(leaf_key, x5c_b64)
    parts = jws.split(".")
    body = json.loads(base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4)))
    inner_jws = body["data"]["signedTransactionInfo"]
    inner_parts = inner_jws.split(".")
    tx = json.loads(
        base64.urlsafe_b64decode(inner_parts[1] + "=" * (-len(inner_parts[1]) % 4))
    )
    tx["transactionId"] = "999"
    forged_inner = inner_parts[0] + "." + _b64url(json.dumps(tx).encode()) + "." + inner_parts[2]
    body["data"]["signedTransactionInfo"] = forged_inner
    tampered = parts[0] + "." + _b64url(json.dumps(body).encode()) + "." + parts[2]
    with pytest.raises(SignatureVerificationError):
        require_verified_payload(tampered)


def test_forged_inner_transaction_rejected(monkeypatch):
    """The inner transaction JWS signed by a DIFFERENT key than the outer
    notification must be rejected — Apple signs both with the same chain,
    so both signatures must verify against it."""
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    from cryptography.hazmat.primitives.serialization import Encoding

    leaf_key, x5c = _make_chain("Apple Root CA - G3")
    x5c_b64 = [_b64std(cert.public_bytes(Encoding.DER)) for cert in x5c]
    import billing_kit.appstore_notifications as notifications

    test_root_der = x5c[-1].public_bytes(Encoding.DER)
    monkeypatch.setattr(
        notifications, "_pinned_apple_roots", lambda: {test_root_der}
    )
    attacker_key = ec.generate_private_key(ec.SECP256R1())
    forged_tx = make_transaction_jws(
        {
            "transactionId": "777",
            "originalTransactionId": "444",
            "bundleId": "com.suri.posterit",
            "productId": "credits.300",
            "appAccountToken": "tok-1",
            "environment": "Sandbox",
            "type": "Consumable",
        },
        key=attacker_key,
        x5c=x5c_b64,
    )
    global _CURRENT_OUTER_KEY
    _CURRENT_OUTER_KEY = leaf_key
    body = {
        "notificationType": "REFUND",
        "notificationUUID": "n-1",
        "data": {
            "bundleId": "com.suri.posterit",
            "environment": "Sandbox",
            "signedTransactionInfo": forged_tx,
        },
    }
    header = {"alg": "ES256", "x5c": x5c_b64}
    signing_input = _b64url(json.dumps(header).encode()) + "." + _b64url(json.dumps(body).encode())
    der = leaf_key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256()))
    raw_r, raw_s = decode_dss_signature(der)
    jws = signing_input + "." + _b64url(raw_r.to_bytes(32, "big") + raw_s.to_bytes(32, "big"))
    with pytest.raises(SignatureVerificationError):
        require_verified_payload(jws)


def _make_self_signed_apple_named():
    """A complete chain ending in a self-signed fake Apple G3 root."""
    return _make_chain("Apple Root CA - G3")


def test_self_signed_apple_named_rejected(monkeypatch):
    """RED PIN: the exact attack the issuer-substring check allowed.

    A self-signed certificate whose subject claims to be Apple's G3 root
    must fail the byte pin, not just the name check.
    """
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    attacker_key, x5c = _make_self_signed_apple_named()
    x5c_b64 = [_b64std(cert.public_bytes(Encoding.DER)) for cert in x5c]
    jws = make_jws(attacker_key, x5c_b64)
    with pytest.raises(SignatureVerificationError):
        require_verified_payload(jws)


def test_real_root_der_with_forged_intermediate_rejected(monkeypatch):
    """Byte pin alone is not a false pass: a chain ending in the real pinned
    root DER but carrying an attacker-signed intermediate fails on the
    chain-signature check."""
    monkeypatch.setenv("APPSTORE_NOTIFICATION_SIGNATURE_VERIFY", "1")
    leaf_key, x5c = _make_chain_ending_in_real_root_der()
    x5c_b64 = [_b64std(cert.public_bytes(Encoding.DER)) for cert in x5c]
    jws = make_jws(leaf_key, x5c_b64)
    with pytest.raises(SignatureVerificationError, match="chain signature"):
        require_verified_payload(jws)


def _make_chain_ending_in_real_root_der():
    """Leaf → attacker intermediate → REAL pinned Apple Root CA - G3 DER.

    The real root's private key is unknown (nobody has it), so the chain
    ends with the genuine root bytes but the intermediate's signature over
    the root's TBS cannot verify — exercising the chain-signature check
    past the byte pin.
    """
    from cryptography import x509
    from billing_kit import appstore_notifications as notifications

    root_der = base64.b64decode(notifications._APPLE_ROOT_G3_DER_B64)
    root_cert = x509.load_der_x509_certificate(root_der)
    assert root_cert.subject.rfc4514_string().endswith("Apple Root CA - G3")

    inter_key = ec.generate_private_key(ec.SECP256R1())
    now = datetime.datetime.now(datetime.UTC)
    inter_cert = (
        CertificateBuilder()
        .subject_name(Name([NameAttribute(NameOID.COMMON_NAME, "Apple WWDR (attacker)")]))
        .issuer_name(root_cert.subject)
        .public_key(inter_key.public_key())
        .serial_number(random_serial_number())
        .not_valid_before(now - datetime.timedelta(days=1))
        .not_valid_after(now + datetime.timedelta(days=30))
        .sign(inter_key, hashes.SHA256())
    )
    leaf_key = ec.generate_private_key(ec.SECP256R1())
    leaf_cert = (
        CertificateBuilder()
        .subject_name(Name([NameAttribute(NameOID.COMMON_NAME, "App Store notify leaf")]))
        .issuer_name(inter_cert.subject)
        .public_key(leaf_key.public_key())
        .serial_number(random_serial_number())
        .not_valid_before(now - datetime.timedelta(days=1))
        .not_valid_after(now + datetime.timedelta(days=30))
        .sign(inter_key, hashes.SHA256())
    )
    return leaf_key, [leaf_cert, inter_cert, root_cert]
