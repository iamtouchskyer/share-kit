"""Per-app .storekit configuration generator for Suri projects.

Generates the .storekit XML from the product manifest, current-sale products
only (replay-only SKUs stay out). The output is the StoreKit Testing
configuration Xcode loads for local smoke tests; it is not TestFlight evidence.
"""

from __future__ import annotations

import xml.etree.ElementTree as ET
from pathlib import Path

from billing_kit.appstore_products import ProductManifest


def storekit_xml(manifest: ProductManifest) -> str:
    """Render the .storekit XML from the manifest's current-sale products."""
    products = manifest.current_sale()
    root = ET.Element("StoreKitConfiguration", {"xmlns": "com.apple.storekit.config"})
    for product in products:
        if product.type == "subscription":
            node = ET.SubElement(
                root,
                "SubscriptionProduct",
                {
                    "id": product.product_id,
                    "recurringSubscriptionPeriod": "P1M",
                    "subscriptionGroup": f"{manifest.app}-credits",
                },
            )
            tier = product.tier or f"{product.credits} credits"
            ET.SubElement(node, "SubscriptionDisplayName").text = tier
            ET.SubElement(node, "SubscriptionDescription").text = tier
            ET.SubElement(node, "SubscriptionPrice").text = f"{product.credits / 100:.2f}"
        else:
            node = ET.SubElement(
                root,
                "ConsumableProduct",
                {"id": product.product_id},
            )
            ET.SubElement(node, "DisplayName").text = f"{product.credits} credits"
            ET.SubElement(node, "Description").text = f"{product.credits} credits"
            ET.SubElement(node, "Price").text = f"{product.credits / 100:.2f}"
    ET.SubElement(root, "Version").text = "1.0"
    tree = ET.ElementTree(root)
    ET.indent(tree, space="    ")
    return '<?xml version="1.0" encoding="UTF-8"?>\n' + _serialize(root)


def _serialize(root: ET.Element) -> str:
    return ET.tostring(root, encoding="unicode")


def write_storekit(manifest: ProductManifest, path: str | Path) -> None:
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    Path(path).write_text(storekit_xml(manifest) + "\n")
