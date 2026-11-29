"""Authoritative App Store product manifest for Suri projects.

The manifest is the single source of truth for product ids, credits/tier,
current-sale vs replay-only status, and bundle id. It must be generated from
App Store Connect (ASC); when ASC is unreachable the manifest records
``provenance: "blocked"`` and callers must not guess product ids.

The manifest feeds both the per-app ``.storekit`` configuration files and the
server product map. Replay-only products (historical SKUs no longer sold) stay
out of the ``.storekit`` file.
"""

from __future__ import annotations

import json
import os
from dataclasses import dataclass, field
from pathlib import Path

MANIFEST_VERSION = 1


class ManifestProvenanceError(Exception):
    """Raised when the manifest was not generated from ASC."""


@dataclass(frozen=True)
class AppleProduct:
    product_id: str
    type: str  # "consumable" | "subscription"
    credits: int
    on_sale: bool
    replay_only: bool
    bundle_id: str
    tier: str | None = None  # subscription tier name, None for consumables


@dataclass
class ProductManifest:
    app: str
    bundle_id: str
    provenance: str  # "asc" | "blocked"
    products: list[AppleProduct] = field(default_factory=list)
    version: int = MANIFEST_VERSION

    def current_sale(self) -> list[AppleProduct]:
        """Products that are actively sold — these go into the .storekit file."""
        return [product for product in self.products if product.on_sale and not product.replay_only]

    def replay_only_products(self) -> list[AppleProduct]:
        return [product for product in self.products if product.replay_only]

    def by_id(self, product_id: str) -> AppleProduct | None:
        return next((product for product in self.products if product.product_id == product_id), None)


def load_manifest(path: str | Path) -> ProductManifest:
    """Load and validate the manifest; raise if provenance is blocked."""
    with open(path) as handle:
        raw = json.load(handle)
    manifest = ProductManifest(
        app=raw["app"],
        bundle_id=raw["bundleId"],
        provenance=raw["provenance"],
        products=[
            AppleProduct(
                product_id=product["productId"],
                type=product["type"],
                credits=product.get("credits", 0),
                on_sale=product.get("onSale", True),
                replay_only=product.get("replayOnly", False),
                bundle_id=product.get("bundleId", raw["bundleId"]),
                tier=product.get("tier"),
            )
            for product in raw["products"]
        ],
        version=raw.get("version", MANIFEST_VERSION),
    )
    return manifest


def write_manifest(manifest: ProductManifest, path: str | Path) -> None:
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w") as handle:
        json.dump(
            {
                "version": manifest.version,
                "app": manifest.app,
                "bundleId": manifest.bundle_id,
                "provenance": manifest.provenance,
                "products": [
                    {
                        "productId": product.product_id,
                        "type": product.type,
                        "credits": product.credits,
                        "onSale": product.on_sale,
                        "replayOnly": product.replay_only,
                        "bundleId": product.bundle_id,
                        "tier": product.tier,
                    }
                    for product in manifest.products
                ],
            },
            handle,
            indent=2,
        )
        handle.write("\n")


def require_asc_manifest(path: str | Path) -> ProductManifest:
    """Load the manifest and fail-closed if ASC provenance is missing."""
    manifest = load_manifest(path)
    if manifest.provenance != "asc":
        raise ManifestProvenanceError(
            f"manifest for {manifest.app} has provenance '{manifest.provenance}'; "
            "product ids must come from App Store Connect"
        )
    return manifest


APPLE_MANIFEST_ENV = "APPLE_PRODUCT_MANIFEST"


def asc_manifest_gate(env: dict[str, str] | None = None) -> ProductManifest | None:
    """Load the ASC manifest gate from the environment, fail-closed.

    Returns the manifest only when ``APPLE_PRODUCT_MANIFEST`` points at a
    readable file whose provenance is ``asc``. Every other condition (env
    unset, unreadable file, blocked provenance) returns None with a BLOCKED
    log — the caller must then treat EVERY Apple product id as not
    purchasable. This is the runtime constraint that keeps the hosts' product
    tables subordinate to App Store Connect: no manifest, no purchases.
    """
    env = env if env is not None else os.environ
    path = env.get(APPLE_MANIFEST_ENV, "").strip()
    if not path:
        return None
    try:
        return require_asc_manifest(path)
    except (OSError, ValueError, KeyError, ManifestProvenanceError) as error:
        import logging

        logging.getLogger(__name__).error(
            "billing: Apple product manifest BLOCKED (%s): %s", path, error
        )
        return None


def apple_product_purchasable(
    manifest: ProductManifest | None, product_id: str
) -> bool:
    """True only when the manifest is ASC-proven and the product is on
    current sale (on_sale and not replay_only)."""
    if manifest is None:
        return False
    entry = manifest.by_id(product_id)
    return entry is not None and entry.on_sale and not entry.replay_only
