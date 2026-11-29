"""Stripe webhook service for processing incoming events.

This module provides the main entry point for Stripe webhook processing,
with idempotency protection and handler routing.

Webhook Signature Verification Security Model:
===============================================

1. PRODUCTION/STAGING: ALWAYS require STRIPE_WEBHOOK_SECRET
   - Webhook signature verification is MANDATORY
   - Missing secret = startup failure

2. DEV (shared environments): ALWAYS require STRIPE_WEBHOOK_SECRET
   - Even in development, shared environments must verify signatures
   - Protects shared databases from injection attacks

3. LOCAL (developer laptop): Skip verification only with BILLING_ENV=local
   and no deployment or production marker.

Local Development Testing Methods:
- Method 1: Stripe CLI (recommended)
  $ stripe listen --forward-to localhost:8000/webhooks/stripe
  $ stripe trigger payment_intent.succeeded

- Method 2: Mock mode (signature verification skipped in LOCAL)
  - POST raw JSON to webhook endpoint for testing
"""

from __future__ import annotations

import json
import os

from billing_kit._log import logger
from billing_kit.external.stripe.handlers import (
    CheckoutHandler,
    InvoiceHandler,
    PaymentIntentHandler,
    SubscriptionHandler,
)
from billing_kit.utils.locks import WebhookLock

# Import stripe conditionally
try:
    import stripe

    STRIPE_AVAILABLE = True
except ImportError:
    stripe = None  # type: ignore
    STRIPE_AVAILABLE = False


