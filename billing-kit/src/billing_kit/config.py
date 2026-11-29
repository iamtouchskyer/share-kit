"""Billing default configuration constants.

Single source of truth for all billing parameter defaults. Any changes to
default values should be made here, and all other modules should import
from this file.

Credit System:
    - 1 USD = 100 credits (integer-based)
    - All credit values are integers

Environment Variables for Stripe Price IDs:
    STRIPE_PRICE_PLUS_MONTHLY    - Plus tier monthly price ID
    STRIPE_PRICE_PLUS_YEARLY     - Plus tier yearly price ID
    STRIPE_PRICE_PRO_MONTHLY     - Pro tier monthly price ID
    STRIPE_PRICE_PRO_YEARLY      - Pro tier yearly price ID
    STRIPE_PRICE_ULTRA_MONTHLY   - Ultra tier monthly price ID
    STRIPE_PRICE_ULTRA_YEARLY    - Ultra tier yearly price ID

Host apps override TIERS at startup (see billing_kit.config.register_tiers)
when their product pricing differs from these defaults.
"""

from __future__ import annotations

import os
from dataclasses import dataclass
from decimal import Decimal

from billing_kit._log import logger


def _get_price_ids(tier: str) -> dict | None:
    """Load price IDs from environment variables for a tier."""
    tier_upper = tier.upper()
    monthly = os.getenv(f"STRIPE_PRICE_{tier_upper}_MONTHLY")
    yearly = os.getenv(f"STRIPE_PRICE_{tier_upper}_YEARLY")

    if monthly or yearly:
        return {"monthly": monthly, "yearly": yearly}
    return None


@dataclass
class TierDailyConfig:
    """Daily credit configuration for a tier."""

    amount: int  # Credits (integer)
    refresh_hour_utc: int = 0  # Hour in UTC when daily credits refresh


@dataclass
class TierConfig:
    """Configuration for a subscription tier."""

    name: str
    display_name: str
    monthly_credits: int  # Total monthly allocation (integer credits)
    daily_credits: int = 0  # Daily refresh amount (integer credits)
    daily_credit_config: dict | None = None
    features: dict | None = None
    price_ids: dict | None = None  # {"monthly": "price_xxx", "yearly": "price_yyy"}


class BillingDefaults:
    """Centralized billing parameter defaults.

    All default values for billing parameters should be defined here.

    Credit System:
        - 1 USD = 100 credits
        - All credit values are integers
    """

    # =========================================================================
    # Token Pricing (configurable via environment variables)
    # =========================================================================
    # Markup over provider cost (default 20%)
    TOKEN_PRICE_MULTIPLIER: float = float(os.getenv("TOKEN_PRICE_MULTIPLIER", "1.2"))

    # Cache pricing multipliers (relative to input pricing)
    CACHE_READ_MULTIPLIER: float = float(os.getenv("CACHE_READ_MULTIPLIER", "0.1"))
    CACHE_WRITE_MULTIPLIER: float = float(os.getenv("CACHE_WRITE_MULTIPLIER", "1.25"))

    # =========================================================================
    # Credit Thresholds
    # =========================================================================
    # Minimum credits required to start a run (1 credit = $0.01)
    MINIMUM_CREDITS_TO_RUN: int = int(os.getenv("BILLING_MINIMUM_CREDITS_TO_RUN", "1"))

    @classmethod
    def get_minimum_credits_to_run(cls) -> int:
        """Get minimum credits needed to start a run."""
        return cls.MINIMUM_CREDITS_TO_RUN

    # =========================================================================
    # Currency Conversion
    # =========================================================================
    CENTS_PER_DOLLAR: int = 100  # Stripe uses cents
    CREDITS_PER_DOLLAR: int = 100  # 1 USD = 100 credits

    # =========================================================================
    # Cache Settings
    # =========================================================================
    CACHE_TTL_SECONDS: int = 300  # 5 minutes
    CACHE_KEY_PREFIX: str = os.getenv("BILLING_CACHE_KEY_PREFIX", "billing")

    # =========================================================================
    # Idempotency Settings
    # =========================================================================
    IDEMPOTENCY_TIME_BUCKET_MINUTES: int = 5
    IDEMPOTENCY_KEY_LENGTH: int = 40  # SHA256 hash truncated

    # =========================================================================
    # Lock Settings
    # =========================================================================
    DISTRIBUTED_LOCK_TIMEOUT_SECONDS: int = 300
    LOCK_WAIT_TIMEOUT_SECONDS: int = 30
    LOCK_RETRY_DELAY_SECONDS: float = 0.5
    LOCK_MAX_RETRIES: int = 10

    # =========================================================================
    # Webhook Settings
    # =========================================================================
    WEBHOOK_STUCK_TIMEOUT_MINUTES: int = 5

    # =========================================================================
    # Daily Refresh Settings
    # =========================================================================
    DAILY_REFRESH_HOUR_UTC: int = 0  # Midnight UTC

    # =========================================================================
    # Default Tier
    # =========================================================================
    DEFAULT_TIER: str = "free"
    DEFAULT_PROVIDER: str = "stripe"

    # =========================================================================
    # Admin Limits
    # =========================================================================
    ADMIN_CREDIT_ADJUSTMENT_LIMIT: Decimal = Decimal("1000")
    ADMIN_REFUND_LIMIT: Decimal = Decimal("1000")

    # =========================================================================
    # Admin Authorization
    # =========================================================================
    @staticmethod
    def get_billing_admin_user_ids() -> set[str]:
        """Get set of user IDs authorized as billing admins.

        Configure via BILLING_ADMIN_USER_IDS environment variable.
        Format: comma-separated user IDs (e.g., "user1,user2,user3")
        """
        admin_ids = os.getenv("BILLING_ADMIN_USER_IDS", "")
        if not admin_ids:
            return set()
        return {uid.strip() for uid in admin_ids.split(",") if uid.strip()}


