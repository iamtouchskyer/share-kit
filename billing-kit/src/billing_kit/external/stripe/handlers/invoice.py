"""Stripe invoice webhook handlers.

Handles invoice.paid and invoice.payment_failed events.
"""

from __future__ import annotations

from datetime import UTC, datetime

from billing_kit._log import logger
from billing_kit.config import TierConfig, get_tier_by_name, get_tier_by_price_id
from billing_kit.runtime import get_db


def _get_credit_manager():
    """Lazy import credit_manager to avoid circular imports."""
    from billing_kit.credits.manager import credit_manager

    return credit_manager


def invoice_subscription_id(invoice: dict) -> str | None:
    details = (invoice.get("parent") or {}).get("subscription_details") or {}
    value = invoice.get("subscription") or details.get("subscription")
    return value.get("id") if isinstance(value, dict) else value


def invoice_period(invoice: dict) -> tuple[int | None, int | None]:
    # The invoice header describes when items accrued. A recurring line
    # describes the service the customer just paid for.
    periods = []
    for line in (invoice.get("lines") or {}).get("data") or []:
        period = line.get("period") or {}
        start, end = period.get("start"), period.get("end")
        if start is None or end is None:
            continue
        price = invoice_line_price_id(line)
        if price and get_tier_by_price_id(price):
            return start, end
        periods.append((start, end))
    if len(periods) == 1:
        return periods[0]
    return invoice.get("period_start"), invoice.get("period_end")


def invoice_line_price_id(line: dict) -> str | None:
    price = line.get("price") or (line.get("pricing") or {}).get("price_details", {}).get("price")
    return price.get("id") if isinstance(price, dict) else price


