"""Lock helper for webhook event processing."""

from __future__ import annotations

import uuid
from datetime import UTC, datetime

from billing_kit._log import logger
from billing_kit.runtime import get_db
from billing_kit.utils.locks.redis_client import get_redis_client
from billing_kit.utils.locks.webhook_event_handlers import (
    handle_existing_event,
    insert_new_event,
)


class WebhookLock:
    """Lock helper for webhook event processing.

    Uses a two-tier approach for performance:
    1. Redis fast-path: Quick check if event is already completed (milliseconds)
    2. Database: Authoritative state for processing/failed events

    Redis cache TTL is 2 hours, matching Stripe's event retention.
    """

    # Redis cache key prefix and TTL
    _REDIS_KEY_PREFIX = "webhook_event:"
    _REDIS_TTL_SECONDS = 7200  # 2 hours

    @classmethod
    async def check_and_mark_processing(
        cls,
        event_id: str,
        event_type: str,
        payload: dict | None = None,
    ) -> tuple[bool, str | None, str | None]:
        """Check and mark webhook as processing.

        Returns:
            Tuple of (can_process, reason_if_not, claim_id)
        """
        fast_path_hit = await cls._check_redis_fast_path(event_id)
        if fast_path_hit:
            return False, "already_completed", None

        return await cls._check_and_mark_in_db(event_id, event_type, payload)

    @classmethod
    async def _check_redis_fast_path(cls, event_id: str) -> bool:
        """Check Redis cache for completed events."""
        redis = await get_redis_client()
        if not redis:
            return False
        try:
            cache_key = f"{cls._REDIS_KEY_PREFIX}{event_id}"
            cached = await redis.get(cache_key)
            if cached == "completed":
                logger.debug(
                    "WebhookLock: fast-path cache hit (completed)",
                    event_id=event_id,
                )
                return True
        except Exception as e:
            logger.warning(
                "WebhookLock: Redis check failed, falling back to DB",
                event_id=event_id,
                error=str(e),
            )
        return False

    @classmethod
    async def _check_and_mark_in_db(
        cls,
        event_id: str,
        event_type: str,
        payload: dict | None,
    ) -> tuple[bool, str | None, str | None]:
        """Authoritative DB check and mark processing."""
        client = await get_db()
        holder_id = str(uuid.uuid4())

        try:
            existing = (
                await client.from_("webhook_events")
                .select("id, status, holder_id, processed_at, processing_started_at, retry_count")
                .eq("event_id", event_id)
                .execute()
            )

            if existing.data:
                claimed, reason = await handle_existing_event(
                    client, existing.data[0], event_id, holder_id
                )
            else:
                claimed, reason = await insert_new_event(
                    client, event_id, event_type, holder_id, payload
                )
            return claimed, reason, holder_id if claimed else None

        except Exception as e:
            # DB errors must propagate so the route answers 500 and Stripe
            # retries. Swallowing here would ack the event as "duplicate" and
            # silently drop it on every database outage.
            logger.error(
                "WebhookLock: check error",
                event_id=event_id,
                error=str(e),
            )
            raise

    @classmethod
    async def mark_completed(cls, event_id: str, claim_id: str) -> None:
        """Mark webhook as completed. Caches in Redis for fast-path."""
        client = await get_db()
        query = (
            client.from_("webhook_events")
            .update(
                {
                    "status": "completed",
                    "processed_at": datetime.now(UTC).isoformat(),
                }
            )
            .eq("event_id", event_id)
            .eq("holder_id", claim_id)
        )
        result = await query.execute()
        if not result.data:
            raise RuntimeError("webhook processing claim was lost before completion")

        await cls._cache_completed_in_redis(event_id)

        logger.debug(
            "WebhookLock: marked completed",
            event_id=event_id,
            holder_id=claim_id,
        )

    @classmethod
    async def _cache_completed_in_redis(cls, event_id: str) -> None:
        """Write completed status to Redis cache."""
        redis = await get_redis_client()
        if not redis:
            return
        try:
            cache_key = f"{cls._REDIS_KEY_PREFIX}{event_id}"
            await redis.setex(cache_key, cls._REDIS_TTL_SECONDS, "completed")
        except Exception as e:
            logger.warning(
                "WebhookLock: Redis cache write failed",
                event_id=event_id,
                error=str(e),
            )

    @classmethod
    async def mark_failed(cls, event_id: str, claim_id: str, error_message: str) -> None:
        """Mark webhook as failed."""
        client = await get_db()
        safe_message = str(error_message)[:2000]

        query = (
            client.from_("webhook_events")
            .update(
                {
                    "status": "failed",
                    "error_message": safe_message,
                    "processed_at": datetime.now(UTC).isoformat(),
                }
            )
            .eq("event_id", event_id)
            .eq("holder_id", claim_id)
        )
        await query.execute()

        logger.warning(
            "WebhookLock: marked failed",
            event_id=event_id,
            holder_id=claim_id,
            error=safe_message[:100],
        )
