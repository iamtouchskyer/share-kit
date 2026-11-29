"""Idempotency key generation for billing operations.

This module provides functions to generate globally unique idempotency keys
that include account_id to ensure uniqueness across accounts.
"""

from __future__ import annotations

import hashlib
from datetime import UTC, date, datetime

from billing_kit.config import BillingDefaults


def make_credit_idempotency_key(
    account_id: str,
    operation: str,
    *args,
    time_bucket_minutes: int | None = None,
    sequence: str | None = None,
) -> str:
    """Generate a globally unique idempotency key.

    The key includes account_id to ensure uniqueness across accounts.
    Uses SHA256 hash truncated to 40 characters.

    Args:
        account_id: Account ID (required, included in key)
        operation: Operation type (e.g., "add_credits", "use_credits")
        *args: Additional arguments to include in the key
        time_bucket_minutes: Time bucket in minutes (default from config)
        sequence: Optional per-request unique token (e.g., Stripe event_id)

    Returns:
        40-character hex string (SHA256 hash truncated)

    Raises:
        ValueError: If account_id or operation are empty/invalid
    """
    # Validate required inputs
    if not account_id or not isinstance(account_id, str):
        raise ValueError("account_id must be a non-empty string")
    if not operation or not isinstance(operation, str):
        raise ValueError("operation must be a non-empty string")

    # Filter out None and convert all args to strings
    filtered_args = [str(arg) if arg is not None else "" for arg in args]

    # If sequence (e.g., stripe_event_id) is provided, use it as the unique identifier
    # and skip time bucket to avoid boundary issues where retries at bucket edges
    # would generate different keys (e.g., retry at 09:59:59 vs 10:00:01)
    if sequence:
        components = [
            account_id.strip(),
            operation.strip(),
            *filtered_args,
            str(sequence),
        ]
    else:
        # No sequence provided, use time bucket as fallback
        if time_bucket_minutes is None:
            time_bucket_minutes = BillingDefaults.IDEMPOTENCY_TIME_BUCKET_MINUTES
        timestamp_bucket = int(datetime.now(UTC).timestamp() // (time_bucket_minutes * 60))
        components = [
            account_id.strip(),
            operation.strip(),
            *filtered_args,
            str(timestamp_bucket),
        ]

    base = "_".join(components)
    return hashlib.sha256(base.encode()).hexdigest()[: BillingDefaults.IDEMPOTENCY_KEY_LENGTH]


def make_webhook_idempotency_key(event_id: str) -> str:
    """Generate idempotency key for webhook events.

    For webhooks, the event_id from Stripe is already globally unique,
    so we just use it directly.

    Args:
        event_id: Stripe event ID

    Returns:
        The event_id as-is (already globally unique)

    Raises:
        ValueError: If event_id is empty/invalid
    """
    if not event_id or not isinstance(event_id, str):
        raise ValueError("event_id must be a non-empty string")
    return event_id.strip()


def make_daily_expiry_key(account_id: str, cycle_start: date | str) -> str:
    """Stable idempotency key for one account's rolling seven-day expiry."""
    if not account_id or not isinstance(account_id, str):
        raise ValueError("account_id must be a non-empty string")
    cycle = cycle_start.isoformat() if isinstance(cycle_start, date) else str(cycle_start)
    if not cycle:
        raise ValueError("cycle_start must be a non-empty string")
    return f"daily_expire:{account_id.strip()}:{cycle}"


def make_provider_subscription_key(
    provider: str,
    original_transaction_id: str,
    transaction_id: str,
) -> str:
    """Stable key for one provider subscription transaction."""
    if not provider or not isinstance(provider, str):
        raise ValueError("provider must be a non-empty string")
    if not original_transaction_id or not isinstance(original_transaction_id, str):
        raise ValueError("original_transaction_id must be a non-empty string")
    if not transaction_id or not isinstance(transaction_id, str):
        raise ValueError("transaction_id must be a non-empty string")
    return (
        f"{provider.strip()}_subscription:"
        f"{original_transaction_id.strip()}:{transaction_id.strip()}"
    )


def make_renewal_idempotency_key(
    account_id: str,
    period_start: int,
) -> str:
    """Generate idempotency key for renewal operations.

    Args:
        account_id: Account ID
        period_start: Unix timestamp of period start

    Returns:
        40-character hex string

    Raises:
        ValueError: If account_id is empty/invalid or period_start is invalid
    """
    if not account_id or not isinstance(account_id, str):
        raise ValueError("account_id must be a non-empty string")
    if not isinstance(period_start, int) or period_start < 0:
        raise ValueError("period_start must be a non-negative integer")

    components = [
        account_id.strip(),
        "renewal",
        str(period_start),
    ]

    base = "_".join(components)
    return hashlib.sha256(base.encode()).hexdigest()[: BillingDefaults.IDEMPOTENCY_KEY_LENGTH]
