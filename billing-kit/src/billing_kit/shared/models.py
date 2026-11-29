"""Billing data models and enums.

Credit System V2:
    - All credits are integers (1 USD = 100 credits)
    - Five credit types with priority: event > daily > monthly > purchased > free
    - Monthly credits track "used" instead of "remaining"
"""

from dataclasses import dataclass
from datetime import datetime
from enum import Enum


class BillingProvider(str, Enum):
    """Payment provider enum."""

    STRIPE = "stripe"
    REVENUECAT = "revenuecat"
    MANUAL = "manual"


@dataclass
class CreditBalance:
    """Credit balance breakdown.

    All values are integers (1 USD = 100 credits).

    Credit types (deduction priority order):
        1. event: Marketing event credits (highest priority)
        2. daily: Daily refresh credits
        3. monthly: Subscription monthly credits (total - used)
        4. purchased: Credits bought by user
        5. free: Promotional credits (lowest priority)
    """

    total: int
    event: int = 0
    daily: int = 0
    monthly_used: int = 0
    monthly_total: int = 0
    purchased: int = 0
    free: int = 0
    tier: str = "free"
    provider: str = "stripe"
    stripe_customer_id: str | None = None

    @property
    def monthly_remaining(self) -> int:
        """Get remaining monthly credits."""
        return max(self.monthly_total - self.monthly_used, 0)


@dataclass
class DeductionResult:
    """Result of a credit deduction operation.

    All amounts are integers (1 USD = 100 credits).
    """

    success: bool
    ledger_id: str | None = None
    new_balance: int = 0
    amount_deducted: int = 0
    from_event: int = 0
    from_daily: int = 0
    from_monthly: int = 0
    from_purchased: int = 0
    from_free: int = 0
    error: str | None = None
    duplicate: bool = False


@dataclass
class AddCreditsResult:
    """Result of an add credits operation.

    All amounts are integers (1 USD = 100 credits).
    """

    success: bool
    ledger_id: str | None = None
    new_balance: int = 0
    amount_added: int = 0
    error: str | None = None
    duplicate: bool = False


@dataclass
class WebhookEventStatus:
    """Webhook event processing status."""

    event_id: str
    status: str  # pending, processing, completed, failed
    processed_at: datetime | None = None
    error_message: str | None = None
    retry_count: int = 0


# Admin API Models


@dataclass
class AdminCreditAdjustment:
    """Result of an admin credit adjustment.

    All amounts are integers (1 USD = 100 credits).
    """

    success: bool
    new_balance: int = 0
    adjustment_amount: int = 0
    credit_type: str = "purchased"  # event, free, purchased
    ledger_id: str | None = None
    error: str | None = None
    duplicate_prevented: bool = False


@dataclass
class UserBillingSummary:
    """User billing summary for admin view.

    All credit amounts are integers (1 USD = 100 credits).
    """

    account_id: str
    tier: str
    balance: int
    credits_event: int
    credits_daily: int
    credits_monthly_used: int
    credits_monthly_total: int
    credits_purchased: int
    credits_free: int
    stripe_subscription_id: str | None
    stripe_subscription_status: str | None
    payment_status: str
    provider: str
    created_at: datetime | None = None
    updated_at: datetime | None = None


@dataclass
class CreditTransaction:
    """Credit transaction record.

    All amounts are integers (1 USD = 100 credits).
    """

    id: str
    account_id: str
    amount: int
    balance_after: int
    type: str
    description: str
    created_at: datetime
    stripe_event_id: str | None = None
    metadata: dict | None = None


# Batch Operation Models


@dataclass
class BatchAddCreditsRequest:
    """Request for a single batch add credits operation.

    Amount is integer (1 USD = 100 credits).
    """

    account_id: str
    amount: int
    credit_type: str = "purchased"  # event, free, purchased
    description: str = "Batch credit added"


@dataclass
class BatchAddCreditsResult:
    """Result of batch add credits operation."""

    total_operations: int
    successful: int
    failed: int
    results: list[AddCreditsResult]

    @property
    def all_successful(self) -> bool:
        """Check if all operations succeeded."""
        return self.failed == 0
