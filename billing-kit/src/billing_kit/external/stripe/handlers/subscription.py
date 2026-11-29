"""Stripe subscription webhook handlers.

Handles subscription lifecycle events:
- customer.subscription.created
- customer.subscription.updated
- customer.subscription.deleted
"""

from __future__ import annotations

from billing_kit._log import logger
from billing_kit.config import TierConfig, get_tier_by_price_id
from billing_kit.external.stripe.provider import stripe_provider
from billing_kit.runtime import get_db
from billing_kit.shared import invalidate_credit_cache


class SubscriptionHandler:
    """Handler for Stripe subscription events."""

    async def handle_subscription_created(self, event: dict) -> None:
        """Handle customer.subscription.created event.

        Creates or updates credit account with subscription info.

        Args:
            event: Stripe event data
        """
        subscription = event.get("data", {}).get("object", {})
        subscription_id = subscription.get("id")
        customer_id = subscription.get("customer")
        event_id = event.get("id")

        logger.info(
            "SubscriptionHandler: processing subscription.created",
            event_id=event_id,
            subscription_id=subscription_id,
            status=subscription.get("status"),
        )

        # Get account_id from metadata
        account_id = self._get_account_id_from_subscription(subscription)
        if not account_id:
            logger.warning(
                "SubscriptionHandler: no account_id in metadata",
                subscription_id=subscription_id,
                customer_id=customer_id,
            )
            return

        if not subscription_id:
            raise RuntimeError("permanent:missing_subscription_id")
        await self._sync_subscription(subscription_id, account_id)

    async def handle_subscription_updated(self, event: dict) -> None:
        """Handle customer.subscription.updated event.

        Updates subscription status and tier if changed.

        Args:
            event: Stripe event data
        """
        subscription = event.get("data", {}).get("object", {})
        subscription_id = subscription.get("id")
        event_id = event.get("id")
        cancel_at_period_end = subscription.get("cancel_at_period_end", False)

        logger.info(
            "SubscriptionHandler: processing subscription.updated",
            event_id=event_id,
            subscription_id=subscription_id,
            status=subscription.get("status"),
            cancel_at_period_end=cancel_at_period_end,
        )

        # Get account_id from metadata
        account_id = self._get_account_id_from_subscription(subscription)
        if not account_id:
            # Fallback: look up by subscription_id
            account_id = await self._get_account_id_by_subscription_id(subscription_id)

        if not account_id:
            raise RuntimeError("temporary:subscription_account_unavailable")

        if not subscription_id:
            raise RuntimeError("permanent:missing_subscription_id")
        status = await self._sync_subscription(subscription_id, account_id)

        logger.info(
            "SubscriptionHandler: subscription updated",
            account_id=account_id,
            subscription_id=subscription_id,
            status=status,
        )

    async def _sync_subscription(self, subscription_id: str, account_id: str) -> str:
        current = await stripe_provider.get_subscription(subscription_id)
        if current is None:
            raise RuntimeError("temporary:stripe_subscription_unavailable")
        status = current.status.value.replace("cancelled", "canceled")
        client = await get_db()
        if status in {"canceled", "unpaid", "paused"}:
            result = await client.rpc("atomic_set_stripe_subscription_terminal", {
                "p_account_id": account_id,
                "p_subscription_id": subscription_id,
                "p_status": status,
            }).execute()
        else:
            result = await client.rpc("atomic_bind_stripe_subscription", {
                "p_account_id": account_id,
                "p_subscription_id": subscription_id,
                "p_status": status,
                "p_plan_type": current.plan_type,
                "p_billing_cycle_anchor": current.current_period_start,
                "p_tier": None,
            }).execute()
        if not isinstance(result.data, dict) or not result.data.get("success"):
            raise RuntimeError("Stripe subscription could not be updated")
        if result.data.get("status") != "stale":
            await invalidate_credit_cache(account_id)
        return status

    async def handle_subscription_deleted(self, event: dict) -> None:
        """Handle customer.subscription.deleted event.

        Downgrades account to free tier.

        Args:
            event: Stripe event data
        """
        subscription = event.get("data", {}).get("object", {})
        subscription_id = subscription.get("id")
        event_id = event.get("id")

        if not subscription_id:
            raise RuntimeError("permanent:missing_subscription_id")

        logger.info(
            "SubscriptionHandler: processing subscription.deleted",
            event_id=event_id,
            subscription_id=subscription_id,
        )

        # Get account_id from metadata or lookup
        account_id = self._get_account_id_from_subscription(subscription)
        if not account_id:
            account_id = await self._get_account_id_by_subscription_id(subscription_id)

        if not account_id:
            raise RuntimeError("temporary:subscription_account_unavailable")

        client = await get_db()
        result = await client.rpc("close_stripe_subscription", {
            "p_account_id": account_id,
            "p_subscription_id": subscription_id,
        }).execute()
        if not isinstance(result.data, dict) or not result.data.get("success"):
            raise RuntimeError("Stripe subscription could not be closed")

        # Invalidate cache
        await invalidate_credit_cache(account_id)

        logger.info(
            "SubscriptionHandler: subscription deleted, downgraded to free",
            account_id=account_id,
            subscription_id=subscription_id,
        )

    def _get_account_id_from_subscription(self, subscription: dict) -> str | None:
        """Extract account_id from subscription metadata."""
        metadata = subscription.get("metadata", {})
        return metadata.get("account_id")

    async def _get_account_id_by_subscription_id(self, subscription_id: str) -> str | None:
        """Look up account_id by stripe_subscription_id."""
        if not subscription_id:
            return None

        client = await get_db()
        result = (
            await client.from_("credit_accounts")
            .select("account_id")
            .eq("stripe_subscription_id", subscription_id)
            .execute()
        )

        if result.data:
            return result.data[0]["account_id"]
        terminal = (
            await client.from_("stripe_subscription_terminals")
            .select("account_id")
            .eq("subscription_id", subscription_id)
            .execute()
        )
        if terminal.data:
            return terminal.data[0]["account_id"]
        return None

    def _get_tier_from_subscription(self, subscription: dict) -> TierConfig | None:
        """Determine tier from subscription items price IDs."""
        items = subscription.get("items", {}).get("data", [])

        for item in items:
            price = item.get("price", {})
            price_id = price.get("id")

            if price_id:
                tier = get_tier_by_price_id(price_id)
                if tier:
                    return tier

        # Fallback: check subscription metadata
        metadata = subscription.get("metadata", {})
        tier_name = metadata.get("tier")
        if tier_name:
            from billing_kit.config import get_tier_by_name

            return get_tier_by_name(tier_name)

        return None

    def _get_plan_type(self, subscription: dict) -> str | None:
        """Determine plan type (monthly/yearly) from subscription items."""
        items = subscription.get("items", {}).get("data", [])

        for item in items:
            price = item.get("price", {})
            recurring = price.get("recurring", {})
            interval = recurring.get("interval")

            if interval == "month":
                return "monthly"
            if interval == "year":
                return "yearly"

        return None
