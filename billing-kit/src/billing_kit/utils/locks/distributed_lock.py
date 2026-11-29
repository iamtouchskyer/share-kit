"""PostgreSQL-based distributed lock."""

from __future__ import annotations

import asyncio
import uuid
from datetime import UTC, datetime

from billing_kit._log import logger
from billing_kit.config import BillingDefaults
from billing_kit.runtime import get_db


class DistributedLock:
    """PostgreSQL-based distributed lock.

    Uses database-level locking via RPC functions for
    distributed coordination across multiple workers.
    """

    def __init__(
        self,
        lock_key: str,
        timeout_seconds: int = BillingDefaults.DISTRIBUTED_LOCK_TIMEOUT_SECONDS,
        holder_id: str | None = None,
    ) -> None:
        """Initialize distributed lock.

        Args:
            lock_key: Unique key for the lock
            timeout_seconds: Lock timeout in seconds
            holder_id: Optional holder ID (auto-generated if not provided)
        """
        self.lock_key = lock_key
        self.timeout_seconds = timeout_seconds
        self.holder_id = holder_id or str(uuid.uuid4())
        self._acquired = False

    async def _get_client(self):
        """Get the async DB client."""
        return await get_db()

    async def acquire(
        self,
        wait: bool = False,
        wait_timeout: int = BillingDefaults.LOCK_WAIT_TIMEOUT_SECONDS,
        max_retries: int = BillingDefaults.LOCK_MAX_RETRIES,
    ) -> bool:
        """Acquire the lock.

        Args:
            wait: Whether to wait for the lock
            wait_timeout: Maximum wait time in seconds
            max_retries: Maximum number of retries on errors

        Returns:
            True if lock acquired, False otherwise
        """
        client = await self._get_client()
        start_time = datetime.now(UTC)
        error_retries = 0

        while True:
            try:
                acquired = await self._try_acquire(client)
                if acquired:
                    return True
                if not wait:
                    return False
                if self._wait_timed_out(start_time, wait_timeout):
                    return False
                await asyncio.sleep(BillingDefaults.LOCK_RETRY_DELAY_SECONDS)
            except Exception as e:
                error_retries += 1
                logger.error(
                    "DistributedLock: acquire error",
                    lock_key=self.lock_key,
                    error=str(e),
                    retry_count=error_retries,
                )
                if not wait or error_retries >= max_retries:
                    logger.warning(
                        "DistributedLock: max retries exceeded",
                        lock_key=self.lock_key,
                        retries=error_retries,
                    )
                    return False
                await asyncio.sleep(1)

    async def _try_acquire(self, client) -> bool:
        """Attempt a single lock acquisition."""
        result = await client.rpc(
            "acquire_distributed_lock",
            {
                "p_lock_key": self.lock_key,
                "p_holder_id": self.holder_id,
                "p_timeout_seconds": self.timeout_seconds,
            },
        ).execute()

        if result.data:
            self._acquired = True
            logger.debug(
                "DistributedLock: acquired",
                lock_key=self.lock_key,
                holder_id=self.holder_id,
            )
            return True

        logger.debug(
            "DistributedLock: acquire failed",
            lock_key=self.lock_key,
        )
        return False

    def _wait_timed_out(self, start_time: datetime, wait_timeout: int) -> bool:
        """Check if wait has timed out."""
        elapsed = (datetime.now(UTC) - start_time).total_seconds()
        if elapsed >= wait_timeout:
            logger.warning(
                "DistributedLock: acquire timeout",
                lock_key=self.lock_key,
                elapsed_seconds=elapsed,
            )
            return True
        return False

    async def release(self) -> bool:
        """Release the lock.

        Returns:
            True if released, False otherwise
        """
        if not self._acquired:
            return True

        try:
            client = await self._get_client()
            result = await client.rpc(
                "release_distributed_lock",
                {
                    "p_lock_key": self.lock_key,
                    "p_holder_id": self.holder_id,
                },
            ).execute()

            self._acquired = False
            logger.debug(
                "DistributedLock: released",
                lock_key=self.lock_key,
                holder_id=self.holder_id,
            )
            return result.data if result.data is not None else False

        except Exception as e:
            logger.error(
                "DistributedLock: release error",
                lock_key=self.lock_key,
                error=str(e),
            )
            return False

    async def __aenter__(self):
        """Async context manager entry."""
        acquired = await self.acquire(
            wait=True,
            wait_timeout=BillingDefaults.LOCK_WAIT_TIMEOUT_SECONDS,
        )
        if not acquired:
            raise RuntimeError(f"Failed to acquire lock: {self.lock_key}")
        return self

    async def __aexit__(self, exc_type, exc_val, exc_tb):
        """Async context manager exit."""
        await self.release()
