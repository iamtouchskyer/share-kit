"""Billing integration for agent execution.

This module provides the interface for integrating billing into any
execution flow that consumes LLM tokens. It handles:
- Pre-run credit checks
- Usage deduction after LLM calls
- Daily credit refresh checks

Usage:
    from billing_kit.credits.integration import billing_integration

    # Before agent run
    can_run, message = await billing_integration.check_and_reserve_credits(account_id)
    if not can_run:
        raise HTTPException(status_code=402, detail=message)

    # After LLM call with token usage
    await billing_integration.deduct_usage(
        account_id=account_id,
        prompt_tokens=1000,
        completion_tokens=500,
        model="gpt-4o",
        thread_id=thread_id,
        message_id=message_id,
    )
"""

from __future__ import annotations

import asyncio

from billing_kit._log import logger
from billing_kit.credits.calculator import calculate_total_cost
from billing_kit.credits.manager import credit_manager
from billing_kit.config import BillingDefaults
from billing_kit.runtime import get_cache
from billing_kit.shared.cache_utils import invalidate_credit_cache

# Socket timeout for cache operations (seconds)
REDIS_SOCKET_TIMEOUT = 2.0


class BillingIntegration:
    """Billing integration for execution flows consuming LLM tokens."""

    @staticmethod
    async def check_and_reserve_credits(
        account_id: str,
        cost: int | None = None,
    ) -> tuple[bool, str]:
        """Check if account has sufficient credits to run.

        This performs the rolling seven-day daily cycle (expire, then grant)
        and checks the fresh database balance against the job's exact cost.
        ``cost`` is optional for backwards compatibility with older hosts; it
        defaults to the configured minimum.

        Args:
            account_id: The account ID to check
            cost: Credits required for this run

        Returns:
            Tuple of (can_run: bool, message: str)
        """
        required = max(1, int(cost or BillingDefaults.MINIMUM_CREDITS_TO_RUN))
        await credit_manager.ensure_account(account_id)
        # Check and refresh daily credits (cached per day)
        try:
            from billing_kit.credits.daily_refresh import (
                check_and_refresh_daily_credit_cycle,
                daily_cycle_cache_key,
            )

            cache_key = daily_cycle_cache_key(account_id)

            try:
                cache = await get_cache()
                cached_check = None
                if cache is not None:
                    cached_check = await asyncio.wait_for(
                        cache.get(cache_key),
                        timeout=REDIS_SOCKET_TIMEOUT,
                    )
            except TimeoutError:
                logger.warning(
                    "BillingIntegration: cache timeout checking daily cycle",
                    account_id=account_id,
                )
                cached_check = None

            if not cached_check:
                changed, amount = await check_and_refresh_daily_credit_cycle(account_id)
                if changed:
                    logger.info(
                        "BillingIntegration: daily credit cycle applied",
                        account_id=account_id,
                        amount=float(amount),
                    )

                # Cache one completed cycle per UTC day.
                try:
                    cache = await get_cache()
                    if cache is not None:
                        await asyncio.wait_for(
                            cache.set(cache_key, "checked", ex=3600),
                            timeout=REDIS_SOCKET_TIMEOUT,
                        )
                except TimeoutError:
                    logger.warning(
                        "BillingIntegration: cache timeout storing daily cycle",
                        account_id=account_id,
                    )
        except Exception as e:
            logger.warning(
                "BillingIntegration: daily credit cycle failed",
                account_id=account_id,
                error=str(e),
            )

        # Never trust a stale cached total for a money gate.
        balance = await credit_manager.get_balance(account_id, use_cache=False)

        if balance.total < required:
            return (
                False,
                f"Insufficient credits. Your balance is {balance.total}. "
                f"Required: {required}. Please add credits to continue.",
            )

        return True, f"Credits available: ${balance.total / 100:.2f}"

    @staticmethod
    async def deduct_usage(
        account_id: str,
        prompt_tokens: int,
        completion_tokens: int,
        model: str,
        message_id: str | None = None,
        thread_id: str | None = None,
        cache_read_tokens: int = 0,
        cache_creation_tokens: int = 0,
    ) -> dict:
        """Deduct credits for LLM usage.

        Args:
            account_id: Account to deduct from
            prompt_tokens: Number of input tokens
            completion_tokens: Number of output tokens
            model: Model identifier
            message_id: Optional message ID for tracking
            thread_id: Optional thread ID for tracking
            cache_read_tokens: Tokens read from cache (optional)
            cache_creation_tokens: Tokens written to cache (optional)

        Returns:
            Dict with success status, cost, and new balance
        """
        # Calculate cost
        cost = calculate_total_cost(
            prompt_tokens=prompt_tokens,
            completion_tokens=completion_tokens,
            model=model,
            cache_read_tokens=cache_read_tokens,
            cache_creation_tokens=cache_creation_tokens,
        )

        if cost <= 0:
            logger.warning(
                "BillingIntegration: zero cost calculated",
                account_id=account_id,
                model=model,
                prompt_tokens=prompt_tokens,
                completion_tokens=completion_tokens,
            )
            balance = await credit_manager.get_balance(account_id)
            return {"success": True, "cost": 0, "new_balance": float(balance.total)}

        logger.debug(
            "BillingIntegration: deducting usage",
            account_id=account_id,
            model=model,
            cost=float(cost),
        )

        # Convert USD to integer credits (1 USD = 100 credits)
        credits_to_deduct = int(cost * BillingDefaults.CREDITS_PER_DOLLAR)

        # Deduct credits
        result = await credit_manager.use_credits(
            account_id=account_id,
            amount=credits_to_deduct,
            description=f"{model} usage",
            thread_id=thread_id,
            message_id=message_id,
        )

        if result.success:
            logger.info(
                "BillingIntegration: usage deducted",
                account_id=account_id,
                cost=float(cost),
                new_balance=float(result.new_balance),
                from_event=float(result.from_event),
                from_daily=float(result.from_daily),
                from_monthly=float(result.from_monthly),
                from_purchased=float(result.from_purchased),
                from_free=float(result.from_free),
            )
            # Invalidate cache after deduction
            await invalidate_credit_cache(account_id)
        else:
            logger.error(
                "BillingIntegration: deduction failed",
                account_id=account_id,
                error=result.error,
            )

        return {
            "success": result.success,
            "cost": float(cost),
            "new_balance": float(result.new_balance) if result.success else 0,
            "from_event": float(result.from_event) if result.success else 0,
            "from_daily": float(result.from_daily) if result.success else 0,
            "from_monthly": float(result.from_monthly) if result.success else 0,
            "from_purchased": float(result.from_purchased) if result.success else 0,
            "from_free": float(result.from_free) if result.success else 0,
            "transaction_id": result.ledger_id,
            "error": result.error if not result.success else None,
        }

    @staticmethod
    async def get_balance(account_id: str) -> dict:
        """Get current credit balance for an account.

        Args:
            account_id: Account ID

        Returns:
            Dict with balance breakdown (5-layer credit system)
        """
        balance = await credit_manager.get_balance(account_id, use_cache=True)
        return {
            "total": float(balance.total),
            "event": float(balance.event),
            "daily": float(balance.daily),
            "monthly_used": float(balance.monthly_used),
            "monthly_total": float(balance.monthly_total),
            "monthly_remaining": float(balance.monthly_remaining),
            "purchased": float(balance.purchased),
            "free": float(balance.free),
            "tier": balance.tier,
        }


# Singleton instance
billing_integration = BillingIntegration()
