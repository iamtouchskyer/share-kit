"""Prometheus metrics for billing module.

Provides observability into billing operations:
- Credit operations (add, use, reset)
- Webhook processing
- Stripe API calls

All metric recording degrades to no-ops when prometheus_client is absent.
"""

from __future__ import annotations

from collections.abc import AsyncGenerator
from contextlib import asynccontextmanager
from time import perf_counter

from billing_kit._log import logger

# Import prometheus_client conditionally
try:
    from prometheus_client import Counter, Histogram

    PROMETHEUS_AVAILABLE = True
except ImportError:
    PROMETHEUS_AVAILABLE = False
    Counter = None  # type: ignore
    Histogram = None  # type: ignore


# =========================================================================
# Credit Operation Metrics
# =========================================================================

if PROMETHEUS_AVAILABLE:
    CREDIT_OPERATIONS_TOTAL = Counter(
        "billing_credit_operations_total",
        "Total credit operations",
        ["operation", "status"],  # operation: add, use, reset; status: success, failure
    )

    CREDIT_OPERATION_DURATION = Histogram(
        "billing_credit_operation_seconds",
        "Credit operation duration in seconds",
        ["operation"],
        buckets=[0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0],
    )

    CREDIT_AMOUNT = Histogram(
        "billing_credit_amount",
        "Credit amounts per operation",
        ["operation", "is_expiring"],
        buckets=[1, 5, 10, 25, 50, 100, 250, 500, 1000],
    )

# =========================================================================
# Webhook Metrics
# =========================================================================

if PROMETHEUS_AVAILABLE:
    WEBHOOK_EVENTS_TOTAL = Counter(
        "billing_webhook_events_total",
        "Total webhook events received",
        ["event_type", "status"],  # status: processed, skipped, failed
    )

    WEBHOOK_PROCESSING_DURATION = Histogram(
        "billing_webhook_processing_seconds",
        "Webhook processing duration in seconds",
        ["event_type"],
        buckets=[0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0],
    )

    WEBHOOK_RETRIES_TOTAL = Counter(
        "billing_webhook_retries_total",
        "Total webhook retry attempts",
        ["event_type"],
    )

# =========================================================================
# Stripe API Metrics
# =========================================================================

if PROMETHEUS_AVAILABLE:
    STRIPE_API_CALLS_TOTAL = Counter(
        "billing_stripe_api_calls_total",
        "Total Stripe API calls",
        ["operation", "status"],  # operation: refund, subscription, customer
    )

    STRIPE_API_DURATION = Histogram(
        "billing_stripe_api_seconds",
        "Stripe API call duration in seconds",
        ["operation"],
        buckets=[0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0],
    )


# =========================================================================
# Helper Functions
# =========================================================================


def record_credit_operation(
    operation: str,
    success: bool,
    duration_seconds: float,
    amount: float | None = None,
    is_expiring: bool = True,
) -> None:
    """Record a credit operation metric."""
    if not PROMETHEUS_AVAILABLE:
        return

    status = "success" if success else "failure"
    CREDIT_OPERATIONS_TOTAL.labels(operation=operation, status=status).inc()
    CREDIT_OPERATION_DURATION.labels(operation=operation).observe(duration_seconds)

    if amount is not None:
        is_exp_str = "true" if is_expiring else "false"
        CREDIT_AMOUNT.labels(operation=operation, is_expiring=is_exp_str).observe(amount)


def record_webhook_event(
    event_type: str,
    status: str,
    duration_seconds: float | None = None,
    is_retry: bool = False,
) -> None:
    """Record a webhook event metric."""
    if not PROMETHEUS_AVAILABLE:
        return

    WEBHOOK_EVENTS_TOTAL.labels(event_type=event_type, status=status).inc()

    if duration_seconds is not None:
        WEBHOOK_PROCESSING_DURATION.labels(event_type=event_type).observe(duration_seconds)

    if is_retry:
        WEBHOOK_RETRIES_TOTAL.labels(event_type=event_type).inc()


def record_stripe_api_call(
    operation: str,
    success: bool,
    duration_seconds: float,
) -> None:
    """Record a Stripe API call metric."""
    if not PROMETHEUS_AVAILABLE:
        return

    status = "success" if success else "failure"
    STRIPE_API_CALLS_TOTAL.labels(operation=operation, status=status).inc()
    STRIPE_API_DURATION.labels(operation=operation).observe(duration_seconds)


@asynccontextmanager
async def track_credit_operation(
    operation: str,
    amount: float | None = None,
    is_expiring: bool = True,
) -> AsyncGenerator[None, None]:
    """Context manager to track credit operation duration and status."""
    start = perf_counter()
    success = True
    try:
        yield
    except Exception:
        success = False
        raise
    finally:
        duration = perf_counter() - start
        record_credit_operation(
            operation=operation,
            success=success,
            duration_seconds=duration,
            amount=amount,
            is_expiring=is_expiring,
        )


@asynccontextmanager
async def track_webhook_processing(
    event_type: str,
    is_retry: bool = False,
) -> AsyncGenerator[None, None]:
    """Context manager to track webhook processing."""
    start = perf_counter()
    status = "processed"
    try:
        yield
    except Exception as e:
        status = "failed"
        logger.error(
            "BillingMetrics: webhook processing failed",
            event_type=event_type,
            error=str(e),
        )
        raise
    finally:
        duration = perf_counter() - start
        record_webhook_event(
            event_type=event_type,
            status=status,
            duration_seconds=duration,
            is_retry=is_retry,
        )


@asynccontextmanager
async def track_stripe_api(operation: str) -> AsyncGenerator[None, None]:
    """Context manager to track Stripe API calls."""
    start = perf_counter()
    success = True
    try:
        yield
    except Exception:
        success = False
        raise
    finally:
        duration = perf_counter() - start
        record_stripe_api_call(
            operation=operation,
            success=success,
            duration_seconds=duration,
        )