# =============================================================================
# Tier Definitions
# =============================================================================
# All credit values are integers (1 USD = 100 credits).
# Prices and credits should match Stripe product configuration.
# Host apps should replace these with their own tiers at startup.

TIERS: dict[str, TierConfig] = {
    "free": TierConfig(
        name="free",
        display_name="Free",
        monthly_credits=0,  # No monthly allocation
        daily_credits=200,  # $2 = 200 credits
        daily_credit_config={"amount": 200, "refresh_hour_utc": 0},
        features={
            "max_threads_per_day": 5,
            "model_access": ["gpt-4o-mini", "claude-3-haiku"],
        },
    ),
    "plus": TierConfig(
        name="plus",
        display_name="Plus",
        monthly_credits=2000,  # $20 = 2000 credits
        daily_credits=200,  # $2 = 200 credits
        daily_credit_config={"amount": 200, "refresh_hour_utc": 0},
        features={
            "max_threads_per_day": None,  # Unlimited
            "model_access": ["gpt-4o", "claude-3-sonnet", "gpt-4o-mini", "claude-3-haiku"],
        },
        price_ids=_get_price_ids("plus"),
    ),
    "pro": TierConfig(
        name="pro",
        display_name="Pro",
        monthly_credits=5000,  # $50 = 5000 credits
        daily_credits=200,  # $2 = 200 credits
        daily_credit_config={"amount": 200, "refresh_hour_utc": 0},
        features={
            "max_threads_per_day": None,
            "model_access": [
                "gpt-4o",
                "claude-3-opus",
                "claude-3-sonnet",
                "gpt-4o-mini",
                "claude-3-haiku",
            ],
            "priority_support": True,
        },
        price_ids=_get_price_ids("pro"),
    ),
    "ultra": TierConfig(
        name="ultra",
        display_name="Ultra",
        monthly_credits=20000,  # $200 = 20000 credits
        daily_credits=200,  # $2 = 200 credits
        daily_credit_config={"amount": 200, "refresh_hour_utc": 0},
        features={
            "max_threads_per_day": None,
            "model_access": "all",
            "priority_support": True,
            "dedicated_resources": True,
        },
        price_ids=_get_price_ids("ultra"),
    ),
}

_TIERS_IMMUTABLE = False


def register_tiers(tiers: dict[str, TierConfig], default_tier: str = "free") -> None:
    """Replace the tier table at host startup.

    Args:
        tiers: Mapping of tier name to TierConfig.
        default_tier: Name of the tier used when an account has no record.
    """
    global TIERS, _TIERS_IMMUTABLE
    TIERS = dict(tiers)
    BillingDefaults.DEFAULT_TIER = default_tier
    _TIERS_IMMUTABLE = True


def get_tier_by_name(name: str) -> TierConfig | None:
    """Get tier configuration by name."""
    return TIERS.get(name)


def get_tier_by_price_id(price_id: str) -> TierConfig | None:
    """Get tier configuration by Stripe price ID."""
    for tier in TIERS.values():
        if tier.price_ids:
            if price_id in tier.price_ids.values():
                return tier
    return None


def get_all_tiers() -> list[TierConfig]:
    """Get all tier configurations."""
    return list(TIERS.values())


