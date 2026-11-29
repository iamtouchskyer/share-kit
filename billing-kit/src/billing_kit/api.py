"""FastAPI router factory for billing-kit host apps.

Route A integration surface: mount one router, get the full billing API
(webhooks + account state + purchases + subscriptions) with correct HTTP
semantics baked in.

Usage in a host app:
    from billing_kit.api import create_billing_router
    from myapp.auth import get_authenticated_account_id

    app.include_router(
        create_billing_router(get_account_id=get_authenticated_account_id),
        prefix="",
    )

Webhook HTTP semantics (Fix #2):
    - 400  bad signature / unparsable payload  -> Stripe will NOT retry
    - 200  duplicate event claim, unhandled type, permanent handler failure
           (message starts with "permanent:")      -> no retry storm
    - 500  temporary processing failure          -> Stripe retries with backoff
"""

from __future__ import annotations

import os
from collections.abc import Awaitable, Callable

from billing_kit._log import logger

try:
    from fastapi import APIRouter, Depends, HTTPException, Request

    FASTAPI_AVAILABLE = True
except ImportError:  # pragma: no cover - fastapi is an optional extra
    FASTAPI_AVAILABLE = False


def _require_fastapi() -> None:
    if not FASTAPI_AVAILABLE:
        raise RuntimeError(
            "billing_kit.api requires fastapi. Install with: pip install 'billing-kit[fastapi]'"
        )


def _get_frontend_url() -> str:
    return os.getenv("BILLING_FRONTEND_URL", os.getenv("FRONTEND_URL", "http://localhost:3000"))


