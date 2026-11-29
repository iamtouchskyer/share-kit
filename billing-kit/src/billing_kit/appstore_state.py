"""Eight-state App Store purchase state machine (server-side parity).

Mirrors the Swift ``IAPPurchaseState`` in billing-kit/ios. Pending never
renders as failure; cancel is distinct from error; revoked and refunded are
distinct post-success states.
"""

from __future__ import annotations

from enum import StrEnum

TERMINAL_STATES = frozenset({"succeeded", "cancelled", "failed", "revoked", "refunded"})


class IAPPurchaseState(StrEnum):
    IDLE = "idle"
    PENDING = "pending"
    VERIFYING = "verifying"
    SUCCEEDED = "succeeded"
    CANCELLED = "cancelled"
    FAILED = "failed"
    REVOKED = "revoked"
    REFUNDED = "refunded"

    @property
    def is_terminal(self) -> bool:
        return self.value in TERMINAL_STATES

    @property
    def counts_as_failure(self) -> bool:
        """Only failed/cancelled are failures; pending/verifying are not."""
        return self in {IAPPurchaseState.FAILED, IAPPurchaseState.CANCELLED}
