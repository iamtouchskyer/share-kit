"""Settle one-off Checkout refunds and disputes against the original paid grant."""
import asyncio
import os

from billing_kit.runtime import get_db
from billing_kit.shared.cache_utils import invalidate_credit_cache


REFUND_EVENTS = {"refund.created", "refund.updated", "refund.failed"}
DISPUTE_EVENTS = {"charge.dispute.created", "charge.dispute.updated", "charge.dispute.closed",
                  "charge.dispute.funds_withdrawn", "charge.dispute.funds_reinstated"}
REVERSAL_EVENTS = REFUND_EVENTS | DISPUTE_EVENTS


def _checkout(charge_id):
    import stripe

    options = {"api_key": os.environ["STRIPE_SECRET_KEY"]}
    charge = stripe.Charge.retrieve(charge_id, **options)
    if not charge.payment_intent:
        return None, None
    checkout = stripe.checkout.Session.list(payment_intent=charge.payment_intent, limit=1, **options)
    return charge, checkout.data[0] if checkout.data else None


def _state(event_type, status):
    # Terminal outcomes outrank older snapshots even with identical timestamps.
    if event_type in REFUND_EVENTS:
        if status == "succeeded":
            return 2, True
        if status in {"failed", "canceled"}:
            return 3, False
        if status in {"pending", "requires_action"}:
            return 1, False
    else:
        if status in {"won", "prevented"}:
            return 5, False
        if status == "lost":
            return 4, True
        if status in {"needs_response", "under_review"}:
            return 3, True
        if status in {"warning_needs_response", "warning_under_review", "warning_closed"}:
            return 1, False
    raise ValueError("Unknown Stripe reversal state")


async def settle_pack_reversal(event, origin):
    """Called after signature verification, before shared webhook claims."""
    obj = event["data"]["object"]
    charge, session = await asyncio.to_thread(_checkout, obj["charge"])
    if not session or session.mode != "payment" or session.cancel_url != origin.rstrip("/") + "/billing":
        return
    if session.payment_status != "paid" and session.status == "expired":
        return
    if charge.currency != obj["currency"] or charge.livemode != event["livemode"]:
        raise ValueError("Stripe reversal charge mismatch")
    rank, withheld = _state(event["type"], obj["status"])
    account = session.metadata.account_id
    client = await get_db()
    result = await client.rpc("reconcile_stripe_pack_reversal", {
        "p_account": account, "p_session": session.id, "p_charge": charge.id,
        "p_total": charge.amount, "p_object": obj["id"], "p_rank": rank,
        "p_withheld": obj["amount"] if withheld else 0,
    }).execute()
    if not result.data or not result.data.get("success"):
        raise RuntimeError("Original Stripe pack grant is not ready")
    await invalidate_credit_cache(account)
