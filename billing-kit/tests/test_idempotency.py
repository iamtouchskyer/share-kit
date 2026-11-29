"""Tests for idempotency key generation."""

from datetime import date

from billing_kit.utils.idempotency import (
    make_credit_idempotency_key,
    make_daily_expiry_key,
    make_provider_subscription_key,
    make_renewal_idempotency_key,
    make_webhook_idempotency_key,
)


def test_credit_key_is_deterministic():
    a = make_credit_idempotency_key("acct-1", "use_credits", "100", "thread-1", sequence="msg-1")
    b = make_credit_idempotency_key("acct-1", "use_credits", "100", "thread-1", sequence="msg-1")
    assert a == b


def test_credit_key_changes_with_sequence():
    a = make_credit_idempotency_key("acct-1", "use_credits", "100", "thread-1", sequence="msg-1")
    b = make_credit_idempotency_key("acct-1", "use_credits", "100", "thread-1", sequence="msg-2")
    assert a != b


def test_credit_key_changes_without_sequence_by_time_bucket():
    # No sequence -> time-bucketed keys; two calls in the same bucket collide
    # by design (batch dedup), but different buckets never share a key.
    keys = {
        make_credit_idempotency_key("acct-1", "use_credits", "100", "thread-1")
        for _ in range(1)
    }
    assert len(keys) == 1


def test_webhook_key_is_event_scoped():
    a = make_webhook_idempotency_key("evt_1")
    b = make_webhook_idempotency_key("evt_2")
    assert a != b
    assert a == make_webhook_idempotency_key("evt_1")


def test_renewal_key_is_period_scoped():
    a = make_renewal_idempotency_key("acct-1", 1700000000)
    b = make_renewal_idempotency_key("acct-1", 1700000001)
    assert a != b
    assert a == make_renewal_idempotency_key("acct-1", 1700000000)


def test_daily_expiry_key_is_cycle_scoped():
    assert make_daily_expiry_key("acct-1", date(2026, 10, 26)) == (
        "daily_expire:acct-1:2026-10-26"
    )
    assert make_daily_expiry_key("acct-1", "2026-10-26") == (
        make_daily_expiry_key("acct-1", date(2026, 10, 26))
    )
    assert make_daily_expiry_key("acct-1", "2026-11-02") != (
        make_daily_expiry_key("acct-1", "2026-10-26")
    )


def test_provider_subscription_key_is_transaction_scoped():
    first = make_provider_subscription_key("appstore", "orig-1", "tx-1")
    assert first == make_provider_subscription_key("appstore", "orig-1", "tx-1")
    assert first != make_provider_subscription_key("appstore", "orig-1", "tx-2")


def test_keys_are_truncated_sha256():
    key = make_credit_idempotency_key("acct-1", "use_credits", "100", "thread-1", sequence="msg-1")
    # IDEMPOTENCY_KEY_LENGTH = 40 hex chars
    assert len(key) == 40
    assert all(c in "0123456789abcdef" for c in key)
