"""Base payment provider abstraction.

Provides a common interface for payment providers (Stripe, RevenueCat, etc.).
This allows the billing system to support multiple payment providers
without changing the core logic.
"""

from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass
from decimal import Decimal
from enum import Enum

from billing_kit.config import BillingDefaults


class PaymentStatus(Enum):
    """Payment status enum."""

    PENDING = "pending"
    SUCCEEDED = "succeeded"
    FAILED = "failed"
    REFUNDED = "refunded"
    CANCELLED = "cancelled"


class SubscriptionStatus(Enum):
    """Subscription status enum."""

    ACTIVE = "active"
    TRIALING = "trialing"
    PAST_DUE = "past_due"
    CANCELLED = "cancelled"
    UNPAID = "unpaid"
    INCOMPLETE = "incomplete"
    PAUSED = "paused"


@dataclass
class SubscriptionInfo:
    """Subscription information from a payment provider."""

    subscription_id: str
    customer_id: str
    status: SubscriptionStatus
    price_id: str | None = None
    plan_type: str | None = None  # monthly, yearly
    current_period_start: int | None = None
    current_period_end: int | None = None
    cancel_at_period_end: bool = False
    metadata: dict | None = None


@dataclass
class RefundResult:
    """Result of a refund operation."""

    success: bool
    refund_id: str | None = None
    error: str | None = None
    amount_cents: int = 0


@dataclass
class CustomerInfo:
    """Customer information from a payment provider."""

    customer_id: str
    email: str | None = None
    name: str | None = None
    metadata: dict | None = None


class PaymentProvider(ABC):
    """Abstract base class for payment providers.

    Implementations should handle provider-specific logic while
    exposing a consistent interface to the billing system.
    """

    @property
    @abstractmethod
    def provider_name(self) -> str:
        """Return the provider name (e.g., 'stripe', 'revenuecat')."""

    @abstractmethod
    async def get_subscription(self, subscription_id: str) -> SubscriptionInfo | None:
        """Get subscription details by ID.

        Args:
            subscription_id: Provider-specific subscription ID

        Returns:
            SubscriptionInfo if found, None otherwise
        """

    @abstractmethod
    async def cancel_subscription(
        self,
        subscription_id: str,
        at_period_end: bool = True,
    ) -> bool:
        """Cancel a subscription.

        Args:
            subscription_id: Provider-specific subscription ID
            at_period_end: If True, cancel at end of current period

        Returns:
            True if successful
        """

    @abstractmethod
    async def create_refund(
        self,
        payment_id: str,
        amount_cents: int | None = None,
        reason: str | None = None,
        metadata: dict | None = None,
    ) -> RefundResult:
        """Create a refund for a payment.

        Args:
            payment_id: Provider-specific payment/charge ID
            amount_cents: Amount in cents (None for full refund)
            reason: Reason for refund
            metadata: Additional metadata

        Returns:
            RefundResult with success status and refund ID
        """

    @abstractmethod
    async def get_customer(self, customer_id: str) -> CustomerInfo | None:
        """Get customer details by ID.

        Args:
            customer_id: Provider-specific customer ID

        Returns:
            CustomerInfo if found, None otherwise
        """

    @abstractmethod
    async def verify_webhook_signature(
        self,
        payload: bytes,
        signature: str,
        secret: str,
    ) -> dict | None:
        """Verify webhook signature and parse event.

        Args:
            payload: Raw webhook payload
            signature: Signature header value
            secret: Webhook signing secret

        Returns:
            Parsed event dict if valid, None otherwise
        """

    def credits_to_amount_cents(self, credit_amount: Decimal) -> int:
        """Convert credits to payment amount in cents.

        Default implementation assumes 1 credit = 1 USD cent.
        Override if provider uses different currency/rate.

        Args:
            credit_amount: Amount in credits

        Returns:
            Amount in cents
        """
        dollars = float(credit_amount) / float(BillingDefaults.CREDITS_PER_DOLLAR)
        return int(dollars * BillingDefaults.CENTS_PER_DOLLAR)

    def amount_cents_to_credits(self, amount_cents: int) -> Decimal:
        """Convert payment amount in cents to credits.

        Args:
            amount_cents: Amount in cents

        Returns:
            Amount in credits
        """
        dollars = Decimal(amount_cents) / Decimal(BillingDefaults.CENTS_PER_DOLLAR)
        return dollars * BillingDefaults.CREDITS_PER_DOLLAR