class InvoiceHandler:
    """Handler for Stripe invoice events."""

    async def handle_invoice_paid(self, event: dict) -> None:
        """Grant a paid subscription invoice once."""
        invoice = event.get("data", {}).get("object", {})
        invoice_id = invoice.get("id")
        subscription_id = invoice_subscription_id(invoice)
        event_id = event.get("id")
        if not subscription_id:
            return
        if not invoice_id:
            raise RuntimeError("permanent:missing_invoice_id")
        client = await get_db()
        terminal = await client.from_("stripe_subscription_terminals").select(
            "subscription_id"
        ).eq("subscription_id", subscription_id).execute()
        if terminal.data:
            logger.info("InvoiceHandler: terminated subscription invoice ignored",
                        subscription_id=subscription_id, invoice_id=invoice_id)
            return
        period_start, period_end = invoice_period(invoice)
        if period_start is None or period_end is None:
            raise RuntimeError(f"permanent:missing_billing_period for subscription {subscription_id}")
        account_id = await self._get_account_id(subscription_id, invoice.get("customer"))
        if not account_id:
            raise RuntimeError(f"Could not resolve account_id for subscription {subscription_id}")
        if event_id:
            legacy = await client.from_("credit_ledger").select("id").eq(
                "account_id", account_id).eq("stripe_event_id", event_id).eq(
                "type", "renewal").execute()
            if legacy.data:
                return
        await self._grant_paid_invoice(invoice, account_id, subscription_id, period_end)

    async def _grant_paid_invoice(self, invoice: dict, account_id: str,
                                  subscription_id: str, period_end: int) -> None:
        tier = await self._get_tier_from_invoice(invoice)
        if not tier:
            raise RuntimeError(f"permanent:missing_tier for subscription {subscription_id}")
        lines = (invoice.get("lines") or {}).get("data") or []
        price_id = next(
            (price for line in lines if (price := invoice_line_price_id(line))),
            None,
        )
        result = await _get_credit_manager().apply_subscription_renewal(
            account_id=account_id,
            tier=tier.name,
            monthly_total=tier.monthly_credits,
            provider="stripe",
            product_id=price_id or f"tier:{tier.name}",
            transaction_id=invoice["id"],
            original_transaction_id=subscription_id,
            expires_at=datetime.fromtimestamp(int(period_end), UTC).isoformat(),
            idempotency_key=f"stripe_subscription:{subscription_id}:{invoice['id']}",
        )
        if not result.success:
            raise RuntimeError(f"Failed to grant credits: {result.error}")
        if result.duplicate:
            logger.info("InvoiceHandler: renewal already processed", account_id=account_id)
            return
        logger.info(
            "InvoiceHandler: credits granted",
            account_id=account_id,
            credits=float(tier.monthly_credits),
            tier=tier.name,
        )

    async def handle_payment_failed(self, event: dict) -> None:
        """Handle invoice.payment_failed event.

        Updates account payment status to failed.

        Args:
            event: Stripe event data
        """
        invoice = event.get("data", {}).get("object", {})
        subscription_id = invoice_subscription_id(invoice)
        customer_id = invoice.get("customer")
        event_id = event.get("id")

        if not subscription_id:
            logger.debug(
                "InvoiceHandler: no subscription for payment_failed, skipping",
                event_id=event_id,
            )
            return

        logger.info(
            "InvoiceHandler: processing payment_failed",
            event_id=event_id,
            subscription_id=subscription_id,
        )

        account_id = await self._get_account_id(subscription_id, customer_id)
        if not account_id:
            logger.warning(
                "InvoiceHandler: could not resolve account_id for payment_failed",
                subscription_id=subscription_id,
            )
            return

        # Update payment status
        client = await get_db()

        await (
            client.from_("credit_accounts")
            .update(
                {
                    "payment_status": "failed",
                    "last_payment_failure": datetime.now(UTC).isoformat(),
                    "updated_at": datetime.now(UTC).isoformat(),
                }
            )
            .eq("account_id", account_id)
            .eq("stripe_subscription_id", subscription_id)
            .execute()
        )

        logger.warning(
            "InvoiceHandler: payment failed, status updated",
            account_id=account_id,
            event_id=event_id,
        )

    async def _get_account_id(
        self,
        subscription_id: str,
        customer_id: str,
    ) -> str | None:
        """Resolve account_id from subscription or customer.

        First tries to find by subscription_id in credit_accounts.
        Falls back to customer metadata lookup.

        Args:
            subscription_id: Stripe subscription ID
            customer_id: Stripe customer ID

        Returns:
            account_id if found, None otherwise
        """
        client = await get_db()

        # Try by subscription_id
        result = (
            await client.from_("credit_accounts")
            .select("account_id")
            .eq("stripe_subscription_id", subscription_id)
            .execute()
        )

        if result.data:
            return result.data[0]["account_id"]

        # Fallback: Try by customer_id in account metadata
        # This requires a customer -> account mapping table or metadata
        logger.debug(
            "InvoiceHandler: subscription not found, trying customer lookup",
            subscription_id=subscription_id,
            customer_id=customer_id,
        )

        # For now, return None - actual implementation would
        # look up customer metadata or billing_customers table
        return None

    async def _get_tier_from_invoice(self, invoice: dict) -> TierConfig | None:
        """Extract tier from invoice line items or subscription metadata.

        Tries price_id lookup first, falls back to subscription metadata.tier
        if price_ids are not configured (e.g., env vars not set).

        Args:
            invoice: Stripe invoice object

        Returns:
            TierConfig if found, None otherwise
        """
        # Try to get tier from invoice line items via price_id
        lines = invoice.get("lines", {}).get("data", [])

        for line in lines:
            price_id = invoice_line_price_id(line)

            if price_id:
                tier = get_tier_by_price_id(price_id)
                if tier:
                    return tier

        # Fallback: Try to get tier from subscription metadata
        # Invoice may have subscription_details with metadata
        subscription_details = (invoice.get("parent") or {}).get("subscription_details") \
            or invoice.get("subscription_details") or {}
        metadata = subscription_details.get("metadata", {})
        tier_name = metadata.get("tier")
        fallback_used = False

        # Also check line item metadata as fallback
        if not tier_name:
            for line in lines:
                line_metadata = line.get("metadata", {})
                tier_name = line_metadata.get("tier")
                if tier_name:
                    fallback_used = True
                    break

        if tier_name:
            tier = get_tier_by_name(tier_name)
            logger.warning(
                "InvoiceHandler: tier resolved via metadata fallback",
                invoice_id=invoice.get("id"),
                subscription_id=invoice_subscription_id(invoice),
                fallback_source="line_item_metadata" if fallback_used else "subscription_metadata",
                tier=tier_name,
            )
            return tier

        return None
