from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from billing_kit.external.stripe.handlers import checkout


@pytest.mark.parametrize("cents,credits", [(500, 500), (2000, 2100), (5000, 5500)])
async def test_paid_catalog_pack_grants_its_frozen_credit_quantity(monkeypatch, cents, credits):
    grant = AsyncMock(return_value=SimpleNamespace(success=True, duplicate=False))
    monkeypatch.setattr(checkout, "_get_credit_manager", lambda: SimpleNamespace(add_credits=grant))
    session = {"id": "cs_test", "amount_total": cents, "metadata": {
        "pack_id": f"pack_{credits}", "credits": str(credits)}}
    await checkout.CheckoutHandler()._handle_payment_checkout(session, "account", "evt_test")
    assert grant.await_args.kwargs["amount"] == credits
    assert grant.await_args.kwargs["stripe_event_id"] == session["id"]
