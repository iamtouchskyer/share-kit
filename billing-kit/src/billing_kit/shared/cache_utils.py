"""Cache utilities for billing module."""

from __future__ import annotations

import json
from typing import Any, cast

from billing_kit._log import logger
from billing_kit.config import BillingDefaults
from billing_kit.runtime import get_cache


async def invalidate_credit_cache(account_id: str) -> None:
    """Invalidate all credit-related cache for an account.

    Called immediately after any credit operation to ensure
    subsequent reads get fresh data.

    Args:
        account_id: The account ID to invalidate cache for.
    """
    try:
        client = await get_cache()
        if client is None:
            return

        keys = [
            f"{BillingDefaults.CACHE_KEY_PREFIX}:balance:{account_id}",
            f"{BillingDefaults.CACHE_KEY_PREFIX}:summary:{account_id}",
            f"{BillingDefaults.CACHE_KEY_PREFIX}:state:{account_id}",
        ]

        await client.delete(*keys)

        logger.debug(
            "BillingCache: invalidated",
            account_id=account_id,
            keys_count=len(keys),
        )
    except Exception as e:
        # Cache invalidation failure is not critical
        logger.warning(
            "BillingCache: invalidation failed",
            account_id=account_id,
            error=str(e),
        )


async def get_cached_balance(account_id: str) -> dict[str, Any] | None:
    """Get cached balance for an account.

    Args:
        account_id: The account ID to get cached balance for.

    Returns:
        Cached balance dict or None if not cached.
    """
    try:
        client = await get_cache()
        if client is None:
            return None

        key = f"{BillingDefaults.CACHE_KEY_PREFIX}:balance:{account_id}"
        data = await client.get(key)
        if data:
            return cast("dict[str, Any]", json.loads(data))
        return None
    except Exception as e:
        logger.warning(
            "BillingCache: get failed",
            account_id=account_id,
            error=str(e),
        )
        return None


async def set_cached_balance(account_id: str, balance: dict) -> None:
    """Set cached balance for an account.

    Args:
        account_id: The account ID to cache balance for.
        balance: The balance dict to cache.
    """
    try:
        client = await get_cache()
        if client is None:
            return

        key = f"{BillingDefaults.CACHE_KEY_PREFIX}:balance:{account_id}"
        await client.setex(
            key,
            BillingDefaults.CACHE_TTL_SECONDS,
            json.dumps(balance),
        )
    except Exception as e:
        logger.warning(
            "BillingCache: set failed",
            account_id=account_id,
            error=str(e),
        )