def create_billing_router(
    get_account_id: Callable[..., Awaitable[str]],
    catalog_provider: Callable[[], dict] | None = None,
) -> "APIRouter":  # type: ignore[name-defined]
    """Create a billing APIRouter.

    Args:
        get_account_id: Host-provided FastAPI dependency that resolves the
            authenticated account ID for regular (non-webhook) routes. The
            webhook route is unauthenticated by design and validates Stripe
            signatures instead.
        catalog_provider: Optional host catalog. When supplied, purchases must
            name a fixed ``pack_id`` and subscriptions a fixed ``plan_key``.
    """
    _require_fastapi()

    router = APIRouter(tags=["billing"])

    def _get_stripe_module():
        try:
            import stripe
        except ImportError:
            return None
        secret_key = os.getenv("STRIPE_SECRET_KEY")
        if not secret_key or not secret_key.startswith(("sk_", "rk_")):
            return None
        stripe.api_key = secret_key
        return stripe

    async def _get_or_create_stripe_customer(account_id: str, stripe) -> str | None:
        from billing_kit.credits.manager import credit_manager

        await credit_manager.ensure_account(account_id)
        balance = await credit_manager.get_balance(account_id, use_cache=False)
        if balance.stripe_customer_id:
            return str(balance.stripe_customer_id)

        customer = stripe.Customer.create(
            metadata={"account_id": account_id},
            idempotency_key=f"billing-customer:{account_id}",
        )
        if not await credit_manager.update_stripe_customer_id(account_id, customer.id):
            return None
        logger.info(
            "BillingAPI: stripe customer created",
            account_id=account_id,
            customer_id=customer.id,
        )
        return customer.id

    # ------------------------------------------------------------------
    # Webhook (unauthenticated; Stripe signature is the auth)
    # ------------------------------------------------------------------
    @router.post("/webhooks/stripe")
    async def stripe_webhook(request: Request):
        payload = await request.body()
        signature = request.headers.get("stripe-signature")

        from billing_kit.external.stripe.webhooks import stripe_webhook_service

        success, error = await stripe_webhook_service.process_webhook(payload, signature)

        if success:
            return {"received": True}

        if error == "signature_verification_failed":
            # Bad request: retrying will not help, and retrying unverified
            # payloads would be a security hole.
            raise HTTPException(status_code=400, detail="invalid webhook signature")

        if error and error.startswith("permanent:"):
            # Handler determined this event can never succeed. Acknowledge so
            # Stripe stops retrying; the event is already marked failed in DB
            # for inspection. Do NOT echo the raw error back: internal
            # exception details belong in the DB record, not the response.
            logger.error(
                "BillingAPI: permanent webhook failure, acked to stop retries",
                error=error,
            )
            return {"received": True, "permanent": True}

        # Temporary failure: 500 so Stripe retries with backoff.
        raise HTTPException(status_code=500, detail=error or "webhook processing failed")

    # ------------------------------------------------------------------
    # Catalog
    # ------------------------------------------------------------------
    @router.get("/billing/catalog")
    async def billing_catalog():
        if catalog_provider is None:
            raise HTTPException(status_code=404, detail="Catalog not configured")
        return catalog_provider()

    def _catalog_pack(pack_id: str) -> dict | None:
        if catalog_provider is None:
            return None
        for pack in catalog_provider().get("addons", []):
            if pack.get("key") == pack_id:
                return pack
        return None

    def _catalog_plan(plan_key: str) -> dict | None:
        if catalog_provider is None:
            return None
        for plan in catalog_provider().get("subscriptions", []):
            if plan.get("key") == plan_key:
                return plan
        return None

    # ------------------------------------------------------------------
    # Account state
    # ------------------------------------------------------------------
    @router.get("/billing/account-state")
    async def account_state(account_id: str = Depends(get_account_id)):
        from billing_kit.credits.manager import credit_manager
        from billing_kit.runtime import get_db

        can_run, message = await _can_run(account_id)
        balance = await credit_manager.get_balance(account_id, use_cache=False)
        subscription = None
        provider = balance.provider if balance.tier == "free" else None
        checkout_pending = None
        stripe_subscription_blocks_checkout = None
        try:
            client = await get_db()
            rows = (
                await client.from_("credit_accounts")
                .select("subscription_expires_at,subscription_provider,stripe_subscription_id,stripe_subscription_status")
                .eq("account_id", account_id)
                .execute()
            ).data
            expires_at = rows[0].get("subscription_expires_at") if rows else None
            stripe_subscription_blocks_checkout = bool(
                rows and rows[0].get("stripe_subscription_id")
                and rows[0].get("stripe_subscription_status") not in {
                    "canceled", "incomplete_expired",
                }
            )
            if balance.tier != "free":
                provider = rows[0].get("subscription_provider") if rows else None
                subscription = {
                    "tier": balance.tier,
                    "expires_at": str(expires_at) if expires_at else None,
                }
            attempts = (
                await client.from_("stripe_subscription_checkouts")
                .select("status")
                .eq("account_id", account_id)
                .execute()
            ).data
            checkout_pending = stripe_subscription_blocks_checkout or bool(
                attempts and attempts[0].get("status") in {
                    "creating", "ready", "completed", "manual_review",
                }
            )
        except Exception:
            logger.debug("BillingAPI: subscription detail unavailable", exc_info=True)
        return {
            "account_id": account_id,
            "credits": {
                "total": float(balance.total),
                "event": float(balance.event),
                "daily": float(balance.daily),
                "monthly": {
                    "used": float(balance.monthly_used),
                    "total": float(balance.monthly_total),
                    "remaining": float(balance.monthly_remaining),
                },
                "purchased": float(balance.purchased),
                "free": float(balance.free),
                "can_run": can_run,
            },
            "tier": balance.tier,
            "provider": provider,
            "subscription": subscription,
            "subscription_checkout_pending": checkout_pending,
            "stripe_subscription_blocks_checkout": stripe_subscription_blocks_checkout,
            "message": message,
        }

    @router.get("/billing/can-run")
    async def can_run(account_id: str = Depends(get_account_id)):
        allowed, message = await _can_run(account_id)
        return {"can_run": allowed, "message": message}

    async def _can_run(account_id: str) -> tuple[bool, str]:
        from billing_kit.credits.integration import billing_integration

        return await billing_integration.check_and_reserve_credits(account_id)

    # ------------------------------------------------------------------
    # Purchases (one-time credit top-up)
    # ------------------------------------------------------------------
    @router.post("/billing/purchase-credits")
    async def purchase_credits(
        body: dict,
        account_id: str = Depends(get_account_id),
    ):
        pack = None
        if catalog_provider is not None:
            pack_id = str(body.get("pack_id") or "").strip()
            pack = _catalog_pack(pack_id)
            if pack is None:
                raise HTTPException(status_code=400, detail="Unknown add-on pack")
            if "credits" in body:
                raise HTTPException(status_code=400, detail="Client-supplied credits are not allowed")
            if pack.get("web_checkout_available") is False:
                raise HTTPException(status_code=503, detail="Web checkout unavailable")
            credits = int(pack["credits"])
            price_env = str(pack.get("stripe_price_id_env") or "")
            price_id = os.getenv(price_env, "").strip() if price_env else ""
            if not price_id:
                raise HTTPException(status_code=503, detail="Add-on price is not configured")
        else:
            credits = int(body.get("credits", 0))
            price_id = ""
            if credits < 100:
                raise HTTPException(status_code=400, detail="Minimum purchase is 100 credits ($1.00)")

        stripe = _get_stripe_module()
        if stripe is None:
            raise HTTPException(status_code=503, detail="Payment processing not available")

        customer_id = await _get_or_create_stripe_customer(account_id, stripe)
        if customer_id is None:
            raise HTTPException(status_code=500, detail="Failed to create payment customer")

        from billing_kit.config import BillingDefaults

        amount_cents = int(
            credits / BillingDefaults.CREDITS_PER_DOLLAR * BillingDefaults.CENTS_PER_DOLLAR
        )
        base_url = _get_frontend_url()
        if price_id:
            line_items = [{"price": price_id, "quantity": 1}]
        else:
            line_items = [
                {
                    "price_data": {
                        "currency": "usd",
                        "unit_amount": amount_cents,
                        "product_data": {"name": f"{credits} credits"},
                    },
                    "quantity": 1,
                }
            ]

        try:
            session = stripe.checkout.Session.create(
                mode="payment",
                customer=customer_id,
                line_items=line_items,
                success_url=f"{base_url}/billing/success?session_id={{CHECKOUT_SESSION_ID}}",
                cancel_url=f"{base_url}/billing",
                metadata={
                    "account_id": account_id,
                    "credits": credits,
                    **({"pack_id": pack["key"]} if pack else {}),
                },
            )
            return {"status": "redirect", "checkout_url": session.url}
        except Exception as e:
            logger.error("BillingAPI: checkout session failed", error=str(e))
            raise HTTPException(status_code=500, detail="Failed to create checkout session") from e

    # ------------------------------------------------------------------
    # Subscriptions
    # ------------------------------------------------------------------
    @router.post("/billing/checkout/subscription")
    async def subscription_checkout(
        body: dict,
        account_id: str = Depends(get_account_id),
    ):
        billing_period = body.get("billing_period", "monthly")

        from billing_kit.config import get_tier_by_name

        plan = None
        if catalog_provider is not None:
            plan_key = str(body.get("plan_key") or "").strip()
            if not plan_key:
                raise HTTPException(status_code=400, detail="plan_key is required")
            plan = _catalog_plan(plan_key)
            if plan is None:
                raise HTTPException(status_code=400, detail="Unknown subscription plan")
            if plan.get("web_checkout_available") is False:
                raise HTTPException(status_code=503, detail="Web checkout unavailable")
            tier_name = plan_key
        else:
            tier_name = body.get("tier")
        tier = get_tier_by_name(tier_name) if tier_name else None
        if tier is None:
            raise HTTPException(status_code=400, detail="Unknown tier or missing price configuration")

        stripe = _get_stripe_module()
        if stripe is None:
            raise HTTPException(status_code=503, detail="Payment processing not available")

        if plan is not None:
            price_env = str(plan.get("stripe_price_id_env") or "")
            price_id = os.getenv(price_env, "").strip() if price_env else ""
        else:
            if not tier.price_ids:
                raise HTTPException(
                    status_code=400, detail="Unknown tier or missing price configuration"
                )
            price_id = tier.price_ids.get(billing_period)
        if not price_id:
            raise HTTPException(
                status_code=503 if plan is not None else 400,
                detail=f"No price configured for {billing_period} billing",
            )

        base_url = _get_frontend_url()
        try:
            from billing_kit.stripe_subscription_checkout import CheckoutBlocked, create
            from billing_kit.credits.manager import credit_manager

            await credit_manager.ensure_account(account_id)
            checkout_url = await create(
                stripe=stripe, account_id=account_id,
                customer=lambda: _get_or_create_stripe_customer(account_id, stripe),
                plan_key=str(tier_name), price_id=price_id, tier=tier.name,
                billing_period=billing_period, base_url=base_url,
            )
            return {"status": "redirect", "checkout_url": checkout_url}
        except CheckoutBlocked as e:
            raise HTTPException(status_code=409, detail=str(e)) from e
        except Exception as e:
            logger.error("BillingAPI: subscription checkout failed", error=str(e))
            raise HTTPException(status_code=500, detail="Failed to create checkout session") from e

    @router.post("/billing/subscriptions/portal")
    async def subscription_portal(account_id: str = Depends(get_account_id)):
        stripe = _get_stripe_module()
        if stripe is None:
            raise HTTPException(status_code=503, detail="Payment processing not available")
        from billing_kit.runtime import get_db

        client = await get_db()
        result = await client.from_("credit_accounts").select(
            "stripe_customer_id,stripe_subscription_id"
        ).eq("account_id", account_id).execute()
        row = result.data[0] if result.data else {}
        customer_id = row.get("stripe_customer_id") if row.get("stripe_subscription_id") else None
        if not customer_id:
            raise HTTPException(status_code=404, detail="No Stripe billing customer")
        try:
            configuration = os.getenv("STRIPE_PORTAL_CONFIGURATION_ID")
            session = stripe.billing_portal.Session.create(
                **({"configuration": configuration} if configuration else {}),
                customer=customer_id, return_url=f"{_get_frontend_url()}/billing",
            )
        except Exception as error:
            logger.error("BillingAPI: subscription portal failed", error=str(error))
            raise HTTPException(status_code=503, detail="Billing portal unavailable") from error
        return {"portal_url": session.url}

    @router.post("/billing/subscriptions/cancel")
    async def cancel_subscription(account_id: str = Depends(get_account_id)):
        from billing_kit.external.stripe.provider import stripe_provider

        stripe = _get_stripe_module()
        if stripe is None:
            raise HTTPException(status_code=503, detail="Payment processing not available")

        # Find the subscription for this account
        client = None
        from billing_kit.runtime import get_db

        client = await get_db()
        result = (
            await client.from_("credit_accounts")
            .select("stripe_subscription_id")
            .eq("account_id", account_id)
            .execute()
        )
        subscription_id = result.data[0].get("stripe_subscription_id") if result.data else None
        if not subscription_id:
            raise HTTPException(status_code=404, detail="No active subscription")

        ok = await stripe_provider.cancel_subscription(subscription_id, at_period_end=True)
        if not ok:
            raise HTTPException(status_code=500, detail="Failed to cancel subscription")
        return {"status": "cancelling", "subscription_id": subscription_id}

    return router
