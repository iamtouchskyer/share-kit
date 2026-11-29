"""Durable single active Stripe subscription Checkout per billing account."""

from __future__ import annotations

from collections.abc import Awaitable, Callable

from billing_kit.runtime import get_db


class CheckoutBlocked(RuntimeError):
    pass


async def _rpc(name: str, values: dict) -> dict:
    client = await get_db()
    result = await client.rpc(name, values).execute()
    if not isinstance(result.data, dict):
        raise RuntimeError(f"{name} returned no decision")
    return result.data


async def finish(session: dict, status: str) -> None:
    metadata = session.get("metadata") or {}
    attempt_id = metadata.get("billing_checkout_attempt")
    if not attempt_id:
        return  # A Checkout created before migration 0007.
    decision = await _rpc("finish_stripe_subscription_checkout", {
        "p_account_id": metadata.get("account_id"),
        "p_attempt_id": attempt_id,
        "p_session_id": session.get("id"),
        "p_status": status,
        "p_subscription_id": session.get("subscription"),
    })
    if decision.get("success"):
        return
    if status in {"expired", "failed"} and decision.get("error") == "attempt_mismatch":
        return  # A newer attempt replaced an already closed Checkout.
    raise RuntimeError("subscription Checkout attempt could not be reconciled")


async def create(
    *, stripe, account_id: str, customer: Callable[[], Awaitable[str | None]], plan_key: str,
    price_id: str, tier: str, billing_period: str, base_url: str,
) -> str:
    for _ in range(2):
        claim = await _rpc("claim_stripe_subscription_checkout", {
            "p_account_id": account_id,
            "p_plan_key": plan_key,
            "p_price_id": price_id,
        })
        state = claim.get("status")
        if state == "ready":
            return str(claim["checkout_url"])
        if state == "needs_check":
            session = stripe.checkout.Session.retrieve(claim["session_id"])
            if session.status == "expired":
                await finish({"id": session.id, "metadata": {
                    "account_id": account_id,
                    "billing_checkout_attempt": claim["attempt_id"],
                }}, "expired")
                continue
            if session.status == "open" and session.url:
                return str(session.url)
            raise CheckoutBlocked("Checkout payment is still being processed")
        if state != "create":
            raise CheckoutBlocked("A subscription or Checkout already exists")

        attempt_id = str(claim["attempt_id"])
        customer_id = await customer()
        if not customer_id:
            raise RuntimeError("Stripe customer could not be created")
        session = stripe.checkout.Session.create(
            mode="subscription", customer=customer_id,
            line_items=[{"price": price_id, "quantity": 1}],
            success_url=f"{base_url}/billing/success?session_id={{CHECKOUT_SESSION_ID}}",
            cancel_url=f"{base_url}/billing",
            metadata={"account_id": account_id, "tier": tier,
                      "billing_period": billing_period,
                      "billing_checkout_attempt": attempt_id},
            subscription_data={"metadata": {"account_id": account_id, "tier": tier}},
            idempotency_key=f"billing-subscription-checkout:{attempt_id}",
        )
        saved = await _rpc("record_stripe_subscription_checkout", {
            "p_account_id": account_id,
            "p_attempt_id": attempt_id,
            "p_session_id": session.id,
            "p_checkout_url": session.url,
            "p_expires_at": session.expires_at,
        })
        if not saved.get("success"):
            raise RuntimeError("Stripe Checkout was created but could not be recorded")
        return str(session.url)
    raise CheckoutBlocked("The previous Checkout has not expired")
