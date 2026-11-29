"""Tests for tier configuration loading (Fix #3)."""

import json

import pytest

import billing_kit.config as config
from billing_kit.config import TierConfig, get_tier_by_name, load_tiers_from_env, register_tiers


@pytest.fixture(autouse=True)
def _restore_tiers():
    snapshot = dict(config.TIERS)
    default = config.BillingDefaults.DEFAULT_TIER
    yield
    register_tiers(snapshot, default_tier=default)


def test_load_tiers_from_env_registers_tiers(monkeypatch):
    payload = {
        "tiers": [
            {
                "name": "starter",
                "display_name": "Starter",
                "monthly_credits": 500,
                "daily_credits": 100,
                "price_ids": {"monthly": "price_starter_monthly"},
            },
            {
                "name": "free",
                "display_name": "Free",
                "monthly_credits": 0,
                "daily_credits": 50,
            },
        ],
        "default": "free",
    }
    monkeypatch.setenv("BILLING_TIERS_JSON", json.dumps(payload))

    assert load_tiers_from_env() is True
    starter = get_tier_by_name("starter")
    assert starter is not None
    assert starter.monthly_credits == 500
    assert starter.price_ids == {"monthly": "price_starter_monthly"}
    assert get_tier_by_name("free").daily_credits == 50


def test_load_tiers_from_env_list_shape(monkeypatch):
    payload = [{"name": "solo", "monthly_credits": 100}]
    monkeypatch.setenv("BILLING_TIERS_JSON", json.dumps(payload))
    assert load_tiers_from_env() is True
    assert get_tier_by_name("solo").monthly_credits == 100


def test_invalid_json_keeps_existing_tiers(monkeypatch):
    monkeypatch.setenv("BILLING_TIERS_JSON", "{not valid json")
    assert load_tiers_from_env() is False
    assert "free" in config.TIERS


def test_invalid_tier_shape_keeps_existing_tiers(monkeypatch):
    monkeypatch.setenv("BILLING_TIERS_JSON", json.dumps([{"monthly_credits": 5}]))
    assert load_tiers_from_env() is False
    assert "free" in config.TIERS


def test_unset_env_returns_false(monkeypatch):
    monkeypatch.delenv("BILLING_TIERS_JSON", raising=False)
    assert load_tiers_from_env() is False


def test_register_tiers_replaces_table():
    custom = {"beta": TierConfig(name="beta", display_name="Beta", monthly_credits=1)}
    register_tiers(custom, default_tier="beta")
    assert list(config.TIERS.keys()) == ["beta"]
    assert get_tier_by_name("free") is None
    assert get_tier_by_name("beta").monthly_credits == 1
