"""Stripe payment provider implementation.

Implements the PaymentProvider interface for Stripe.
"""

from __future__ import annotations

import asyncio
import os
import sys

from billing_kit._env import EnvMode, env_mode
from billing_kit._log import logger
from billing_kit.external.base import (
    CustomerInfo,
    PaymentProvider,
    RefundResult,
    SubscriptionInfo,
    SubscriptionStatus,
)

# Import stripe conditionally
try:
    import stripe

    STRIPE_AVAILABLE = True
except ImportError:
    stripe = None  # type: ignore
    STRIPE_AVAILABLE = False


class StripeProvider(PaymentProvider):
    """Stripe payment provider implementation."""

    def __init__(self) -> None:
        """Initialize Stripe provider."""
        self._initialized = False
        self._webhook_secret = None

        if not STRIPE_AVAILABLE or not stripe:
            return

        secret_key = os.getenv("STRIPE_SECRET_KEY")
        if not secret_key or not secret_key.startswith(("sk_", "rk_")):
            is_dev_or_test = (
                os.getenv("PYTEST_CURRENT_TEST") is not None
                or "pytest" in sys.modules
                or os.getenv("CI") is not None
                or env_mode() in {EnvMode.LOCAL, EnvMode.DEV}
            )
            if is_dev_or_test:
                logger.warning("StripeProvider: STRIPE_SECRET_KEY missing, billing features disabled")
                return
            raise ValueError("STRIPE_SECRET_KEY invalid or missing")

        stripe.api_key = secret_key
        self._webhook_secret = os.getenv("STRIPE_WEBHOOK_SECRET")
        self._initialized = True

    @property
    def provider_name(self) -> str:
        """Return provider name."""
        return "stripe"

    def _map_subscription_status(self, status: str) -> SubscriptionStatus:
        """Map Stripe subscription status to internal enum."""
        mapping = {
            "active": SubscriptionStatus.ACTIVE,
            "trialing": SubscriptionStatus.TRIALING,
            "past_due": SubscriptionStatus.PAST_DUE,
            "canceled": SubscriptionStatus.CANCELLED,
            "cancelled": SubscriptionStatus.CANCELLED,
            "unpaid": SubscriptionStatus.UNPAID,
            "incomplete": SubscriptionStatus.INCOMPLETE,
            "incomplete_expired": SubscriptionStatus.CANCELLED,
            "paused": SubscriptionStatus.PAUSED,
        }
        return mapping.get(status, SubscriptionStatus.INCOMPLETE)

    async def get_subscription(self, subscription_id: str) -> SubscriptionInfo | None:
        """Get subscription details from Stripe."""
        if not STRIPE_AVAILABLE or not stripe or not getattr(self, "_initialized", False):
            return None

        try:
            sub = await asyncio.to_thread(stripe.Subscription.retrieve, subscription_id)
            if not isinstance(sub, dict):
                sub = sub.to_dict()
            items = (sub.get("items") or {}).get("data") or []
            first_item = items[0] if items else {}

            # Get price_id from first item
            price_id = None
            if first_item:
                price_id = (first_item.get("price") or {}).get("id")

            # Determine plan type from interval
            plan_type = None
            if first_item:
                interval = (first_item.get("price") or {}).get("recurring", {}).get("interval")
                if interval == "month":
                    plan_type = "monthly"
                elif interval == "year":
                    plan_type = "yearly"

            return SubscriptionInfo(
                subscription_id=sub["id"],
                customer_id=sub["customer"],
                status=self._map_subscription_status(sub["status"]),
                price_id=price_id,
                plan_type=plan_type,
                current_period_start=sub.get("current_period_start") or first_item.get("current_period_start"),
                current_period_end=sub.get("current_period_end") or first_item.get("current_period_end"),
                cancel_at_period_end=sub.get("cancel_at_period_end", False),
                metadata=sub.get("metadata"),
            )

        except Exception as e:
            logger.error(
                "StripeProvider: get subscription failed",
                subscription_id=subscription_id,
                error=str(e),
            )
            return None

    async def cancel_subscription(
        self,
        subscription_id: str,
        at_period_end: bool = True,
    ) -> bool:
        """Cancel a Stripe subscription."""
        if not STRIPE_AVAILABLE or not stripe or not getattr(self, "_initialized", False):
            return False

        try:
            if at_period_end:
                stripe.Subscription.modify(
                    subscription_id,
                    cancel_at_period_end=True,
                )
            else:
                stripe.Subscription.cancel(subscription_id)

            logger.info(
                "StripeProvider: subscription cancelled",
                subscription_id=subscription_id,
                at_period_end=at_period_end,
            )
            return True

        except Exception as e:
            logger.error(
                "StripeProvider: cancel subscription failed",
                subscription_id=subscription_id,
                error=str(e),
            )
            return False

    async def create_refund(
        self,
        payment_id: str,
        amount_cents: int | None = None,
        reason: str | None = None,
        metadata: dict | None = None,
    ) -> RefundResult:
        """Create a Stripe refund."""
        if not STRIPE_AVAILABLE or not stripe or not getattr(self, "_initialized", False):
            return RefundResult(success=False, error="Stripe not available")

        try:
            refund_params: dict = {"payment_intent": payment_id}
            if amount_cents is not None:
                refund_params["amount"] = amount_cents
            if reason:
                refund_params["reason"] = reason
            if metadata:
                refund_params["metadata"] = metadata

            refund = stripe.Refund.create(**refund_params)

            return RefundResult(
                success=True,
                refund_id=refund["id"],
                amount_cents=refund.get("amount", 0),
            )

        except Exception as e:
            logger.error(
                "StripeProvider: refund failed",
                payment_id=payment_id,
                error=str(e),
            )
            return RefundResult(success=False, error=str(e))

    async def get_customer(self, customer_id: str) -> CustomerInfo | None:
        """Get Stripe customer details."""
        if not STRIPE_AVAILABLE or not stripe or not getattr(self, "_initialized", False):
            return None

        try:
            customer = stripe.Customer.retrieve(customer_id)
            return CustomerInfo(
                customer_id=customer["id"],
                email=customer.get("email"),
                name=customer.get("name"),
                metadata=customer.get("metadata"),
            )
        except Exception as e:
            logger.error(
                "StripeProvider: get customer failed",
                customer_id=customer_id,
                error=str(e),
            )
            return None

    async def verify_webhook_signature(
        self,
        payload: bytes,
        signature: str,
        secret: str,
    ) -> dict | None:
        """Verify Stripe webhook signature."""
        if not STRIPE_AVAILABLE or not stripe or not getattr(self, "_initialized", False):
            return None

        try:
            event = stripe.Webhook.construct_event(
                payload,
                signature,
                secret,
            )
            # Return a plain dict for handler compatibility (see webhooks.py).
            import json

            return json.loads(payload)
        except stripe.error.SignatureVerificationError as e:
            logger.warning(
                "StripeProvider: signature verification failed",
                error=str(e),
            )
            return None
        except Exception as e:
            logger.error(
                "StripeProvider: event parsing failed",
                error=str(e),
            )
            return None


# Singleton instance
stripe_provider = StripeProvider()
