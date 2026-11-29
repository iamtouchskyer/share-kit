"""Model pricing cache with DB and Redis support.

This module provides:
- Async function to fetch pricing from database
- Redis caching for persistence across instances
- In-memory cache for fast sync access
- Automatic fallback to hardcoded defaults

Usage:
    # On service startup (optional, improves first-request latency)
    await pricing_cache.refresh()

    # Get pricing (sync, uses cache)
    input_price, output_price = pricing_cache.get("gpt-4o")
"""

from __future__ import annotations

import asyncio
import json
import time
from decimal import Decimal

from billing_kit._log import logger
from billing_kit.config import BillingDefaults
from billing_kit.runtime import get_cache, get_db

# Redis cache key and TTL
PRICING_CACHE_KEY = "billing:model_pricing:all"
PRICING_CACHE_TTL = BillingDefaults.CACHE_TTL_SECONDS  # 5 minutes


class PricingCache:
    """In-memory cache for model pricing with DB/Redis backing."""

    def __init__(self) -> None:
        self._cache: dict[str, tuple[Decimal, Decimal]] = {}
        self._loaded: bool = False
        self._empty_table_logged: bool = False
        self._last_refresh_attempt: float = 0.0
        self._refresh_cooldown: float = 300.0  # 5 min between retries on empty table

    async def refresh(self) -> bool:
        """Fetch all model pricing from DB and update caches.

        Returns:
            True if cache was updated, False if fetch failed
        """
        self._last_refresh_attempt = time.monotonic()
        try:
            client = await get_db()

            result = (
                await client.from_("model_pricing")
                .select("model_pattern, input_price_per_million, output_price_per_million")
                .eq("is_active", True)
                .execute()
            )

            if not result.data:
                if not self._empty_table_logged:
                    logger.info("PricingCache: model_pricing table is empty, using fallback pricing")
                    self._empty_table_logged = True
                else:
                    logger.debug("PricingCache: model_pricing table still empty")
                return False

            # Build pricing dict
            pricing_dict: dict[str, tuple[str, str]] = {}
            for row in result.data:
                pattern = row["model_pattern"]
                input_price = str(row["input_price_per_million"])
                output_price = str(row["output_price_per_million"])
                pricing_dict[pattern] = (input_price, output_price)

            # Update Redis cache
            try:
                cache = await get_cache()
                if cache is not None:
                    await cache.set(
                        PRICING_CACHE_KEY,
                        json.dumps(pricing_dict),
                        ex=PRICING_CACHE_TTL,
                    )
            except Exception as e:
                logger.warning("PricingCache: Redis set failed", error=str(e))

            # Update in-memory cache
            self._cache = {k: (Decimal(v[0]), Decimal(v[1])) for k, v in pricing_dict.items()}
            self._loaded = True

            logger.info("PricingCache: cache refreshed", model_count=len(self._cache))
            return True

        except Exception as e:
            logger.error("PricingCache: refresh failed", error=str(e))
            return False

    async def _load_from_redis(self) -> bool:
        """Try to load pricing from Redis into memory cache."""
        try:
            cache = await get_cache()
            if cache is None:
                return False
            cached = await cache.get(PRICING_CACHE_KEY)
            if cached:
                pricing_dict = json.loads(cached)
                self._cache = {k: (Decimal(v[0]), Decimal(v[1])) for k, v in pricing_dict.items()}
                self._loaded = True
                logger.debug("PricingCache: loaded from Redis", model_count=len(self._cache))
                return True
        except Exception as e:
            logger.warning("PricingCache: Redis load failed", error=str(e))
        return False

    @staticmethod
    def _normalize_model(model: str) -> str:
        """Normalize model name for lookup."""
        model_lower = model.lower()
        for prefix in ["openai/", "anthropic/", "azure/", "openrouter/"]:
            if model_lower.startswith(prefix):
                return model_lower[len(prefix) :]
        return model_lower

    def get(self, model: str) -> tuple[Decimal, Decimal] | None:
        """Get pricing from in-memory cache (sync).

        Args:
            model: Model identifier

        Returns:
            Tuple of (input_price, output_price) or None if not cached
        """
        if not self._cache:
            return None

        model_lower = self._normalize_model(model)

        # Try exact match
        if model_lower in self._cache:
            return self._cache[model_lower]

        # Try partial match
        for pattern, pricing in self._cache.items():
            if pattern != "default" and pattern in model_lower:
                return pricing

        # Return default if exists
        if "default" in self._cache:
            return self._cache["default"]

        return None

    async def get_async(self, model: str) -> tuple[Decimal, Decimal] | None:
        """Get pricing with async cache loading.

        Args:
            model: Model identifier

        Returns:
            Tuple of (input_price, output_price) or None if not available
        """
        # Check memory cache first
        result = self.get(model)
        if result is not None:
            return result

        # Try loading from Redis
        if not self._loaded:
            if await self._load_from_redis():
                result = self.get(model)
                if result is not None:
                    return result

        # Refresh from DB
        if not self._loaded:
            await self.refresh()
            return self.get(model)

        return None

    def ensure_loaded(self) -> None:
        """Schedule async cache refresh if not loaded (fire-and-forget).

        Uses a cooldown to avoid spamming DB when table is empty.
        """
        if not self._loaded:
            now = time.monotonic()
            if now - self._last_refresh_attempt < self._refresh_cooldown:
                return  # Still in cooldown, skip
            self._last_refresh_attempt = now
            try:
                loop = asyncio.get_running_loop()
                loop.create_task(self.refresh())
            except RuntimeError:
                pass  # No running event loop, skip

    @property
    def is_loaded(self) -> bool:
        """Check if cache is loaded."""
        return self._loaded


# Singleton instance
pricing_cache = PricingCache()


# Convenience functions for backwards compatibility
def get_model_pricing(model: str) -> tuple[Decimal, Decimal] | None:
    """Get pricing from cache (sync)."""
    return pricing_cache.get(model)


def ensure_cache_loaded() -> None:
    """Ensure cache is loaded (fire-and-forget)."""
    pricing_cache.ensure_loaded()


async def refresh_pricing_cache() -> bool:
    """Refresh pricing cache from DB."""
    return await pricing_cache.refresh()
