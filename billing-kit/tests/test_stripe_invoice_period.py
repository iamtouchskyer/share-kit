import pytest

from billing_kit.external.stripe.handlers import invoice


@pytest.mark.parametrize("header", [(100, 100), (30, 100)])
def test_paid_plan_uses_forward_service_period(monkeypatch, header):
    monkeypatch.setattr(invoice, "get_tier_by_price_id", lambda price: price == "price_plus")
    data = {"period_start": header[0], "period_end": header[1], "lines": {"data": [
        {"price": {"id": "price_other"}, "period": {"start": 60, "end": 100}},
        {"pricing": {"price_details": {"price": "price_plus"}},
         "period": {"start": 100, "end": 130}},
    ]}}
    assert invoice.invoice_period(data) == (100, 130)
