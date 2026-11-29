"""Webhook event status handlers for database operations.

These functions handle the various statuses a webhook event can be in:
pending, processing (stuck), failed, or new (not yet in DB).
"""

from __future__ import annotations

from datetime import UTC, datetime, timedelta

from billing_kit._log import logger
from billing_kit.config import BillingDefaults


async def handle_existing_event(
    client,
    event: dict,
    event_id: str,
    holder_id: str,
) -> tuple[bool, str | None]:
    """Handle an existing webhook event based on its status."""
    status = event["status"]

    if status == "completed":
        logger.debug("WebhookLock: event already completed", event_id=event_id)
        return False, "already_completed"

    if status == "pending":
        return await _claim_pending(client, event, event_id, holder_id)

    if status == "processing":
        return await _claim_stuck(client, event, event_id, holder_id)

    if status == "failed":
        return await _retry_failed(client, event, event_id, holder_id)

    return True, None


async def _claim_pending(
    client, event: dict, event_id: str, holder_id: str
) -> tuple[bool, str | None]:
    """Atomically claim a pending event."""
    update_result = await (
        client.from_("webhook_events")
        .update(
            {
                "status": "processing",
                "holder_id": holder_id,
                "processing_started_at": datetime.now(UTC).isoformat(),
            }
        )
        .eq("id", event["id"])
        .eq("status", "pending")  # Atomic guard
        .execute()
    )

    if update_result.data:
        return True, None

    logger.debug("WebhookLock: lost race for pending event", event_id=event_id)
    return False, "in_progress"


async def _claim_stuck(
    client, event: dict, event_id: str, holder_id: str
) -> tuple[bool, str | None]:
    """Take over a stuck processing event (older than timeout)."""
    processing_started = event.get("processing_started_at")
    if not processing_started:
        return False, "in_progress"

    started_at = datetime.fromisoformat(processing_started.replace("Z", "+00:00"))
    timeout = datetime.now(UTC) - timedelta(minutes=BillingDefaults.WEBHOOK_STUCK_TIMEOUT_MINUTES)
    if started_at >= timeout:
        return False, "in_progress"

    old_holder_id = event.get("holder_id")
    update_result = await (
        client.from_("webhook_events")
        .update(
            {
                "status": "processing",
                "holder_id": holder_id,
                "processing_started_at": datetime.now(UTC).isoformat(),
                "retry_count": event.get("retry_count", 0) + 1,
            }
        )
        .eq("id", event["id"])
        .eq("holder_id", old_holder_id)  # Atomic condition
        .eq("status", "processing")
        .execute()
    )

    if update_result.data:
        logger.info(
            "WebhookLock: took over stuck event",
            event_id=event_id,
            holder_id=holder_id,
        )
        return True, None

    logger.debug(
        "WebhookLock: lost race for stuck event takeover",
        event_id=event_id,
    )
    return False, "in_progress"


async def _retry_failed(
    client, event: dict, event_id: str, holder_id: str
) -> tuple[bool, str | None]:
    """Retry a failed event; Stripe controls the delivery backoff."""
    retry_count = event.get("retry_count", 0)
    update_result = await (
        client.from_("webhook_events")
        .update(
            {
                "status": "processing",
                "holder_id": holder_id,
                "processing_started_at": datetime.now(UTC).isoformat(),
                "retry_count": retry_count + 1,
            }
        )
        .eq("id", event["id"])
        .eq("status", "failed")  # Atomic condition
        .execute()
    )

    if update_result.data:
        return True, None

    logger.debug(
        "WebhookLock: lost race for failed event retry",
        event_id=event_id,
    )
    return False, "in_progress"


async def insert_new_event(
    client,
    event_id: str,
    event_type: str,
    holder_id: str,
    payload: dict | None,
) -> tuple[bool, str | None]:
    """Insert a new webhook event record."""
    try:
        await (
            client.from_("webhook_events")
            .insert(
                {
                    "event_id": event_id,
                    "event_type": event_type,
                    "status": "processing",
                    "holder_id": holder_id,
                    "processing_started_at": datetime.now(UTC).isoformat(),
                    "payload": payload,
                }
            )
            .execute()
        )

        logger.debug(
            "WebhookLock: started processing new event",
            event_id=event_id,
            holder_id=holder_id,
        )
        return True, None

    except Exception as e:
        return _handle_insert_race(event_id, e)


def _handle_insert_race(event_id: str, error: Exception) -> tuple[bool, str | None]:
    """Handle duplicate key error from concurrent insert."""
    error_str = str(error).lower()
    is_duplicate = any(
        pattern in error_str
        for pattern in [
            "duplicate key",
            "unique violation",
            "23505",
            "unique_violation",
            "already exists",
        ]
    )
    if is_duplicate:
        logger.debug(
            "WebhookLock: lost race to another worker",
            event_id=event_id,
        )
        return False, "in_progress"
    raise error
