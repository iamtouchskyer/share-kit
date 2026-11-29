"""Tests for server-side appAccountToken issuance."""

import pytest

from billing_kit.appstore_tokens import (
    generate_token,
    require_token_for_account,
    token_matches,
)


def test_generate_token_is_uuid() -> None:
    import uuid

    token = generate_token()
    uuid.UUID(token)  # raises if not a valid UUID


def test_generate_tokens_are_unique() -> None:
    assert generate_token() != generate_token()


def test_require_token_raises_when_missing() -> None:
    with pytest.raises(KeyError):
        require_token_for_account({}, "acct-1")


def test_require_token_returns_persisted_token() -> None:
    tokens = {"acct-1": "tok-1"}
    assert require_token_for_account(tokens, "acct-1") == "tok-1"


def test_nil_token_is_rejected() -> None:
    tokens = {"acct-1": "tok-1"}
    assert token_matches(None, "acct-1", tokens) is False


def test_token_bound_to_other_account_is_rejected() -> None:
    tokens = {"acct-1": "tok-1", "acct-2": "tok-2"}
    assert token_matches("tok-2", "acct-1", tokens) is False
    assert token_matches("tok-1", "acct-1", tokens) is True


def test_no_client_side_generation() -> None:
    """Greps the billing-kit source: tokens are only generated server-side.

    The iOS client must fetch the token from the server; it must never call
    UUID() to mint one.
    """
    from pathlib import Path

    ios_sources = Path(__file__).parents[1] / "ios" / "Sources"
    offenders: list[str] = []
    for source in ios_sources.rglob("*.swift"):
        text = source.read_text()
        for lineno, line in enumerate(text.splitlines(), 1):
            if "UUID()" in line:
                offenders.append(f"{source.name}:{lineno}: {line.strip()}")
    assert not offenders, f"client-side token generation found: {offenders}"
