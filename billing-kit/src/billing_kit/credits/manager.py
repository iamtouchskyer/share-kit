"""Credit Manager for atomic credit operations.

This module provides the CreditManager class for managing credits
using atomic SQL functions to ensure concurrency safety.

Credit System V2:
    - All credits are integers (1 USD = 100 credits)
    - Five credit types with priority: event > daily > monthly > purchased > free
    - Monthly credits track "used" instead of "remaining"

Key Design Decisions:
- OVERDRAFT POLICY: Overdraft is NOT allowed. When a user has insufficient
  credits, the operation returns 'insufficient_balance' error instead of
  allowing negative balance.

- FIVE-LAYER DEDUCTION: Credits are deducted in priority order:
  1. credits_event (marketing events, highest priority)
  2. credits_daily (daily refresh)
  3. credits_monthly (subscription monthly allocation)
  4. credits_purchased (user-bought credits)
  5. credits_free (promotional, lowest priority)

- ATOMIC OPERATIONS: All credit operations use PostgreSQL atomic functions
  to prevent race conditions in concurrent environments.
"""

from __future__ import annotations

from dataclasses import dataclass

from billing_kit._log import logger
from billing_kit.runtime import get_db
from billing_kit.shared.cache_utils import (
    get_cached_balance,
    invalidate_credit_cache,
    set_cached_balance,
)
from billing_kit.shared.models import (
    AddCreditsResult,
    BatchAddCreditsRequest,
    BatchAddCreditsResult,
    CreditBalance,
    DeductionResult,
)
from billing_kit.utils.idempotency import make_credit_idempotency_key