class StripeWebhookService:
    """Service for processing Stripe webhook events.

    Handles:
    - Signature verification
    - Idempotency protection
    - Event routing to handlers
    """

    def __init__(self) -> None:
        """Initialize webhook service."""
        self._webhook_secret = os.getenv("STRIPE_WEBHOOK_SECRET")

        # Initialize handlers
        self._invoice_handler = InvoiceHandler()
        self._subscription_handler = SubscriptionHandler()
        self._checkout_handler = CheckoutHandler()
        self._payment_intent_handler = PaymentIntentHandler()

        # Event type to handler mapping
        self._handlers = {
            "invoice.paid": self._invoice_handler.handle_invoice_paid,
            "invoice.payment_failed": self._invoice_handler.handle_payment_failed,
            "customer.subscription.created": (self._subscription_handler.handle_subscription_created),
            "customer.subscription.updated": (self._subscription_handler.handle_subscription_updated),
            "customer.subscription.deleted": (self._subscription_handler.handle_subscription_deleted),
            "checkout.session.completed": (self._checkout_handler.handle_checkout_completed),
            "checkout.session.async_payment_succeeded": (self._checkout_handler.handle_checkout_completed),
            "checkout.session.async_payment_failed": (self._checkout_handler.handle_checkout_closed),
            "checkout.session.expired": (self._checkout_handler.handle_checkout_closed),
            "payment_intent.succeeded": (self._payment_intent_handler.handle_payment_intent_succeeded),
        }

    def _is_safe_to_skip_verification(self) -> bool:
        """Check if it's safe to skip webhook signature verification.

        Skip only with explicit local mode and no deployment or production
        marker. Missing configuration keeps signature verification enabled.

        Returns:
            True if safe to skip, False otherwise
        """
        declared = (
            os.getenv("BILLING_ENV") or os.getenv("ENV_MODE") or ""
        ).strip().lower()
        if declared != "local":
            return False

        production_values = {"prod", "production"}
        production_flag = {"1", "true", "yes", "on"}
        deployed = bool(os.getenv("FLY_APP_NAME", "").strip())
        declared_production = any(
            os.getenv(name, "").strip().lower() in production_values
            for name in ("ENVIRONMENT", "APP_ENV", "ENV_MODE")
        ) or os.getenv("POSTER_IT_PRODUCTION", "").strip().lower() in production_flag
        if deployed or declared_production:
            logger.error(
                "StripeWebhook: deployment or production marker detected, refusing to skip verification"
            )
            return False

        logger.warning(
            "StripeWebhook: LOCAL mode, skipping signature verification (development only)"
        )
        return True

    def _verify_signature(self, payload: bytes, signature: str | None) -> dict | None:
        """Verify webhook signature and parse the event.

        Returns:
            Parsed event dict or None if verification failed
        """
        # Check if we can skip verification (local dev only)
        if self._is_safe_to_skip_verification():
            try:
                return json.loads(payload)
            except Exception as e:
                logger.error("StripeWebhook: invalid JSON payload", error=str(e))
                return None

        # Production/dev mode: signature verification is mandatory
        if not self._webhook_secret:
            logger.error(
                "StripeWebhook: STRIPE_WEBHOOK_SECRET not configured, rejecting webhook"
            )
            return None

        if not signature:
            logger.error("StripeWebhook: missing signature header")
            return None

        if not STRIPE_AVAILABLE or not stripe:
            logger.error("StripeWebhook: stripe package not available")
            return None

        try:
            event = stripe.Webhook.construct_event(
                payload,
                signature,
                self._webhook_secret,
            )
            # construct_event returns a stripe.Event object; handlers work with
            # plain dicts. The signature over `payload` is already verified, so
            # parsing the raw bytes is safe and equivalent.
            return json.loads(payload)
        except stripe.error.SignatureVerificationError:
            logger.error("StripeWebhook: signature verification failed")
            return None
        except Exception as e:
            logger.error("StripeWebhook: event parsing failed", error=str(e))
            return None

    async def process_webhook(
        self,
        payload: bytes,
        signature: str | None = None,
    ) -> tuple[bool, str | None]:
        """Process a Stripe webhook event.

        This is the main entry point for webhook processing. It handles:
        1. Signature verification
        2. Idempotency checking
        3. Event routing to handlers
        4. Error handling and retry semantics

        Args:
            payload: Raw webhook payload bytes
            signature: Stripe-Signature header value

        Returns:
            Tuple of (success: bool, error_message: str | None)
        """
        # Verify signature and parse event
        event = self._verify_signature(payload, signature)
        if event is None:
            return False, "signature_verification_failed"

        event_id = event.get("id", "")
        event_type = event.get("type", "")

        logger.info(
            "StripeWebhook: processing event",
            event_id=event_id,
            event_type=event_type,
        )

        # Check idempotency - claim processing rights
        can_process, reason, claim_id = await WebhookLock.check_and_mark_processing(
            event_id=event_id,
            event_type=event_type,
            payload=event,
        )

        if not can_process:
            logger.info(
                "StripeWebhook: event skipped (idempotency)",
                event_id=event_id,
                event_type=event_type,
                reason=reason,
            )
            if reason == "already_completed":
                return True, None
            return False, f"temporary:{reason or 'claim_denied'}"
        assert claim_id is not None

        try:
            # Route to handler
            handler = self._handlers.get(event_type)

            if handler:
                await handler(event)
            else:
                # Unhandled event types are marked as completed to avoid
                # Stripe retry storms (Stripe sends many event types we
                # don't need to handle)
                logger.info(
                    "StripeWebhook: unhandled event type (consider adding handler if important)",
                    event_id=event_id,
                    event_type=event_type,
                )
                await WebhookLock.mark_completed(event_id, claim_id)
                return True, None

            # Mark as completed
            await WebhookLock.mark_completed(event_id, claim_id)
            logger.info(
                "StripeWebhook: event processed successfully",
                event_id=event_id,
                event_type=event_type,
            )
            return True, None

        except Exception as e:
            error_message = str(e)
            logger.error(
                "StripeWebhook: event processing failed",
                event_id=event_id,
                event_type=event_type,
                error=error_message,
            )
            await WebhookLock.mark_failed(event_id, claim_id, error_message)
            return False, error_message


# Singleton instance
stripe_webhook_service = StripeWebhookService()
