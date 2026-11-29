"""Redis client helper for billing locks.

Returns the kit's configured cache client, or None when no cache is
configured (lock fast-paths then degrade to DB-only).
"""

from __future__ import annotations

from billing_kit.runtime import get_cache


async def get_redis_client():
    """Get cache client for locking fast-paths (None when unconfigured)."""
    try:
        return await get_cache()
    except Exception:
        return None
