"""billing-kit: shared billing engine for Suri projects.

The kit owns the credit ledger, pricing, and payment-provider integrations.
Host apps inject their DB/cache clients and register their own tiers.

Usage:
    from billing_kit import configure_runtime, register_tiers, credit_manager
"""

from billing_kit.config import (
    BillingDefaults,
    TierConfig,
    TierDailyConfig,
    get_all_tiers,
    get_tier_by_name,
    get_tier_by_price_id,
    load_tiers,
    load_tiers_from_db,
    load_tiers_from_env,
    register_tiers,
)
from billing_kit.runtime import configure, get_cache, get_db, reset


def configure_runtime(
    db_factory=None,
    cache_client=None,
) -> None:
    """Configure host runtime dependencies (db client factory + cache)."""
    configure(db_factory=db_factory, cache_client=cache_client)


__all__ = [
    "BillingDefaults",
    "TierConfig",
    "TierDailyConfig",
    "configure_runtime",
    "register_tiers",
    "load_tiers",
    "load_tiers_from_env",
    "load_tiers_from_db",
    "get_all_tiers",
    "get_tier_by_name",
    "get_tier_by_price_id",
    "get_db",
    "get_cache",
    "reset",
]
