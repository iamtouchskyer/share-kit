"""Tests for billing_kit.credits.calculator (pure math, no DB/cache)."""

from decimal import Decimal

from billing_kit.credits.calculator import (
    calculate_cache_write_cost,
    calculate_cached_token_cost,
    calculate_token_cost,
    calculate_total_cost,
)


def test_zero_tokens_cost_zero():
    assert calculate_token_cost(0, 0, "gpt-4o") == Decimal("0")
    assert calculate_cached_token_cost(0, "gpt-4o") == Decimal("0")
    assert calculate_cache_write_cost(0, "gpt-4o") == Decimal("0")
    assert calculate_total_cost(0, 0, "gpt-4o") == Decimal("0")


def test_basic_token_cost_uses_fallback_pricing():
    # gpt-4o fallback: $2.50/M input, $10.00/M output; multiplier 1.2
    cost = calculate_token_cost(1_000_000, 0, "gpt-4o")
    assert cost == Decimal("2.50") * Decimal("1.2")


def test_provider_prefix_is_stripped():
    with_prefix = calculate_token_cost(1_000_000, 0, "openai/gpt-4o")
    without_prefix = calculate_token_cost(1_000_000, 0, "gpt-4o")
    assert with_prefix == without_prefix


def test_unknown_model_uses_default_pricing():
    unknown = calculate_token_cost(1_000_000, 0, "totally-made-up-model")
    default = calculate_token_cost(1_000_000, 0, "default")
    assert unknown == default


def test_cache_read_is_discounted():
    # Cache reads cost 10% of regular input price
    regular = calculate_token_cost(1_000_000, 0, "gpt-4o")
    cached = calculate_cached_token_cost(1_000_000, "gpt-4o")
    assert cached == regular * Decimal("0.1")


def test_cache_write_is_premium():
    # Cache writes cost 125% of regular input price
    regular = calculate_token_cost(1_000_000, 0, "gpt-4o")
    written = calculate_cache_write_cost(1_000_000, "gpt-4o")
    assert written == regular * Decimal("1.25")


def test_total_cost_splits_cache_components():
    # 1M prompt tokens, of which 400k read from cache, 100k written to cache
    # -> 500k regular prompt tokens + 0 completion
    total = calculate_total_cost(
        prompt_tokens=1_000_000,
        completion_tokens=0,
        model="gpt-4o",
        cache_read_tokens=400_000,
        cache_creation_tokens=100_000,
    )
    read = calculate_cached_token_cost(400_000, "gpt-4o")
    write = calculate_cache_write_cost(100_000, "gpt-4o")
    regular = calculate_token_cost(500_000, 0, "gpt-4o")
    assert total == read + write + regular


def test_total_cost_never_negative_on_overlap():
    # Overlapping cache counts are clamped to zero regular prompt tokens
    total = calculate_total_cost(
        prompt_tokens=100_000,
        completion_tokens=0,
        model="gpt-4o",
        cache_read_tokens=100_000,
        cache_creation_tokens=50_000,
    )
    assert total >= 0
