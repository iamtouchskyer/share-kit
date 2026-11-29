from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from billing_kit.external.stripe import pack_reversals as reversals


@pytest.mark.asyncio
@pytest.mark.parametrize("owner", [True, False])
async def test_refund_scoped_to_checkout_before_credit_write(monkeypatch, owner):
    session = SimpleNamespace(mode="payment", status="complete", payment_status="paid", id="cs_unit",
                              cancel_url="https://lodestar.study/billing", metadata=SimpleNamespace(account_id="owner"))
    charge = SimpleNamespace(id="ch_unit", currency="usd", amount=500, livemode=False)
    monkeypatch.setattr(reversals, "_checkout", lambda _: (charge, session))
    db = Mock()
    db.rpc.return_value.execute = AsyncMock(return_value=SimpleNamespace(data={"success": True}))
    monkeypatch.setattr(reversals, "get_db", AsyncMock(return_value=db))
    monkeypatch.setattr(reversals, "invalidate_credit_cache", AsyncMock())
    event = {"type": "refund.created", "livemode": False, "data": {"object": {
        "id": "re_unit", "charge": charge.id, "status": "succeeded", "currency": "usd", "amount": 200}}}
    await reversals.settle_pack_reversal(event, "https://lodestar.study" if owner else "https://poster-it.fly.dev")
    if owner:
        args = db.rpc.call_args.args[1]
        assert (args["p_session"], args["p_total"], args["p_withheld"], args["p_rank"]) == ("cs_unit", 500, 200, 2)
    else:
        db.rpc.assert_not_called()
