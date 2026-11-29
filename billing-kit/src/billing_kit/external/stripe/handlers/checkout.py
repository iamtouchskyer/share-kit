"""Stripe checkout webhook handlers.

Handles checkout.session.completed events for new subscriptions
and credit purchases.
"""

from __future__ import annotations

from uuid import UUID

from billing_kit._log import logger
from billing_kit.config import BillingDefaults, TierConfig, get_tier_by_name, get_tier_by_price_id
from billing_kit.runtime import get_db


def _get_credit_manager():
    """Lazy import credit_manager to avoid circular imports."""
    from billing_kit.credits.manager import credit_manager

    return credit_manager


class CheckoutHandler:
    """Handler for Stripe checkout events."""

    async def _validate_account_id(self, account_id: str, client, event_id: str) -> None:
        """Validate account_id format only.

        Note: We only validate UUID format, not existence in any table.
        The account_id comes from the authenticated user who created the checkout session,
        so it's already validated. The credit_accounts record will be created automatically
        by add_credits if it doesn't exist.
        """
        try:
            UUID(str(account_id))
        except Exception:
            logger.error(
                "CheckoutHandler: invalid account_id format (permanent)",
                account_id=account_id,
                event_id=event_id,
            )
            raise RuntimeError("permanent:invalid_account_id") from None

        logger.debug(
            "CheckoutHandler: account_id validated",
            account_id=account_id,
            event_id=event_id,
        )

    async def handle_checkout_completed(self, event: dict) -> None:
        """Grant a checkout only after Stripe reports payment as paid."""
        session = event.get("data", {}).get("object", {})
        session_id = session.get("id")
        mode = session.get("mode")
        subscription_id = session.get("subscription")
        event_id = event.get("id")

        logger.info(
            "CheckoutHandler: processing checkout.session.completed",
            event_id=event_id,
            session_id=session_id,
            mode=mode,
        )
        if session.get("payment_status") != "paid":
            logger.info("CheckoutHandler: payment pending, awaiting paid event", session_id=session_id)
            return
        if not session_id:
            raise RuntimeError("permanent:missing_checkout_session_id")

        metadata = session.get("metadata", {})
        account_id = metadata.get("account_id")

        if not account_id:
            # This is a critical error - account_id must be in metadata
            error_msg = f"permanent:missing_account_id for session {session_id}"
            logger.error(
                "CheckoutHandler: no account_id in metadata (permanent)",
                session_id=session_id,
                event_id=event_id,
            )
            raise RuntimeError(error_msg)

        # Ensure event_id is a string
        event_id_str = event_id or ""

        if mode == "subscription":
            try:
                client = await get_db()
            except Exception as e:
                logger.error(
                    "CheckoutHandler: database connection failed",
                    event_id=event_id_str,
                    error=str(e),
                )
                raise RuntimeError("temporary:db_connection_failed") from e

            # Validate account before any DB writes
            await self._validate_account_id(account_id, client, event_id_str)
            from billing_kit.stripe_subscription_checkout import finish

            if not subscription_id:
                raise RuntimeError("permanent:missing_subscription_id")
            terminal = await client.from_("stripe_subscription_terminals").select(
                "subscription_id"
            ).eq("subscription_id", subscription_id).execute()
            if terminal.data:
                await finish(session, "failed")
                return
            await finish(session, "completed")
            await self._handle_subscription_checkout(
                session=session,
                account_id=account_id,
                subscription_id=subscription_id,
                event_id=event_id_str,
            )
        elif mode == "payment":
            try:
                client = await get_db()
            except Exception as e:
                logger.error(
                    "CheckoutHandler: database connection failed",
                    event_id=event_id_str,
                    error=str(e),
                )
                raise RuntimeError("temporary:db_connection_failed") from e

            # Validate account before any DB writes
            await self._validate_account_id(account_id, client, event_id_str)
            await self._handle_payment_checkout(
                session=session,
                account_id=account_id,
                event_id=event_id_str,
            )
        else:
            # Unknown mode - log and complete (avoid retry loops)
            logger.warning(
                "CheckoutHandler: unknown checkout mode",
                mode=mode,
                session_id=session_id,
            )

    async def handle_checkout_closed(self, event: dict) -> None:
        session = event.get("data", {}).get("object", {})
        if session.get("mode") != "subscription":
            return
        from billing_kit.stripe_subscription_checkout import finish

        status = ("expired" if event.get("type") == "checkout.session.expired"
                  else "failed")
        await finish(session, status)

    async def _handle_subscription_checkout(
        self,
        session: dict,
        account_id: str,
        subscription_id: str | None,
        event_id: str,
    ) -> None:
        """Handle a subscription checkout session."""
        client = await get_db()

        if not subscription_id:
            logger.error(
                "CheckoutHandler: subscription checkout missing subscription_id",
                account_id=account_id,
                event_id=event_id,
            )
            raise RuntimeError("permanent:missing_subscription_id")

        metadata = session.get("metadata", {})
        tier_name = metadata.get("tier")
        tier: TierConfig | None = None

        # Preferred path: tier embedded in session metadata at checkout creation
        if tier_name:
            tier = get_tier_by_name(tier_name)
            if not tier:
                logger.error(
                    "CheckoutHandler: metadata tier not configured (permanent)",
                    tier=tier_name,
                    event_id=event_id,
                )
                raise RuntimeError("permanent:unknown_tier")
        else:
            # Fallback: resolve tier from the subscription's price via DB lookup
            tier = await self._resolve_tier_from_subscription(subscription_id, event_id)
            if not tier:
                logger.error(
                    "CheckoutHandler: unable to resolve tier (permanent)",
                    subscription_id=subscription_id,
                    event_id=event_id,
                )
                raise RuntimeError("permanent:unknown_tier_for_subscription")

        try:
            result = await client.rpc("atomic_bind_stripe_subscription", {
                "p_account_id": account_id,
                "p_subscription_id": subscription_id,
                "p_status": "active",
                "p_plan_type": metadata.get("billing_period", "monthly"),
                "p_billing_cycle_anchor": session.get("created"),
                "p_tier": tier.name,
            }).execute()
            if not isinstance(result.data, dict) or not result.data.get("success"):
                raise RuntimeError("Stripe subscription could not be bound")
        except Exception as e:
            logger.error("CheckoutHandler: failed to bind subscription",
                         account_id=account_id, error=str(e))
            raise RuntimeError("temporary:db_subscription_bind_failed") from e

        logger.info(
            "CheckoutHandler: subscription bound; invoice.paid grants credits",
            account_id=account_id,
            tier=tier.name,
        )

    async def _resolve_tier_from_subscription(self, subscription_id: str, event_id: str):
        """Resolve tier by looking up the subscription's price ID."""
        from billing_kit.external.stripe.provider import stripe_provider

        sub_info = await stripe_provider.get_subscription(subscription_id)
        if not sub_info or not sub_info.price_id:
            return None

        tier = get_tier_by_price_id(sub_info.price_id)
        if not tier:
            logger.error(
                "CheckoutHandler: price_id not mapped to any tier (permanent)",
                price_id=sub_info.price_id,
                event_id=event_id,
            )
        return tier

    async def _handle_payment_checkout(
        self,
        session: dict,
        account_id: str,
        event_id: str,
    ) -> None:
        """Handle a one-time payment checkout session (credit purchase)."""
        credit_manager = _get_credit_manager()

        amount_total = session.get("amount_total", 0)
        if amount_total <= 0:
            logger.error(
                "CheckoutHandler: invalid amount_total (permanent)",
                amount_total=amount_total,
                event_id=event_id,
            )
            raise RuntimeError("permanent:invalid_amount")

        # Convert cents to credits (1 USD = 100 credits, 1 credit = 1 cent)
        credits_to_add = int(
            amount_total * BillingDefaults.CREDITS_PER_DOLLAR / BillingDefaults.CENTS_PER_DOLLAR
        )
        metadata = session.get("metadata") or {}
        if metadata.get("pack_id"):
            credits = str(metadata.get("credits", ""))
            if not credits.isascii() or not credits.isdecimal() or int(credits) < 1:
                raise RuntimeError("permanent:invalid_pack_credits")
            credits_to_add = int(credits)
        amount_dollars = amount_total / 100

        result = await credit_manager.add_credits(
            account_id=account_id,
            amount=credits_to_add,
            description=f"Credit purchase: {credits_to_add} credits (${amount_dollars:.2f})",
            credit_type="purchased",
            stripe_event_id=session["id"],
        )

        if result.success:
            if result.duplicate:
                logger.info(
                    "CheckoutHandler: duplicate credit purchase detected",
                    account_id=account_id,
                    event_id=event_id,
                )
            else:
                logger.info(
                    "CheckoutHandler: credits purchased",
                    account_id=account_id,
                    credits=float(credits_to_add),
                    amount_cents=amount_total,
                )
        else:
            # Raise exception so webhook can retry
            error_msg = f"Failed to add purchased credits: {result.error}"
            logger.error(
                "CheckoutHandler: failed to add purchased credits",
                account_id=account_id,
                error=result.error,
            )
            raise RuntimeError(error_msg)
