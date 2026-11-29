"""Tests for per-app .storekit configuration generation and parity."""

from pathlib import Path

import pytest

from billing_kit.appstore_products import write_manifest
from billing_kit.appstore_state import IAPPurchaseState
from billing_kit.appstore_storekit_config import storekit_xml, write_storekit

from test_appstore_products import make_manifest


def test_storekit_contains_only_current_sale_products(tmp_path: Path) -> None:
    manifest = make_manifest()
    xml = storekit_xml(manifest)
    assert 'id="credits.300"' in xml
    # Replay-only SKU must stay out of the .storekit file.
    assert 'id="credits.1200"' not in xml


def test_storekit_marks_consumables(tmp_path: Path) -> None:
    xml = storekit_xml(make_manifest())
    assert "ConsumableProduct" in xml
    assert "DisplayName" in xml
    assert "Price" in xml


def test_write_storekit_creates_file(tmp_path: Path) -> None:
    manifest = make_manifest()
    path = tmp_path / "Lodestar.storekit"
    write_storekit(manifest, path)
    assert path.exists()
    content = path.read_text()
    assert content.startswith("<?xml version=")


def test_bidirectional_parity_manifest_to_storekit(tmp_path: Path) -> None:
    """Every manifest current-sale product appears in the .storekit file, and
    every .storekit product id exists in the manifest."""
    manifest = make_manifest()
    manifest_path = tmp_path / "manifest.json"
    write_manifest(manifest, manifest_path)
    xml = storekit_xml(manifest)
    current_ids = {product.product_id for product in manifest.current_sale()}
    for product_id in current_ids:
        assert f'id="{product_id}"' in xml
    # No drift: no product in the .storekit file is outside the manifest.
    import re

    xml_ids = set(re.findall(r'id="([^"]+)"', xml))
    assert xml_ids == current_ids


def test_parity_catches_injected_drift(tmp_path: Path) -> None:
    """Injecting a product into the .storekit that is not in the manifest
    makes the parity check fail."""
    manifest = make_manifest()
    xml = storekit_xml(manifest)
    drifted = xml.replace("credits.300", "credits.999")
    import re

    xml_ids = set(re.findall(r'id="([^"]+)"', drifted))
    manifest_ids = {product.product_id for product in manifest.current_sale()}
    assert xml_ids != manifest_ids


def test_state_machine_parity_import() -> None:
    """The server-side state machine exposes the same eight states."""
    states = {state.value for state in IAPPurchaseState}
    assert states == {"idle", "pending", "verifying", "succeeded", "cancelled", "failed", "revoked", "refunded"}
