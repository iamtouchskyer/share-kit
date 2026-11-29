"""Release contract for the credit-hold API and its SQL migration."""

from __future__ import annotations

import subprocess
import sys
import tomllib
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MIGRATION = ROOT / "migrations" / "0003_credit_holds.sql"
VERSION = tomllib.loads((ROOT / "pyproject.toml").read_text())["project"]["version"]


def test_credit_holds_importable_from_credits_namespace():
    from billing_kit.credits import CreditHolds

    assert all(
        callable(getattr(CreditHolds, name))
        for name in ("hold", "capture", "release")
    )


def test_credit_holds_migration_defines_the_complete_contract():
    sql = MIGRATION.read_text()
    for fragment in (
        "CREATE TABLE IF NOT EXISTS public.credit_holds",
        "FUNCTION public.atomic_hold_credits",
        "FUNCTION public.atomic_capture_hold",
        "FUNCTION public.atomic_release_hold",
    ):
        assert fragment in sql


def test_built_wheel_installs_credit_holds_and_migration(tmp_path):
    wheel_dir = tmp_path / "wheels"
    wheel_dir.mkdir()
    subprocess.run(
        [
            sys.executable,
            "-m",
            "pip",
            "wheel",
            "--no-deps",
            "--no-build-isolation",
            "-w",
            str(wheel_dir),
            str(ROOT),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    wheel = next(wheel_dir.glob(f"billing_kit-{VERSION}-*.whl"))
    with zipfile.ZipFile(wheel) as archive:
        names = set(archive.namelist())
        migrations = {
            "0003_credit_holds.sql",
            "0004_appstore_refunds.sql",
            "0005_appstore_refund_permissions.sql",
            "0006_capture_current_buckets.sql",
            "0007_stripe_subscription_checkout.sql",
            "0008_subscription_expiry.sql",
            "0009_stripe_subscription_terminal.sql",
            "0011_stripe_pack_reversals.sql",
        }
        assert {f"billing_kit/migrations/{name}" for name in migrations} <= names
        sql = archive.read("billing_kit/migrations/0003_credit_holds.sql").decode()
        assert "atomic_hold_credits" in sql
        metadata = archive.read(
            f"billing_kit-{VERSION}.dist-info/METADATA"
        ).decode()
        assert f"Version: {VERSION}" in metadata

    install_dir = tmp_path / "installed"
    subprocess.run(
        [
            sys.executable,
            "-m",
            "pip",
            "install",
            "--no-deps",
            "--target",
            str(install_dir),
            str(wheel),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    probe = (
        "from importlib.resources import files\n"
        "from billing_kit.credits import CreditHolds\n"
        "assert hasattr(CreditHolds, 'hold')\n"
        "assert files('billing_kit').joinpath("
        "'migrations/0003_credit_holds.sql').is_file()\n"
        "assert files('billing_kit').joinpath("
        "'migrations/0007_stripe_subscription_checkout.sql').is_file()\n"
        "assert files('billing_kit').joinpath("
        "'migrations/0008_subscription_expiry.sql').is_file()\n"
        "assert files('billing_kit').joinpath("
        "'migrations/0009_stripe_subscription_terminal.sql').is_file()\n"
    )
    subprocess.run(
        [sys.executable, "-c", probe],
        check=True,
        capture_output=True,
        text=True,
        env={"PYTHONPATH": str(install_dir)},
    )
