"""Host-injected runtime dependencies.

billing-kit is storage- and cache-agnostic: host apps configure a Supabase
async client factory and an optional Redis-like cache client at startup.
Defaults build from environment variables when the optional deps are present.
"""

from __future__ import annotations

import os
from contextlib import AbstractAsyncContextManager as AsyncContextManager
from typing import Any, Callable, Protocol


class AsyncDbClient(Protocol):
    """Postgrest-style async client used across billing-kit.

    Billing requires only the following operations:
    ``from_(table).select(...).eq(...).execute()``, ``rpc(fn, params).execute()``,
    ``insert(...)``, ``update(...)``. Any supabase-py v2 async client satisfies
    this protocol as-is.
    """


class CacheClient(Protocol):
    """Minimal async Redis-like cache contract (get/set/setex/delete)."""

    async def get(self, key: str) -> str | None: ...

    async def set(self, key: str, value: str, ex: int | None = None) -> Any: ...

    async def setex(self, key: str, ttl: int, value: str) -> Any: ...

    async def delete(self, *keys: str) -> Any: ...


DbFactory = Callable[[], AsyncContextManager[Any]] | Callable[[], Any]

_client_factory: Callable[[], Any] | None = None
_cache_client: CacheClient | None = None
_db_client: Any = None


def configure(
    db_factory: Callable[[], Any] | None = None,
    cache_client: CacheClient | None = None,
) -> None:
    """Configure host-provided dependencies.

    Args:
        db_factory: Zero-arg callable returning a supabase-py style async
            client (or an awaitable of one). Called lazily and cached.
        cache_client: Redis-like async cache client. When omitted, cache
            helpers degrade to no-ops and locks fall back to DB-only paths.
    """
    global _client_factory, _cache_client, _db_client
    _client_factory = db_factory
    _cache_client = cache_client
    _db_client = None


async def get_db() -> Any:
    """Return the configured (or env-built) async DB client."""
    global _db_client
    if _db_client is not None:
        return _db_client

    if _client_factory is not None:
        client = _client_factory()
        if hasattr(client, "__await__"):
            client = await client
        _db_client = client
        return _db_client

    url = os.getenv("SUPABASE_URL", "")
    key = os.getenv("SUPABASE_SERVICE_ROLE_KEY") or os.getenv("SUPABASE_KEY", "")
    if not url or not key:
        raise RuntimeError(
            "billing-kit DB client not configured. Either call "
            "billing_kit.runtime.configure(db_factory=...) at startup or set "
            "SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY."
        )
    try:
        from supabase import acreate_client
    except ImportError as exc:  # pragma: no cover - optional dep
        raise RuntimeError(
            "supabase package is required when relying on env-built clients. "
            "Install billing-kit[stripe,supabase] or inject a db_factory."
        ) from exc

    _db_client = await acreate_client(url, key)
    return _db_client


async def get_cache() -> CacheClient | None:
    """Return the configured cache client, or None when not configured."""
    global _cache_client
    if _cache_client is not None:
        return _cache_client

    url = os.getenv("BILLING_REDIS_URL") or os.getenv("REDIS_URL", "")
    if not url:
        return None
    try:
        from redis.asyncio import Redis
    except ImportError:  # pragma: no cover - optional dep
        return None
    _cache_client = Redis.from_url(url, decode_responses=True)
    return _cache_client


def reset() -> None:
    """Clear injected dependencies (used by tests)."""
    global _client_factory, _cache_client, _db_client, _main_loop
    _client_factory = None
    _cache_client = None
    _db_client = None
    _main_loop = None


_main_loop: Any = None


def set_main_loop(loop: Any) -> None:
    """Record the host's long-lived event loop (call from app lifespan).

    Async supabase clients bind their httpx pool to the loop that created
    them. Host code running coroutines from worker THREADS (sync routes) must
    not ``asyncio.run`` against the shared client; it should dispatch onto
    this loop via ``asyncio.run_coroutine_threadsafe`` instead.
    """
    global _main_loop
    _main_loop = loop


def get_main_loop() -> Any:
    """The host's main event loop, or None if never recorded."""
    return _main_loop
