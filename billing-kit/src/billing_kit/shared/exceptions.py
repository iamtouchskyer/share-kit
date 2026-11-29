"""Custom exceptions for billing module.

Provides a structured exception hierarchy for better error handling
and clearer error categorization across the billing system.
"""


class BillingError(Exception):
    """Base exception for all billing-related errors."""


class InsufficientCreditsError(BillingError):
    """Raised when account has insufficient credits for an operation."""

    def __init__(self, account_id: str, required: float, available: float):
        self.account_id = account_id
        self.required = required
        self.available = available
        super().__init__(
            f"Insufficient credits for account {account_id}: "
            f"required {required}, available {available}"
        )


class AccountNotFoundError(BillingError):
    """Raised when a billing account doesn't exist."""

    def __init__(self, account_id: str):
        self.account_id = account_id
        super().__init__(f"Billing account not found: {account_id}")


class WebhookProcessingError(BillingError):
    """Raised when webhook processing fails.

    Attributes:
        retriable: Whether Stripe should retry this webhook
        event_id: The Stripe event ID that failed
    """

    def __init__(
        self,
        message: str,
        event_id: str | None = None,
        retriable: bool = True,
    ):
        super().__init__(message)
        self.event_id = event_id
        self.retriable = retriable


class WebhookDuplicateError(WebhookProcessingError):
    """Raised when a webhook event has already been processed."""

    def __init__(self, event_id: str):
        super().__init__(
            f"Webhook event already processed: {event_id}",
            event_id=event_id,
            retriable=False,
        )


class StripeRefundError(BillingError):
    """Raised when Stripe refund fails."""

    def __init__(self, message: str, payment_intent_id: str | None = None):
        super().__init__(message)
        self.payment_intent_id = payment_intent_id


class StripeSubscriptionError(BillingError):
    """Raised when Stripe subscription operation fails."""

    def __init__(self, message: str, subscription_id: str | None = None):
        super().__init__(message)
        self.subscription_id = subscription_id


class CreditOperationError(BillingError):
    """Raised when a credit operation fails."""

    def __init__(
        self,
        message: str,
        account_id: str | None = None,
        operation: str | None = None,
    ):
        super().__init__(message)
        self.account_id = account_id
        self.operation = operation


class IdempotencyError(BillingError):
    """Raised when an idempotent operation is attempted with a duplicate key."""

    def __init__(self, idempotency_key: str, operation: str):
        self.idempotency_key = idempotency_key
        self.operation = operation
        super().__init__(
            f"Duplicate operation detected: {operation} with key {idempotency_key}"
        )
