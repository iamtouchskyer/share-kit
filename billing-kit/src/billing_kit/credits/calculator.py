"""Token cost calculation for billing.

This module provides functions to calculate the cost of LLM token usage.
Pricing is sourced from:
1. Database (model_pricing table) - preferred, cached in Redis
2. Hardcoded defaults - fallback if DB unavailable
"""

from __future__ import annotations

from decimal import Decimal

from billing_kit._log import logger
from billing_kit.config import BillingDefaults
from billing_kit.credits.pricing_cache import ensure_cache_loaded, get_model_pricing

# Hardcoded fallback pricing (used when DB unavailable)
# Format: {model_pattern: (input_cost_per_million, output_cost_per_million)}
_FALLBACK_PRICING: dict[str, tuple[Decimal, Decimal]] = {
    # OpenAI models
    "gpt-4o": (Decimal("2.50"), Decimal("10.00")),
    "gpt-4o-mini": (Decimal("0.15"), Decimal("0.60")),
    "gpt-4-turbo": (Decimal("10.00"), Decimal("30.00")),
    "gpt-4": (Decimal("30.00"), Decimal("60.00")),
    "gpt-3.5-turbo": (Decimal("0.50"), Decimal("1.50")),
    # Anthropic Claude 3 models
    "claude-3-opus": (Decimal("15.00"), Decimal("75.00")),
    "claude-3-sonnet": (Decimal("3.00"), Decimal("15.00")),
    "claude-3-haiku": (Decimal("0.25"), Decimal("1.25")),
    # Anthropic Claude 3.5 models
    "claude-3-5-sonnet": (Decimal("3.00"), Decimal("15.00")),
    "claude-3-5-haiku": (Decimal("0.80"), Decimal("4.00")),
    # Anthropic Claude 3.7 models
    "claude-3-7-sonnet": (Decimal("3.00"), Decimal("15.00")),
    # Anthropic Claude 4 models
    "claude-sonnet-4": (Decimal("3.00"), Decimal("15.00")),
    "claude-opus-4": (Decimal("15.00"), Decimal("75.00")),
    "claude-haiku-4": (Decimal("0.80"), Decimal("4.00")),
    # Anthropic Claude 4.5 models
    "claude-sonnet-4-5": (Decimal("3.00"), Decimal("15.00")),
    "claude-opus-4-5": (Decimal("15.00"), Decimal("75.00")),
    "claude-haiku-4-5": (Decimal("1.00"), Decimal("5.00")),
    # Default fallback
    "default": (Decimal("3.00"), Decimal("15.00")),
}


def _get_model_pricing(model: str) -> tuple[Decimal, Decimal]:
    """Get pricing for a model.

    Priority:
    1. Database cache (via pricing_cache module)
    2. Hardcoded fallback

    Args:
        model: Model identifier (can include provider prefix like "openai/gpt-4o")

    Returns:
        Tuple of (input_cost_per_million, output_cost_per_million)
    """
    # Try to ensure cache is loaded (non-blocking)
    ensure_cache_loaded()

    # Try DB cache first
    cached_pricing = get_model_pricing(model)
    if cached_pricing is not None:
        return cached_pricing

    # Fallback to hardcoded pricing
    return _get_fallback_pricing(model)


def _get_fallback_pricing(model: str) -> tuple[Decimal, Decimal]:
    """Get pricing from hardcoded fallback dict."""
    # Normalize model name
    model_lower = model.lower()
    for prefix in ["openai/", "anthropic/", "azure/", "openrouter/"]:
        if model_lower.startswith(prefix):
            model_lower = model_lower[len(prefix) :]
            break

    # Try exact match
    if model_lower in _FALLBACK_PRICING:
        return _FALLBACK_PRICING[model_lower]

    # Try partial match
    for pattern, pricing in _FALLBACK_PRICING.items():
        if pattern != "default" and pattern in model_lower:
            return pricing

    # Return default
    logger.warning(
        "BillingCalculator: unknown model, using default pricing",
        model=model,
        source="fallback",
    )
    return _FALLBACK_PRICING["default"]