class CreditManager:
    """Manager for credit operations using atomic SQL functions.

    This class provides methods for:
    - Getting credit balance
    - Adding credits (event, free, or purchased)
    - Using credits (five-layer priority deduction)
    - Resetting monthly credits (for renewals)

    All operations use PostgreSQL atomic functions for concurrency safety.
    """

    @staticmethod
    def _parse_reset_response(data: dict, new_credits: int) -> AddCreditsResult:
        if data.get("duplicate"):
            return AddCreditsResult(success=True, duplicate=True)

        if not data.get("success"):
            return AddCreditsResult(
                success=False,
                error=data.get("error", "Unknown error"),
            )

        return AddCreditsResult(
            success=True,
            ledger_id=data.get("ledger_id"),
            new_balance=data.get("new_balance", 0),
            amount_added=new_credits,
        )

    async def _get_client(self):
        """Get the async DB client."""
        return await get_db()

    async def get_balance(
        self,
        account_id: str,
        use_cache: bool = True,
    ) -> CreditBalance:
        """Get credit balance for an account.

        Args:
            account_id: The account ID
            use_cache: Whether to use cached balance (default True)

        Returns:
            CreditBalance with breakdown (all values are integers)
        """
        # Try cache first if enabled
        if use_cache:
            cached = await get_cached_balance(account_id)
            if cached:
                logger.debug(
                    "CreditManager: cache hit",
                    account_id=account_id,
                )
                return CreditBalance(
                    total=int(cached.get("total", 0)),
                    event=int(cached.get("event", 0)),
                    daily=int(cached.get("daily", 0)),
                    monthly_used=int(cached.get("monthly_used", 0)),
                    monthly_total=int(cached.get("monthly_total", 0)),
                    purchased=int(cached.get("purchased", 0)),
                    free=int(cached.get("free", 0)),
                    tier=cached.get("tier", "free"),
                    provider=cached.get("provider", "stripe"),
                )

        # Fetch from database
        client = await self._get_client()

        result = (
            await client.from_("credit_accounts")
            .select(
                "balance, credits_event, credits_daily, credits_monthly_used, "
                "credits_monthly_total, credits_purchased, credits_free, "
                "tier, provider, stripe_customer_id"
            )
            .eq("account_id", account_id)
            .execute()
        )

        if result.data:
            data = result.data[0]
            balance = CreditBalance(
                total=int(data.get("balance", 0)),
                event=int(data.get("credits_event", 0)),
                daily=int(data.get("credits_daily", 0)),
                monthly_used=int(data.get("credits_monthly_used", 0)),
                monthly_total=int(data.get("credits_monthly_total", 0)),
                purchased=int(data.get("credits_purchased", 0)),
                free=int(data.get("credits_free", 0)),
                tier=data.get("tier", "free"),
                provider=data.get("provider", "stripe"),
                stripe_customer_id=data.get("stripe_customer_id"),
            )

            # Cache the result (excluding stripe_customer_id for security)
            await set_cached_balance(
                account_id,
                {
                    "total": balance.total,
                    "event": balance.event,
                    "daily": balance.daily,
                    "monthly_used": balance.monthly_used,
                    "monthly_total": balance.monthly_total,
                    "purchased": balance.purchased,
                    "free": balance.free,
                    "tier": balance.tier,
                    "provider": balance.provider,
                },
            )

            return balance

        # Account not found, return zero balance
        return CreditBalance(
            total=0,
            event=0,
            daily=0,
            monthly_used=0,
            monthly_total=0,
            purchased=0,
            free=0,
            tier="free",
            provider="stripe",
        )

    async def ensure_account(self, account_id: str, tier: str = "free") -> None:
        """Create the credit_accounts row if absent (idempotent).

        Shared can-run and checkout paths call this before a first balance
        read. Custom host paths must do the same: daily refresh skips missing
        accounts and get_balance otherwise returns zero.
        """
        db = await get_db()
        await (
            db.from_("credit_accounts")
            .upsert(
                {"account_id": account_id, "tier": tier},
                on_conflict="account_id",
                ignore_duplicates=True,
            )
            .execute()
        )

    async def add_credits(
        self,
        account_id: str,
        amount: int,
        credit_type: str = "purchased",
        description: str = "Credit added",
        ledger_type: str | None = None,
        stripe_event_id: str | None = None,
    ) -> AddCreditsResult:
        """Add credits using atomic SQL function.

        Args:
            account_id: Account to add credits to
            amount: Amount to add (integer credits)
            credit_type: Type of credit: 'event', 'free', or 'purchased' (default)
            description: Description for ledger
            ledger_type: Transaction type for ledger (default "purchase")
            stripe_event_id: Optional Stripe event ID

        Returns:
            AddCreditsResult with operation details
        """
        amount = int(amount)
        if amount <= 0:
            return AddCreditsResult(
                success=False,
                error=f"Amount must be positive, got {amount}",
            )

        if credit_type not in ("event", "free", "purchased"):
            return AddCreditsResult(
                success=False,
                error=f"Invalid credit_type: {credit_type}",
            )

        try:
            client = await self._get_client()
        except Exception as e:
            logger.error(
                "CreditManager: database connection failed",
                account_id=account_id,
                error=str(e),
            )
            return AddCreditsResult(success=False, error="Database unavailable")

        # Generate idempotency key
        idempotency_key = make_credit_idempotency_key(
            account_id,
            "add_credits",
            str(amount),
            description,
            sequence=stripe_event_id or None,
        )

        try:
            result = await client.rpc(
                "atomic_add_credits",
                {
                    "p_account_id": account_id,
                    "p_amount": amount,
                    "p_credit_type": credit_type,
                    "p_description": description,
                    "p_type": ledger_type or "purchase",
                    "p_stripe_event_id": stripe_event_id,
                    "p_idempotency_key": idempotency_key,
                },
            ).execute()

            if result.data:
                data = result.data

                if not data.get("success", True):
                    return AddCreditsResult(
                        success=False,
                        error=data.get("error", "Unknown error"),
                    )

                await invalidate_credit_cache(account_id)

                logger.info(
                    "CreditManager: credits added",
                    account_id=account_id,
                    amount=amount,
                    credit_type=credit_type,
                    duplicate=data.get("duplicate", False),
                )

                return AddCreditsResult(
                    success=True,
                    ledger_id=data.get("ledger_id"),
                    new_balance=data.get("new_balance", 0),
                    amount_added=amount,
                    duplicate=data.get("duplicate", False),
                )

            return AddCreditsResult(
                success=False,
                error="No data returned from atomic function",
            )

        except Exception as e:
            logger.error(
                "CreditManager: add credits failed",
                account_id=account_id,
                error=str(e),
            )
            return AddCreditsResult(
                success=False,
                error=str(e),
            )

    async def use_credits(
        self,
        account_id: str,
        amount: int,
        description: str = "Credit used",
        thread_id: str | None = None,
        message_id: str | None = None,
    ) -> DeductionResult:
        """Use credits with five-layer priority deduction.

        Deduction priority:
        1. credits_event (highest priority)
        2. credits_daily
        3. credits_monthly (monthly_used is incremented)
        4. credits_purchased
        5. credits_free (lowest priority)

        POLICY: Overdraft is NOT allowed. If insufficient balance, returns
        error with 'insufficient_balance'.

        Args:
            account_id: Account to deduct from
            amount: Amount to deduct (integer credits)
            description: Description for ledger
            thread_id: Optional thread ID for tracking
            message_id: Optional message ID for tracking

        Returns:
            DeductionResult with operation details
        """
        client = await self._get_client()
        amount = int(amount)

        # Generate idempotency key
        # Use message_id as sequence when available to ensure dedup works
        # regardless of time bucket (important for realtime + batch billing)
        idempotency_key = make_credit_idempotency_key(
            account_id,
            "use_credits",
            str(amount),
            thread_id or "",
            sequence=message_id if message_id else None,
        )

        try:
            result = await client.rpc(
                "atomic_use_credits",
                {
                    "p_account_id": account_id,
                    "p_amount": amount,
                    "p_description": description,
                    "p_thread_id": thread_id,
                    "p_message_id": message_id,
                    "p_idempotency_key": idempotency_key,
                },
            ).execute()

            if result.data:
                data = result.data

                if not data.get("success"):
                    return DeductionResult(
                        success=False,
                        error=data.get("error", "Unknown error"),
                    )

                await invalidate_credit_cache(account_id)

                logger.info(
                    "CreditManager: credits used",
                    account_id=account_id,
                    amount=amount,
                    new_balance=data.get("new_balance"),
                    duplicate=data.get("duplicate", False),
                )

                # On replay the server returns the original split; never
                # substitute the requested amount or zero buckets.
                return DeductionResult(
                    success=True,
                    ledger_id=data.get("ledger_id"),
                    new_balance=data.get("new_balance", 0),
                    amount_deducted=int(data.get("amount_deducted", amount) or amount),
                    from_event=data.get("from_event", 0),
                    from_daily=data.get("from_daily", 0),
                    from_monthly=data.get("from_monthly", 0),
                    from_purchased=data.get("from_purchased", 0),
                    from_free=data.get("from_free", 0),
                    duplicate=data.get("duplicate", False),
                )

            return DeductionResult(
                success=False,
                error="No data returned from atomic function",
            )

        except Exception as e:
            logger.error(
                "CreditManager: use credits failed",
                account_id=account_id,
                error=str(e),
            )
            return DeductionResult(
                success=False,
                error=str(e),
            )

    async def refund_credits(
        self,
        account_id: str,
        *,
        from_event: int = 0,
        from_daily: int = 0,
        from_monthly: int = 0,
        from_purchased: int = 0,
        from_free: int = 0,
        description: str = "Credit refund",
        idempotency_key: str,
    ) -> AddCreditsResult:
        """Restore a deduction to the exact buckets it came from."""
        client = await self._get_client()
        try:
            result = await client.rpc(
                "atomic_refund_credits",
                {
                    "p_account_id": account_id,
                    "p_from_event": int(from_event),
                    "p_from_daily": int(from_daily),
                    "p_from_monthly": int(from_monthly),
                    "p_from_purchased": int(from_purchased),
                    "p_from_free": int(from_free),
                    "p_description": description,
                    "p_idempotency_key": idempotency_key,
                },
            ).execute()
            data = (result.data or {}) if result else {}
            if data.get("duplicate"):
                return AddCreditsResult(success=True, duplicate=True)
            if not data.get("success"):
                return AddCreditsResult(
                    success=False,
                    error=data.get("error", "Unknown error"),
                )
            await invalidate_credit_cache(account_id)
            return AddCreditsResult(
                success=True,
                ledger_id=data.get("ledger_id"),
                new_balance=data.get("new_balance", 0),
                amount_added=data.get("amount_added", 0),
            )
        except Exception as e:
            logger.error(
                "CreditManager: credit refund failed",
                account_id=account_id,
                error=str(e),
            )
            return AddCreditsResult(success=False, error=str(e))

    async def grant_appstore_credits(
        self,
        account_id: str,
        *,
        app_account_token: str,
        environment: str,
        credits: int,
        transaction_id: str,
        product_id: str,
        description: str,
    ) -> AddCreditsResult:
        """Grant a consumable once globally, bound to one app account."""
        client = await self._get_client()
        try:
            result = await client.rpc(
                "atomic_grant_appstore_credits",
                {
                    "p_account_id": account_id,
                    "p_app_account_token": app_account_token,
                    "p_environment": environment,
                    "p_credits": int(credits),
                    "p_transaction_id": transaction_id,
                    "p_product_id": product_id,
                    "p_description": description,
                },
            ).execute()
            data = (result.data or {}) if result else {}
            if data.get("duplicate"):
                return AddCreditsResult(success=True, duplicate=True)
            if not data.get("success"):
                return AddCreditsResult(
                    success=False,
                    error=data.get("error", "Unknown error"),
                )
            await invalidate_credit_cache(account_id)
            return AddCreditsResult(
                success=True,
                ledger_id=data.get("ledger_id"),
                new_balance=data.get("new_balance", 0),
                amount_added=int(credits),
            )
        except Exception as e:
            logger.error(
                "CreditManager: App Store credit grant failed",
                account_id=account_id,
                error=str(e),
            )
            return AddCreditsResult(success=False, error=str(e))

    async def refund_appstore_credits(
        self,
        *,
        notification_uuid: str,
        environment: str,
        transaction_id: str,
        original_transaction_id: str,
        refund_credits: int,
        kind: str = "REFUND",
        description: str = "App Store refund",
        account_id: str | None = None,
    ) -> AddCreditsResult:
        """Apply one App Store refund decision through atomic SQL.

        The durable guarantees live in the database, not in this call:
        the notification UUID is claimed once globally (Apple's redelivery
        and process retries return the recorded decision with
        ``duplicate=True``), the credited amount and account binding come
        from the original purchase row (looked up by
        ``original_transaction_id``, never from the notification's
        self-reported values), the rollback takes from the exact bucket the
        grant credited (``credits_purchased``), and a shortfall persists a
        debt row in the SAME transaction — durable and retryable via
        ``atomic_settle_appstore_debt``, never a log line.

        ``account_id`` is a cache-invalidation hint only; the RPC's account
        binding is the purchase row's, verified in the transaction.

        Returns AddCreditsResult with ``duplicate=True`` for redelivery;
        the refund decision itself is the RPC's ``decision`` field, carried
        on the result for the caller via ``error=None, success=True``.
        """
        client = await self._get_client()
        try:
            result = await client.rpc(
                "atomic_refund_appstore_credits",
                {
                    "p_notification_uuid": notification_uuid,
                    "p_environment": environment,
                    "p_transaction_id": transaction_id,
                    "p_original_transaction_id": original_transaction_id,
                    "p_refund_credits": int(refund_credits),
                    "p_kind": kind,
                    "p_description": description,
                },
            ).execute()
            data = (result.data or {}) if result else {}
            if not data.get("success"):
                return AddCreditsResult(
                    success=False,
                    error=data.get("error", "Unknown error"),
                )
            if data.get("duplicate"):
                return AddCreditsResult(success=True, duplicate=True)
            if account_id:
                await invalidate_credit_cache(account_id)
            return AddCreditsResult(
                success=True,
                ledger_id=data.get("decision"),
                new_balance=int(data.get("new_balance", 0) or 0),
                amount_added=int(data.get("debt_amount", 0) or 0),
            )
        except Exception as e:
            logger.error(
                "CreditManager: App Store refund failed",
                notification_uuid=notification_uuid,
                error=str(e),
            )
            return AddCreditsResult(success=False, error=str(e))

    async def expire_daily_credits(self, account_id: str) -> AddCreditsResult:
        """Run the atomic rolling seven-day expiry RPC for one account."""
        client = await self._get_client()
        try:
            result = await client.rpc(
                "atomic_expire_daily_credits",
                {"p_account_id": account_id},
            ).execute()
            data = (result.data or {}) if result else {}
            if data.get("duplicate"):
                return AddCreditsResult(success=True, duplicate=True)
            if not data.get("success"):
                return AddCreditsResult(
                    success=False,
                    error=data.get("error", "Unknown error"),
                )
            await invalidate_credit_cache(account_id)
            return AddCreditsResult(
                success=True,
                new_balance=data.get("new_balance", 0),
                amount_added=data.get("expired", 0),
            )
        except Exception as e:
            logger.error(
                "CreditManager: daily expiry failed",
                account_id=account_id,
                error=str(e),
            )
            return AddCreditsResult(success=False, error=str(e))

    async def apply_subscription_renewal(
        self,
        account_id: str,
        *,
        tier: str,
        monthly_total: int,
        provider: str,
        product_id: str,
        transaction_id: str,
        original_transaction_id: str,
        expires_at: str | None,
        idempotency_key: str,
        environment: str | None = None,
        app_account_token: str | None = None,
    ) -> AddCreditsResult:
        """Apply a verified subscription transaction through atomic SQL."""
        client = await self._get_client()
        try:
            result = await client.rpc(
                "atomic_apply_subscription_renewal",
                {
                    "p_account_id": account_id,
                    "p_tier": tier,
                    "p_monthly_total": int(monthly_total),
                    "p_provider": provider,
                    "p_product_id": product_id,
                    "p_transaction_id": transaction_id,
                    "p_original_transaction_id": original_transaction_id,
                    "p_expires_at": expires_at,
                    "p_idempotency_key": idempotency_key,
                    "p_environment": environment,
                    "p_app_account_token": app_account_token,
                },
            ).execute()
            data = (result.data or {}) if result else {}
            if data.get("duplicate"):
                return AddCreditsResult(success=True, duplicate=True)
            if not data.get("success"):
                return AddCreditsResult(
                    success=False,
                    error=data.get("error", "Unknown error"),
                )
            await invalidate_credit_cache(account_id)
            return AddCreditsResult(
                success=True,
                ledger_id=data.get("ledger_id"),
                new_balance=data.get("new_balance", 0),
                amount_added=int(monthly_total),
            )
        except Exception as e:
            logger.error(
                "CreditManager: subscription renewal failed",
                account_id=account_id,
                error=str(e),
            )
            return AddCreditsResult(success=False, error=str(e))

    async def reset_monthly_credits(
        self,
        account_id: str,
        monthly_total: int,
        description: str = "Monthly credit renewal",
        stripe_event_id: str | None = None,
    ) -> AddCreditsResult:
        """Reset monthly credits for billing cycle renewal.

        Resets monthly_used to 0 and sets new monthly_total.

        Args:
            account_id: Account to reset
            monthly_total: New monthly allocation (integer credits)
            description: Description for ledger
            stripe_event_id: Optional Stripe event ID

        Returns:
            AddCreditsResult with operation details
        """
        client = await self._get_client()
        monthly_total = int(monthly_total)

        try:
            result = await client.rpc(
                "atomic_reset_monthly_credits",
                {
                    "p_account_id": account_id,
                    "p_monthly_total": monthly_total,
                    "p_description": description,
                    "p_stripe_event_id": stripe_event_id,
                },
            ).execute()

            if result.data:
                parsed = self._parse_reset_response(result.data, monthly_total)

                if parsed.success and not parsed.duplicate:
                    await invalidate_credit_cache(account_id)
                    logger.info(
                        "CreditManager: monthly credits reset",
                        account_id=account_id,
                        monthly_total=monthly_total,
                        new_balance=parsed.new_balance,
                    )

                return parsed

            return AddCreditsResult(
                success=False,
                error="No data returned from atomic function",
            )

        except Exception as e:
            logger.error(
                "CreditManager: reset monthly credits failed",
                account_id=account_id,
                error=str(e),
            )
            return AddCreditsResult(
                success=False,
                error=str(e),
            )

    async def update_stripe_customer_id(
        self,
        account_id: str,
        customer_id: str,
    ) -> bool:
        """Update stripe_customer_id for an account.

        Args:
            account_id: The account ID
            customer_id: The Stripe customer ID

        Returns:
            True if update succeeded, False otherwise
        """
        try:
            client = await self._get_client()

            result = (
                await client.from_("credit_accounts")
                .update({"stripe_customer_id": customer_id})
                .eq("account_id", account_id)
                .execute()
            )

            if result.data:
                await invalidate_credit_cache(account_id)
                logger.info(
                    "CreditManager: stripe_customer_id updated",
                    account_id=account_id,
                    customer_id=customer_id,
                )
                return True

            logger.warning(
                "CreditManager: no account found to update",
                account_id=account_id,
            )
            return False

        except Exception as e:
            logger.error(
                "CreditManager: update stripe_customer_id failed",
                account_id=account_id,
                error=str(e),
            )
            return False

    async def batch_add_credits(
        self,
        operations: list[BatchAddCreditsRequest],
    ) -> BatchAddCreditsResult:
        """Add credits to multiple accounts in batch.

        Each operation is processed independently. If one fails,
        others will still be attempted.

        For very large batches (>100 operations), consider running
        in smaller chunks to avoid timeout issues.

        Args:
            operations: List of BatchAddCreditsRequest

        Returns:
            BatchAddCreditsResult with individual results
        """
        results: list[AddCreditsResult] = []
        successful = 0
        failed = 0

        for op in operations:
            result = await self.add_credits(
                account_id=op.account_id,
                amount=op.amount,
                credit_type=op.credit_type,
                description=op.description,
            )

            results.append(result)
            if result.success:
                successful += 1
            else:
                failed += 1

        logger.info(
            "CreditManager: batch add credits completed",
            total=len(operations),
            successful=successful,
            failed=failed,
        )

        return BatchAddCreditsResult(
            total_operations=len(operations),
            successful=successful,
            failed=failed,
            results=results,
        )


