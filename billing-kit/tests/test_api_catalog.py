"""Catalog-mode router contract: fixed package identities only."""

from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

pytest.importorskip("fastapi")

from fastapi import FastAPI  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

from billing_kit.api import create_billing_router  # noqa: E402
from billing_kit.credits.manager import credit_manager  # noqa: E402
from billing_kit.shared.models import CreditBalance  # noqa: E402


def _catalog():
    return {
        "addons": [
            {
                "key": "pack_500",
                "credits": 500,
                "stripe_price_id_env": "TEST_PACK_500_PRICE",
            }
        ],
        "subscriptions": [
            {
                "key": "plus",
                "stripe_price_id_env": "TEST_PLUS_PRICE",
            }
        ],
    }


def _app(catalog=_catalog):
    app = FastAPI()

    async def account():
        return "account"

    app.include_router(create_billing_router(account, catalog_provider=catalog))
    return app


def test_catalog_is_served_and_arbitrary_credits_are_rejected(monkeypatch):
    monkeypatch.setenv("STRIPE_SECRET_KEY", "sk_test")
    client = TestClient(_app())
    assert client.get("/billing/catalog").json()["addons"][0]["key"] == "pack_500"
    response = client.post("/billing/purchase-credits", json={"credits": 500})
    assert response.status_code == 400
    response = client.post(
        "/billing/purchase-credits",
        json={"pack_id": "pack_500", "credits": 500},
    )
    assert response.status_code == 400
    assert "credits" in response.json()["detail"]


def test_unavailable_catalog_items_cannot_open_checkout(monkeypatch):
    async def reached_account(*_args, **_kwargs):
        pytest.fail("unavailable checkout reached the account or Stripe")

    catalog = _catalog()
    catalog["addons"][0]["web_checkout_available"] = False
    catalog["subscriptions"][0]["web_checkout_available"] = False
    monkeypatch.setenv("STRIPE_SECRET_KEY", "sk_test_local")
    monkeypatch.setenv("TEST_PACK_500_PRICE", "price_pack")
    monkeypatch.setenv("TEST_PLUS_PRICE", "price_plus")
    monkeypatch.setattr(credit_manager, "ensure_account", reached_account)
    client = TestClient(_app(lambda: catalog))

    assert client.post("/billing/purchase-credits", json={"pack_id": "pack_500"}).status_code == 503
    assert client.post("/billing/checkout/subscription", json={"plan_key": "plus"}).status_code == 503


def test_catalog_pack_without_fixed_price_cannot_use_dynamic_price(monkeypatch):
    async def reached_account(*_args, **_kwargs):
        pytest.fail("missing fixed price reached the account or Stripe")

    monkeypatch.setenv("STRIPE_SECRET_KEY", "sk_test_local")
    monkeypatch.delenv("TEST_PACK_500_PRICE", raising=False)
    monkeypatch.setattr(credit_manager, "ensure_account", reached_account)
    client = TestClient(_app())

    response = client.post("/billing/purchase-credits", json={"pack_id": "pack_500"})
    assert response.status_code == 503


@pytest.mark.parametrize("key", ["sk_test_local", "rk_test_local"])
def test_available_catalog_pack_uses_its_fixed_price(monkeypatch, key):
    import stripe

    line_items = []

    def create_session(**kwargs):
        line_items.extend(kwargs["line_items"])
        return SimpleNamespace(url="https://checkout.stripe.test/fixed")

    monkeypatch.setenv("STRIPE_SECRET_KEY", key)
    monkeypatch.setenv("TEST_PACK_500_PRICE", "price_pack_500")
    monkeypatch.setattr(credit_manager, "ensure_account", AsyncMock())
    monkeypatch.setattr(credit_manager, "get_balance", AsyncMock(return_value=CreditBalance(
        total=0, stripe_customer_id="cus_test")))
    monkeypatch.setattr(stripe.checkout.Session, "create", create_session)
    response = TestClient(_app()).post(
        "/billing/purchase-credits", json={"pack_id": "pack_500"}
    )

    assert response.status_code == 200
    assert line_items == [{"price": "price_pack_500", "quantity": 1}]