def calculate_token_cost(
    prompt_tokens: int,
    completion_tokens: int,
    model: str,
) -> Decimal:
    """Calculate token cost for a model.

    Args:
        prompt_tokens: Number of input/prompt tokens
        completion_tokens: Number of output/completion tokens
        model: Model identifier

    Returns:
        Total cost in dollars with markup applied
    """
    if prompt_tokens == 0 and completion_tokens == 0:
        return Decimal("0")

    input_price, output_price = _get_model_pricing(model)

    input_cost = Decimal(prompt_tokens) / Decimal("1000000") * input_price
    output_cost = Decimal(completion_tokens) / Decimal("1000000") * output_price
    total_cost = (input_cost + output_cost) * Decimal(str(BillingDefaults.TOKEN_PRICE_MULTIPLIER))

    logger.debug(
        "Token cost calculated",
        model=model,
        prompt_tokens=prompt_tokens,
        completion_tokens=completion_tokens,
        input_cost=float(input_cost),
        output_cost=float(output_cost),
        total_cost=float(total_cost),
    )

    return total_cost


def calculate_cached_token_cost(cached_tokens: int, model: str) -> Decimal:
    """Calculate cost for cached token reads (cache hits).

    Uses reduced pricing (10% of regular input cost).

    Args:
        cached_tokens: Number of tokens read from cache
        model: Model identifier

    Returns:
        Cost in dollars with markup applied
    """
    if cached_tokens == 0:
        return Decimal("0")

    input_price, _ = _get_model_pricing(model)

    # Cache reads are discounted (default 10% of input cost)
    cost_per_token = (
        input_price / Decimal("1000000") * Decimal(str(BillingDefaults.CACHE_READ_MULTIPLIER))
    )
    cost = (
        Decimal(cached_tokens)
        * cost_per_token
        * Decimal(str(BillingDefaults.TOKEN_PRICE_MULTIPLIER))
    )

    logger.debug(
        "Cached read cost calculated",
        model=model,
        cached_tokens=cached_tokens,
        cost=float(cost),
    )

    return cost


def calculate_cache_write_cost(
    cache_creation_tokens: int,
    model: str,
) -> Decimal:
    """Calculate cost for cache creation (cache writes).

    Uses premium pricing (125% of regular input cost).

    Args:
        cache_creation_tokens: Number of tokens written to cache
        model: Model identifier

    Returns:
        Cost in dollars with markup applied
    """
    if cache_creation_tokens == 0:
        return Decimal("0")

    input_price, _ = _get_model_pricing(model)

    # Cache writes have premium (default 125% of input cost)
    cost_per_token = (
        input_price / Decimal("1000000") * Decimal(str(BillingDefaults.CACHE_WRITE_MULTIPLIER))
    )
    cost = (
        Decimal(cache_creation_tokens)
        * cost_per_token
        * Decimal(str(BillingDefaults.TOKEN_PRICE_MULTIPLIER))
    )

    logger.debug(
        "Cache write cost calculated",
        model=model,
        cache_creation_tokens=cache_creation_tokens,
        cost=float(cost),
    )

    return cost


def calculate_total_cost(
    prompt_tokens: int,
    completion_tokens: int,
    model: str,
    cache_read_tokens: int = 0,
    cache_creation_tokens: int = 0,
) -> Decimal:
    """Calculate total cost including cache operations.

    Args:
        prompt_tokens: Total prompt tokens (includes cached tokens)
        completion_tokens: Number of output tokens
        model: Model identifier
        cache_read_tokens: Tokens read from cache
        cache_creation_tokens: Tokens written to cache

    Returns:
        Total cost in dollars
    """
    if cache_read_tokens > 0 or cache_creation_tokens > 0:
        # Calculate non-cached prompt tokens
        non_cached_prompt = prompt_tokens - cache_read_tokens - cache_creation_tokens
        non_cached_prompt = max(0, non_cached_prompt)  # Ensure non-negative

        # Calculate costs for each component
        cached_read_cost = calculate_cached_token_cost(cache_read_tokens, model)
        cache_write_cost = calculate_cache_write_cost(cache_creation_tokens, model)
        regular_cost = calculate_token_cost(non_cached_prompt, completion_tokens, model)

        total = cached_read_cost + cache_write_cost + regular_cost

        logger.debug(
            "Total cost with cache calculated",
            model=model,
            cached_read_cost=float(cached_read_cost),
            cache_write_cost=float(cache_write_cost),
            regular_cost=float(regular_cost),
            total=float(total),
        )

        return total

    return calculate_token_cost(prompt_tokens, completion_tokens, model)