# Singleton instance
credit_manager = CreditManager()


@dataclass
class HoldResult:
    """Outcome of reserving credits without moving money."""

    success: bool
    hold_id: str | None = None
    amount: int = 0
    from_event: int = 0
    from_daily: int = 0
    from_monthly: int = 0
    from_purchased: int = 0
    from_free: int = 0
    error: str | None = None
    duplicate: bool = False

    @property
    def breakdown(self) -> dict[str, int]:
        return {
            "from_event": self.from_event,
            "from_daily": self.from_daily,
            "from_monthly": self.from_monthly,
            "from_purchased": self.from_purchased,
            "from_free": self.from_free,
        }


class CreditHolds:
    """Reserve capacity, then capture on success or release on failure.

    A hold does not touch the balance. `atomic_use_credits` subtracts active
    holds from available credit, so a direct spend cannot consume reserved
    money. This is the only placement that constrains every consumer of the
    shared ledger.
    """

    async def hold(
        self,
        account_id: str,
        amount: int,
        *,
        description: str = "Credit hold",
        idempotency_key: str | None = None,
        ttl_seconds: int = 1800,
        client=None,
    ) -> HoldResult:
        from billing_kit.credits.manager import credit_manager

        client = client or await credit_manager._get_client()
        result = await client.rpc(
            "atomic_hold_credits",
            {
                "p_account_id": account_id,
                "p_amount": int(amount),
                "p_description": description,
                "p_idempotency_key": idempotency_key,
                "p_ttl_seconds": int(ttl_seconds),
            },
        ).execute()
        data = (result.data or {}) if result else {}
        if not data.get("success"):
            return HoldResult(
                success=False,
                error=data.get("error", "hold failed"),
                amount=0,
            )
        return HoldResult(
            success=True,
            hold_id=str(data.get("hold_id") or ""),
            amount=int(data.get("amount") or amount),
            from_event=int(data.get("from_event") or 0),
            from_daily=int(data.get("from_daily") or 0),
            from_monthly=int(data.get("from_monthly") or 0),
            from_purchased=int(data.get("from_purchased") or 0),
            from_free=int(data.get("from_free") or 0),
            duplicate=bool(data.get("duplicate")),
        )

    async def capture(self, hold_id: str, *, amount: int | None = None, description: str = "Credit used", client=None) -> DeductionResult:
        from billing_kit.credits.manager import credit_manager

        client = client or await credit_manager._get_client()
        params = {"p_hold_id": hold_id, "p_description": description}
        rpc_name = "atomic_capture_hold"
        if amount is not None:
            params["p_amount"] = int(amount)
            rpc_name = "atomic_capture_hold_amount"
        result = await client.rpc(
            rpc_name, params,
        ).execute()
        data = (result.data or {}) if result else {}
        if not data.get("success"):
            return DeductionResult(success=False, error=data.get("error", "capture failed"))
        await invalidate_credit_cache_by_hold(client, hold_id)
        return DeductionResult(
            success=True,
            ledger_id=data.get("ledger_id"),
            new_balance=int(data.get("new_balance") or 0),
            amount_deducted=int(data.get("amount") or 0),
            from_event=int(data.get("from_event") or 0),
            from_daily=int(data.get("from_daily") or 0),
            from_monthly=int(data.get("from_monthly") or 0),
            from_purchased=int(data.get("from_purchased") or 0),
            from_free=int(data.get("from_free") or 0),
            duplicate=bool(data.get("duplicate")),
        )

    async def release(self, hold_id: str, client=None) -> bool:
        from billing_kit.credits.manager import credit_manager

        client = client or await credit_manager._get_client()
        result = await client.rpc("atomic_release_hold", {"p_hold_id": hold_id}).execute()
        data = (result.data or {}) if result else {}
        return bool(data.get("success"))


async def invalidate_credit_cache_by_hold(client, hold_id: str) -> None:
    """Best-effort cache invalidation after a capture."""
    try:
        result = await client.table("credit_holds").select("account_id").eq("id", hold_id).execute()
        rows = result.data or []
        if rows:
            await invalidate_credit_cache(rows[0]["account_id"])
    except Exception:  # pragma: no cover - cache is not correctness-critical
        return
