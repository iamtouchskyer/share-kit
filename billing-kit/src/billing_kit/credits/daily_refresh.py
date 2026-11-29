"""Daily credit refresh and rolling seven-day expiry for billing.

Daily credits accrue once per UTC day and are cleared when the account's own
seven-day window elapses. Both operations live in atomic SQL: application code
never writes ``credit_accounts.balance`` or ``credits_daily`` directly.
"""

from __future__ import annotations

from datetime import UTC, datetime
from decimal import Decimal

from billing_kit._log import logger
from billing_kit.config import get_tier_by_name
from billing_kit.runtime import get_db
from billing_kit.shared.cache_utils import invalidate_credit_cache


def daily_cycle_cache_key(account_id: str, now: datetime | None = None) -> str:
    """One completed daily cycle per account and UTC date."""
    current = now or datetime.now(UTC)
    return f"daily_credit_cycle:{account_id}:{current.date().isoformat()}"


async def expire_daily_credits(account_id: str) -> tuple[bool, Decimal]:
    """Clear an expired rolling seven-day daily bucket for one account.

    Returns ``(expired, amount)``. Calls before the account's anchor + 7 days
    return ``(False, 0)``; no second ledger row is written.
    """
    client = await get_db()
    try:
        result = await client.rpc(
            "atomic_expire_daily_credits",
            {"p_account_id": account_id},
        ).execute()
    except Exception as e:
        logger.error(
            "DailyRefresh: expiry failed",
            account_id=account_id,
            error=str(e),
        )
        return False, Decimal("0")

    data = (result.data or {}) if result else {}
    if not data.get("success"):
        logger.warning(
            "DailyRefresh: expiry RPC reported failure",
            account_id=account_id,
            error=data.get("error"),
        )
        return False, Decimal("0")

    expired = int(data.get("expired", 0))
    if data.get("duplicate") or expired <= 0:
        return False, Decimal("0")

    await invalidate_credit_cache(account_id)
    logger.info(
        "DailyRefresh: rolling daily bucket expired",
        account_id=account_id,
        expired=expired,
        cycle_start=data.get("cycle_start"),
    )
    return True, Decimal(expired)


async def check_and_refresh_daily_credit_cycle(
    account_id: str,
    now: datetime | None = None,
) -> tuple[bool, Decimal]:
    """Expire an elapsed rolling window, then grant today's daily credits."""
    expired, _ = await expire_daily_credits(account_id)
    refreshed, amount = await check_and_refresh_daily_credits(account_id)
    return expired or refreshed, amount


async def check_and_refresh_daily_credits(account_id: str) -> tuple[bool, Decimal]:
    """Check if daily credits need to be refreshed and apply if needed.

    Idempotent per (account, UTC day): concurrent callers resolve through the
    atomic RPC, so at most one refresh is applied per day and concurrent
    deductions are never lost.

    Args:
        account_id: The account ID to check and refresh

    Returns:
        Tuple of (was_refreshed: bool, amount_refreshed: Decimal)
    """
    client = await get_db()

    # Look up tier first; skip the RPC entirely when the tier has no daily
    # allocation (also the path for accounts that do not exist yet).
    account_result = (
        await client.from_("credit_accounts")
        .select("tier")
        .eq("account_id", account_id)
        .execute()
    )

    if not account_result.data:
        logger.debug("DailyRefresh: account not found", account_id=account_id)
        return False, Decimal("0")

    tier_name = account_result.data[0].get("tier", "free")
    tier = get_tier_by_name(tier_name)
    if not tier or not tier.daily_credit_config:
        logger.debug(
            "DailyRefresh: tier has no daily config",
            account_id=account_id,
            tier=tier_name,
        )
        return False, Decimal("0")

    daily_amount = int(Decimal(str(tier.daily_credit_config.get("amount", 0))))
    if daily_amount <= 0:
        return False, Decimal("0")

    try:
        result = await client.rpc(
            "atomic_refresh_daily_credits",
            {
                "p_account_id": account_id,
                "p_daily_amount": daily_amount,
            },
        ).execute()
    except Exception as e:
        logger.error(
            "DailyRefresh: refresh failed",
            account_id=account_id,
            error=str(e),
        )
        return False, Decimal("0")

    data = (result.data or {}) if result else {}
    if not data.get("success"):
        logger.warning(
            "DailyRefresh: RPC reported failure",
            account_id=account_id,
            error=data.get("error"),
        )
        return False, Decimal("0")

    if data.get("duplicate"):
        logger.debug(
            "DailyRefresh: already refreshed today",
            account_id=account_id,
        )
        return False, Decimal("0")

    await invalidate_credit_cache(account_id)

    new_balance = int(data.get("new_balance", 0))
    logger.info(
        "DailyRefresh: credits refreshed",
        account_id=account_id,
        tier=tier_name,
        amount=daily_amount,
        new_balance=new_balance,
    )

    return True, Decimal(daily_amount)
