"""Environment mode detection for billing-kit.

Reads runtime mode from environment variables.
"""

from __future__ import annotations

import os
from enum import Enum


class EnvMode(str, Enum):
    """Runtime environment mode."""

    LOCAL = "local"
    DEV = "dev"
    STAGING = "staging"
    PRODUCTION = "production"


def env_mode() -> EnvMode:
    """Read the runtime environment mode.

    Checks BILLING_ENV first, then ENV_MODE. Defaults to LOCAL so
    developer machines get the permissive local behavior (e.g., Stripe
    key optional, webhook signature verification skippable).

    NOTE: Never set BILLING_ENV=local in production environments.
    """
    raw = (os.getenv("BILLING_ENV") or os.getenv("ENV_MODE") or "local").strip().lower()
    try:
        return EnvMode(raw)
    except ValueError:
        return EnvMode.LOCAL
