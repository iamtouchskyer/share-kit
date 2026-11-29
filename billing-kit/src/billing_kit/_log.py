"""Structured logger shim for billing-kit.

Supports ``logger.info("msg", key=value)`` keyword context through
standard-library logging.
"""

from __future__ import annotations

import logging


class _KitLogger:
    """Stdlib logger that renders keyword context into the message."""

    def __init__(self, name: str = "billing_kit") -> None:
        self._logger = logging.getLogger(name)

    def _render(self, msg: str, kwargs: dict) -> str:
        if not kwargs:
            return msg
        pairs = " ".join(f"{key}={value}" for key, value in kwargs.items())
        return f"{msg} {pairs}"

    def debug(self, msg: str, **kwargs) -> None:
        self._logger.debug(self._render(msg, kwargs))

    def info(self, msg: str, **kwargs) -> None:
        self._logger.info(self._render(msg, kwargs))

    def warning(self, msg: str, **kwargs) -> None:
        self._logger.warning(self._render(msg, kwargs))

    def error(self, msg: str, **kwargs) -> None:
        self._logger.error(self._render(msg, kwargs))

    def exception(self, msg: str, **kwargs) -> None:
        self._logger.exception(self._render(msg, kwargs))


logger = _KitLogger()
