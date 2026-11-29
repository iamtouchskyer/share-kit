"""Usage event to credit deduction synchronization.

This module provides functionality to process usage_events and deduct
credits accordingly. It handles:
- Reading unprocessed LLM usage events
- Calculating costs based on token usage
- Deducting credits from user accounts
- Marking events as processed

The sync can be triggered:
1. Periodically via a background task
2. After an agent run completes
3. Manually for reconciliation
"""

from __future__ import annotations

import math
from datetime import UTC, datetime, timedelta
from decimal import Decimal

from billing_kit._log import logger
from billing_kit.config import BillingDefaults
from billing_kit.credits.calculator import calculate_total_cost
from billing_kit.credits.manager import credit_manager
from billing_kit.runtime import get_db
from billing_kit.shared.cache_utils import invalidate_credit_cache


async def sync_usage_to_billing(
    account_id: str | None = None,
    thread_id: str | None = None,
    max_events: int = 100,
    lookback_hours: int = 24,
) -> dict:
    """Sync usage events to billing credits.

    This function:
    1. Fetches unprocessed LLM usage events from usage_events table
    2. Calculates cost for each event
    3. Deducts credits from the account
    4. Marks events as processed

    Args:
        account_id: Optional - filter by specific account
        thread_id: Optional - filter by specific thread
        max_events: Maximum events to process in one batch
        lookback_hours: How far back to look for events (default 24h)

    Returns:
        Dict with processing statistics
    """
    client = await get_db()

    stats = {
        "events_found": 0,
        "events_processed": 0,
        "events_failed": 0,
        "total_cost_deducted": Decimal("0"),
        "accounts_affected": set(),
    }

    # Calculate time range
    lookback_time = datetime.now(UTC) - timedelta(hours=lookback_hours)

    # Build query for unprocessed LLM events
    query = (
        client.from_("usage_events")
        .select(
            "id, account_id, thread_id, message_id, input_tokens, output_tokens, model, created_at"
        )
        .eq("event_type", "llm")
        .is_("billing_processed", "null")
        .gte("created_at", lookback_time.isoformat())
        .order("created_at", desc=False)
        .limit(max_events)
    )

    if account_id:
        query = query.eq("account_id", account_id)
    if thread_id:
        query = query.eq("thread_id", thread_id)

    result = await query.execute()

    if not result.data:
        logger.debug("UsageSync: no unprocessed events found")
        return stats

    events = result.data
    stats["events_found"] = len(events)

    logger.info(
        "UsageSync: processing events",
        count=len(events),
        account_filter=account_id,
        thread_filter=thread_id,
    )

    # Process each event
    for event in events:
        try:
            event_id = event["id"]
            event_account_id = event["account_id"]
            event_thread_id = event.get("thread_id")
            event_message_id = event.get("message_id")
            input_tokens = event.get("input_tokens", 0) or 0
            output_tokens = event.get("output_tokens", 0) or 0
            model = event.get("model", "unknown")

            # Skip if no tokens
            if input_tokens == 0 and output_tokens == 0:
                # Mark as processed with zero cost
                await _mark_event_processed(client, event_id, Decimal("0"))
                stats["events_processed"] += 1
                continue

            # Calculate cost in USD
            cost_usd = calculate_total_cost(
                prompt_tokens=input_tokens,
                completion_tokens=output_tokens,
                model=model,
            )

            # Convert USD to credits (1 USD = 100 credits)
            # Use ceiling to ensure we always deduct at least 1 credit for any usage
            credits_to_deduct = math.ceil(float(cost_usd) * BillingDefaults.CREDITS_PER_DOLLAR)

            if credits_to_deduct <= 0:
                # Mark as processed with zero cost
                await _mark_event_processed(client, event_id, Decimal("0"))
                stats["events_processed"] += 1
                continue

            # Deduct credits
            deduction_result = await credit_manager.use_credits(
                account_id=event_account_id,
                amount=credits_to_deduct,
                description=f"{model} usage (sync)",
                thread_id=event_thread_id,
                message_id=event_message_id,
            )

            if deduction_result.success:
                # Mark event as processed (store USD cost for reference)
                await _mark_event_processed(client, event_id, cost_usd)
                stats["events_processed"] += 1
                stats["total_cost_deducted"] += Decimal(credits_to_deduct)
                stats["accounts_affected"].add(event_account_id)

                # Invalidate cache
                await invalidate_credit_cache(event_account_id)

                logger.debug(
                    "UsageSync: event processed",
                    event_id=event_id,
                    account_id=event_account_id,
                    credits_deducted=credits_to_deduct,
                    cost_usd=float(cost_usd),
                )
            else:
                logger.warning(
                    "UsageSync: deduction failed",
                    event_id=event_id,
                    account_id=event_account_id,
                    error=deduction_result.error,
                )
                stats["events_failed"] += 1

        except Exception as e:
            logger.error(
                "UsageSync: event processing error",
                event_id=event.get("id"),
                error=str(e),
            )
            stats["events_failed"] += 1

    # Convert set to count for JSON serialization
    stats["accounts_affected"] = len(stats["accounts_affected"])
    stats["total_cost_deducted"] = float(stats["total_cost_deducted"])

    logger.info(
        "UsageSync: batch complete",
        processed=stats["events_processed"],
        failed=stats["events_failed"],
        total_cost=stats["total_cost_deducted"],
    )

    return stats


async def _mark_event_processed(client, event_id: str, cost: Decimal) -> None:
    """Mark a usage event as processed for billing."""
    await (
        client.from_("usage_events")
        .update(
            {
                "billing_processed": datetime.now(UTC).isoformat(),
                "billing_cost": str(cost),
            }
        )
        .eq("id", event_id)
        .execute()
    )


async def sync_thread_usage(thread_id: str, account_id: str) -> dict:
    """Sync all usage for a specific thread.

    This is typically called after an agent run completes.

    Args:
        thread_id: The thread ID to sync
        account_id: The account ID

    Returns:
        Dict with processing statistics
    """
    return await sync_usage_to_billing(
        account_id=account_id,
        thread_id=thread_id,
        max_events=1000,  # Higher limit for single thread
        lookback_hours=24,  # Extended window for reliability
    )