# =============================================================================
# Tier Loading (FIX #3: single config entry, no hardcoded per-app prices)
# =============================================================================
# Best practice: the kit ships example tiers only. Host apps load production
# tiers at startup from ONE source of truth, in priority order:
#   1. BILLING_TIERS_JSON env var (12-factor / container deploys)
#   2. billing_tiers table in Postgres (edit tiers without redeploying)
#   3. register_tiers() in code (last resort, tests)
# Every path funnels through register_tiers() so TIERS is always consistent.


def _tier_from_dict(data: dict) -> TierConfig:
    """Build a TierConfig from a plain dict (env JSON or DB row)."""
    daily_config = data.get("daily_credit_config")
    if daily_config is None and data.get("daily_credits"):
        daily_config = {"amount": int(data["daily_credits"]), "refresh_hour_utc": 0}

    return TierConfig(
        name=str(data["name"]),
        display_name=str(data.get("display_name", data["name"].title())),
        monthly_credits=int(data.get("monthly_credits", 0)),
        daily_credits=int(data.get("daily_credits", 0)),
        daily_credit_config=daily_config,
        features=data.get("features"),
        price_ids=data.get("price_ids"),
    )


def load_tiers_from_env(var_name: str = "BILLING_TIERS_JSON") -> bool:
    """Load tier definitions from a JSON env var and register them.

    Expected JSON shape (list or {"tiers": [...], "default": "free"}):
        [{"name": "free", "monthly_credits": 0, "daily_credits": 200,
          "price_ids": {"monthly": "price_x"}}, ...]

    Returns:
        True if tiers were loaded and registered, False if the var is unset
        or invalid (invalid JSON is logged and ignored so a bad deploy env
        cannot take the billing service down).
    """
    import json

    raw = os.getenv(var_name, "").strip()
    if not raw:
        return False

    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError as e:
        logger.error(
            "Config: invalid tier JSON in env var, keeping existing tiers",
            var_name=var_name,
            error=str(e),
        )
        return False

    if isinstance(parsed, dict):
        tiers_data = parsed.get("tiers", [])
        default_tier = str(parsed.get("default", "free"))
    else:
        tiers_data = parsed
        default_tier = "free"

    try:
        tiers = {_tier_from_dict(item).name: _tier_from_dict(item) for item in tiers_data}
    except (KeyError, TypeError, ValueError) as e:
        logger.error(
            "Config: invalid tier definition in env var, keeping existing tiers",
            var_name=var_name,
            error=str(e),
        )
        return False

    if not tiers:
        logger.error("Config: empty tier list in env var, keeping existing tiers", var_name=var_name)
        return False

    register_tiers(tiers, default_tier=default_tier)
    logger.info("Config: tiers loaded from env", source=var_name, tiers=list(tiers.keys()))
    return True


async def load_tiers_from_db(
    table: str = "billing_tiers",
    is_active_column: str = "is_active",
) -> bool:
    """Load tier definitions from a Postgres table and register them.

    Expected table shape (create it in the host app's migrations):
        CREATE TABLE billing_tiers (
            name text PRIMARY KEY,
            display_name text,
            monthly_credits integer NOT NULL DEFAULT 0,
            daily_credits integer NOT NULL DEFAULT 0,
            features jsonb,
            price_ids jsonb,
            is_active boolean NOT NULL DEFAULT true,
            updated_at timestamptz NOT NULL DEFAULT now()
        );

    Returns:
        True if tiers were loaded and registered, False if the table is
        missing or empty (keeps existing tiers so the kit degrades to its
        current definitions rather than an empty tier table).
    """
    from billing_kit.runtime import get_db

    try:
        client = await get_db()
        result = (
            await client.from_(table)
            .select("*")
            .eq(is_active_column, True)
            .execute()
        )
    except Exception as e:
        logger.warning(
            "Config: tier table unavailable, keeping existing tiers",
            table=table,
            error=str(e),
        )
        return False

    rows = (result.data or []) if result else []
    if not rows:
        logger.warning("Config: tier table empty, keeping existing tiers", table=table)
        return False

    tiers: dict[str, TierConfig] = {}
    for row in rows:
        tier = _tier_from_dict(
            {
                "name": row.get("name"),
                "display_name": row.get("display_name"),
                "monthly_credits": row.get("monthly_credits", 0),
                "daily_credits": row.get("daily_credits", 0),
                "features": row.get("features"),
                "price_ids": row.get("price_ids"),
            }
        )
        tiers[tier.name] = tier

    register_tiers(tiers, default_tier=BillingDefaults.DEFAULT_TIER)
    logger.info("Config: tiers loaded from db", table=table, tiers=list(tiers.keys()))
    return True


async def load_tiers() -> bool:
    """Load tiers from the best available source (env first, then db)."""
    if load_tiers_from_env():
        return True
    return await load_tiers_from_db()
