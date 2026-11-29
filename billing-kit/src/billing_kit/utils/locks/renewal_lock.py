"""Lock helper for renewal processing."""

from __future__ import annotations

from billing_kit._log import logger
from billing_kit.runtime import get_db
from billing_kit.utils.locks.distributed_lock import DistributedLock


class RenewalLock:
    """Lock helper for renewal processing."""

    @staticmethod
    def for_renewal(account_id: str, period_start: int) -> DistributedLock:
        """Create a lock for renewal processing.

        Args:
            account_id: Account ID
            period_start: Period start timestamp

        Returns:
            DistributedLock instance
        """
        lock_key = f"renewal:{account_id}:{period_start}"
        return DistributedLock(lock_key, timeout_seconds=300)

    @staticmethod
    async def check_already_processed(
        account_id: str,
        period_start: int,
    ) -> bool:
        """Check if renewal was already processed.

        Args:
            account_id: Account ID
            period_start: Period start timestamp

        Returns:
            True if already processed
        """
        client = await get_db()

        try:
            result = await client.rpc(
                "check_renewal_already_processed",
                {
                    "p_account_id": account_id,
                    "p_period_start": period_start,
                },
            ).execute()

            return bool(result.data)

        except Exception as e:
            logger.error(
                "RenewalLock: check error",
                account_id=account_id,
                period_start=period_start,
                error=str(e),
            )
            return False

    @staticmethod
    async def mark_processed(
        account_id: str,
        period_start: int,
        period_end: int,
        subscription_id: str,
        credits_granted: float,
        processed_by: str,
        stripe_event_id: str | None = None,
    ) -> bool:
        """Mark renewal as processed. Returns True if marked successfully."""
        client = await get_db()

        try:
            await (
                client.from_("renewal_processing")
                .insert(
                    {
                        "account_id": account_id,
                        "period_start": period_start,
                        "period_end": period_end,
                        "subscription_id": subscription_id,
                        "credits_granted": credits_granted,
                        "processed_by": processed_by,
                        "stripe_event_id": stripe_event_id,
                    }
                )
                .execute()
            )

            logger.info(
                "RenewalLock: marked processed",
                account_id=account_id,
                period_start=period_start,
                credits_granted=credits_granted,
            )
            return True

        except Exception as e:
            logger.error(
                "RenewalLock: mark processed error",
                account_id=account_id,
                error=str(e),
            )
            return False
