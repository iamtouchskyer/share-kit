"""Tests for the authoritative App Store product manifest."""

from pathlib import Path

import pytest

from billing_kit.appstore_products import (
    AppleProduct,
    ManifestProvenanceError,
    ProductManifest,
    require_asc_manifest,
    write_manifest,
)


def make_manifest(provenance: str = "asc") -> ProductManifest:
    return ProductManifest(
        app="lodestar",
        bundle_id="com.suri.lodestar",
        provenance=provenance,
        products=[
            AppleProduct(
                product_id="credits.300",
                type="consumable",
                credits=300,
                on_sale=True,
                replay_only=False,
                bundle_id="com.suri.lodestar",
            ),
            AppleProduct(
                product_id="credits.1200",
                type="consumable",
                credits=1200,
                on_sale=False,
                replay_only=True,
                bundle_id="com.suri.lodestar",
            ),
        ],
    )


def test_manifest_roundtrip(tmp_path: Path) -> None:
    path = tmp_path / "manifest.json"
    write_manifest(make_manifest(), path)
    loaded = require_asc_manifest(path)
    assert loaded.app == "lodestar"
    assert loaded.bundle_id == "com.suri.lodestar"
    assert len(loaded.products) == 2


def test_current_sale_excludes_replay_only() -> None:
    manifest = make_manifest()
    current = manifest.current_sale()
    assert [product.product_id for product in current] == ["credits.300"]
    assert [product.product_id for product in manifest.replay_only_products()] == ["credits.1200"]


def test_blocked_provenance_raises(tmp_path: Path) -> None:
    path = tmp_path / "blocked.json"
    write_manifest(make_manifest(provenance="blocked"), path)
    with pytest.raises(ManifestProvenanceError):
        require_asc_manifest(path)


def test_manifest_records_provenance_fields(tmp_path: Path) -> None:
    import json

    path = tmp_path / "provenance.json"
    write_manifest(make_manifest(), path)
    raw = json.loads(path.read_text())
    assert raw["provenance"] == "asc"
    assert raw["bundleId"] == "com.suri.lodestar"
    product = raw["products"][0]
    for field in ("productId", "type", "credits", "onSale", "replayOnly", "bundleId"):
        assert field in product
