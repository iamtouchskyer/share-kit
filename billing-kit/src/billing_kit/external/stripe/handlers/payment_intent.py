"""Stripe payment intent webhook handlers.

Handles payment_intent.succeeded events for direct charges
(when user has a saved payment method).
"""

from __future__ import annotations

from uuid import UUID

from billing_kit._log import logger
from billing_kit.config import BillingDefaults


def _get_credit_manager():
    """Lazy import credit_manager to avoid circular imports."""
    from billing_kit.credits.manager import credit_manager

    return credit_manager


class PaymentIntentHandler:
    """Handler for Stripe PaymentIntent events."""

    async def _validate_account_id(self, account_id: str, event_id: str) -> None:
        """Validate account_id format.

        Note: We only validate UUID format, not existence.
        The account_id comes from the authenticated user who created the payment.
        """
        try:
            UUID(str(account_id))
        except Exception:
            logger.error(
                "PaymentIntentHandler: invalid account_id format (permanent)",
                account_id=account_id,
                event_id=event_id,
            )
            raise RuntimeError("permanent:invalid_account_id") from None

    async def handle_payment_intent_succeeded(self, event: dict) -> None:
        """Handle payment_intent.succeeded event.

        This event fires when a PaymentIntent succeeds (direct charge with saved card).
        Adds credits to the account based on the payment amount.

        Args:
            event: Stripe event data
        """
        payment_intent = event.get("data", {}).get("object", {})
        payment_intent_id = payment_intent.get("id")
        event_id = event.get("id")

        logger.info(
            "PaymentIntentHandler: processing payment_intent.succeeded",
            event_id=event_id,
            payment_intent_id=payment_intent_id,
        )

        # Get metadata
        metadata = payment_intent.get("metadata", {})
        account_id = metadata.get("account_id")
        purchase_type = metadata.get("purchase_type")
        credit_amount_str = metadata.get("credit_amount")

        # Only process credit purchases (not subscription payments)
        if purchase_type != "credits":
            logger.debug(
                "PaymentIntentHandler: not a credits purchase, skipping",
                payment_intent_id=payment_intent_id,
                purchase_type=purchase_type,
            )
            return

        if not account_id:
            error_msg = f"permanent:missing_account_id for payment_intent {payment_intent_id}"
            logger.error(
                "PaymentIntentHandler: no account_id in metadata (permanent)",
                payment_intent_id=payment_intent_id,
                event_id=event_id,
            )
            raise RuntimeError(error_msg)

        # Validate account_id format
        await self._validate_account_id(account_id, event_id or "")

        # Get credit amount from metadata (preferred) or calculate from payment amount
        if credit_amount_str:
            try:
                credits_to_add = int(credit_amount_str)
            except ValueError:
                logger.warning(
                    "PaymentIntentHandler: invalid credit_amount in metadata, calculating from payment",
                    credit_amount=credit_amount_str,
                    payment_intent_id=payment_intent_id,
                )
                credits_to_add = None
        else:
            credits_to_add = None

        # Fallback: calculate from payment amount (amount is in cents, 100 cents = 100 credits)
        if credits_to_add is None:
            amount_cents = payment_intent.get("amount", 0)
            credits_to_add = int(
                amount_cents / BillingDefaults.CENTS_PER_DOLLAR * BillingDefaults.CREDITS_PER_DOLLAR
            )

        if credits_to_add <= 0:
            logger.warning(
                "PaymentIntentHandler: payment with zero credits",
                payment_intent_id=payment_intent_id,
            )
            return

        # Calculate dollar amount for description
        amount_cents = payment_intent.get("amount", credits_to_add)
        amount_dollars = amount_cents / BillingDefaults.CENTS_PER_DOLLAR

        # Add credits
        result = await _get_credit_manager().add_credits(
            account_id=account_id,
            amount=credits_to_add,
            description=f"Credit purchase: {credits_to_add} credits (${amount_dollars:.2f})",
            credit_type="purchased",
            stripe_event_id=payment_intent_id,  # Use payment_intent_id for idempotency
        )

        if result.success:
            if result.duplicate:
                logger.info(
                    "PaymentIntentHandler: duplicate credit purchase detected (idempotent)",
                    account_id=account_id,
                    payment_intent_id=payment_intent_id,
                )
            else:
                logger.info(
                    "PaymentIntentHandler: credits added successfully",
                    account_id=account_id,
                    credits=credits_to_add,
                    payment_intent_id=payment_intent_id,
                    new_balance=result.new_balance,
                )
        else:
            # Raise exception so webhook can retry
            error_msg = f"Failed to add purchased credits: {result.error}"
            logger.error(
                "PaymentIntentHandler: failed to add credits",
                account_id=account_id,
                error=result.error,
                payment_intent_id=payment_intent_id,
            )
            raise RuntimeError(error_msg)
