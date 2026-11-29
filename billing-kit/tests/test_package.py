"""Tests for package structure and data models."""

import pytest


def test_top_level_imports():
    import billing_kit

    for name in [
        "BillingDefaults",
        "TierConfig",
        "register_tiers",
        "load_tiers",
        "load_tiers_from_env",
        "load_tiers_from_db",
        "get_tier_by_name",
        "get_tier_by_price_id",
        "get_db",
        "get_cache",
        "reset",
    ]:
        assert hasattr(billing_kit, name), f"missing export: {name}"


def test_subpackage_imports():
    from billing_kit import credits, external, shared
    from billing_kit.utils.locks import DistributedLock, RenewalLock, WebhookLock

    assert hasattr(credits, "credit_manager")
    assert hasattr(external, "PaymentProvider")
    assert hasattr(shared, "CreditBalance")
    assert DistributedLock and RenewalLock and WebhookLock


def test_api_router_requires_fastapi_dependency():
    pytest.importorskip("fastapi")
    from billing_kit.api import create_billing_router

    async def fake_auth():
        return "acct"

    router = create_billing_router(get_account_id=fake_auth)
    paths = {route.path for route in router.routes}
    assert "/webhooks/stripe" in paths
    assert "/billing/account-state" in paths
    assert "/billing/catalog" in paths
    assert "/billing/purchase-credits" in paths
    assert "/billing/checkout/subscription" in paths


def test_credit_balance_monthly_remaining():
    from billing_kit.shared.models import CreditBalance

    balance = CreditBalance(
        total=900,
        event=0,
        daily=100,
        monthly_used=300,
        monthly_total=1000,
        purchased=500,
        free=0,
        tier="plus",
    )
    assert balance.monthly_remaining == 700
    assert balance.total == 900


def test_exceptions_hierarchy():
    from billing_kit.shared.exceptions import (
        BillingError,
        InsufficientCreditsError,
        WebhookDuplicateError,
    )

    assert issubclass(InsufficientCreditsError, BillingError)
    assert issubclass(WebhookDuplicateError, BillingError)
