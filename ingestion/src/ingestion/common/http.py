"""HTTP session with default timeouts and retries with exponential backoff.

Every retry is logged (http.retry: host, status or error, wait in seconds). A Retry-After longer
than MAX_RETRY_AFTER_SECONDS is not slept on: the last response is returned at once (for example
a 429), the caller's raise_for_status() fails, and the runner's own retry and failure handling
take over (ADR-0017). urllib3 alone would sleep up to 6 hours per retry, silently.
"""

from __future__ import annotations

import logging
from typing import Any

import requests
from requests.adapters import HTTPAdapter
from urllib3.exceptions import InvalidHeader, MaxRetryError, ResponseError
from urllib3.util.retry import Retry

from ingestion import __version__
from ingestion.common.logging import get_logger, log_event

log = get_logger(__name__)

DEFAULT_TIMEOUT: tuple[float, float] = (5.0, 30.0)  # (connect, read) seconds
RETRY_STATUSES: tuple[int, ...] = (429, 500, 502, 503, 504)
USER_AGENT = f"wanderlake-ingestion/{__version__}"
MAX_RETRY_AFTER_SECONDS = 120.0  # longer Retry-After values fail the request instead of waiting


class TryLaterError(RuntimeError):
    """The source asked us to come back later (for example Wikidata's maxlag) and polite retries
    did not help. Not a fault: the runner reports the source as deferred, and it stays due."""


class SourceUnavailableError(RuntimeError):
    """The source answered, but with an error page instead of data (for example an HTML page with
    HTTP 200 from an overloaded server or firewall). Temporary: the runner retries it."""


class LoggedRetry(Retry):
    """urllib3 Retry that logs every retry and refuses to wait on a long Retry-After.

    increment() is called once per failed attempt (an error, or a status in status_forcelist),
    before urllib3 sleeps. Raising MaxRetryError there ends the retries: with
    raise_on_status=False urllib3 then returns the last response (the 429 or 503) instead of
    sleeping, and for connection errors requests raises as usual.
    """

    def increment(  # type: ignore[override]
        self,
        method: str | None = None,
        url: str | None = None,
        response: Any = None,
        error: Exception | None = None,
        _pool: Any = None,
        _stacktrace: Any = None,
    ) -> Retry:
        host = getattr(_pool, "host", None) or "?"
        status = getattr(response, "status", None)
        retry_after = self._retry_after(response)
        if retry_after is not None and retry_after > MAX_RETRY_AFTER_SECONDS:
            log_event(
                log,
                "http.retry_after_too_long",
                level=logging.WARNING,
                host=host,
                status=status,
                retry_after_s=round(retry_after),
                max_s=round(MAX_RETRY_AFTER_SECONDS),
                action="not waiting; the request fails",
            )
            raise MaxRetryError(
                _pool,
                url or "",
                ResponseError(
                    f"Retry-After {retry_after:.0f} s exceeds {MAX_RETRY_AFTER_SECONDS:.0f} s"
                ),
            )
        new_retry = super().increment(method, url, response, error, _pool, _stacktrace)
        # The wait urllib3 is about to sleep: a (short) Retry-After, otherwise the backoff.
        wait = retry_after if retry_after else new_retry.get_backoff_time()
        cause = {"status": status} if status is not None else {"error": type(error).__name__}
        log_event(
            log,
            "http.retry",
            level=logging.WARNING,
            host=host,
            **cause,
            attempt=len(new_retry.history),
            wait_s=round(wait, 1),
        )
        return new_retry

    def _retry_after(self, response: Any) -> float | None:
        if response is None or not self.respect_retry_after_header:
            return None
        try:
            return self.get_retry_after(response)
        except InvalidHeader:
            return None


class TimeoutSession(requests.Session):
    """A requests.Session that applies a default timeout to every request."""

    def __init__(self, timeout: tuple[float, float] = DEFAULT_TIMEOUT) -> None:
        super().__init__()
        self.timeout = timeout

    def request(self, method: str | bytes, url: str | bytes, *args: Any, **kwargs: Any):  # type: ignore[override]
        kwargs.setdefault("timeout", self.timeout)
        return super().request(method, url, *args, **kwargs)


def build_session(
    total_retries: int = 5,
    backoff_factor: float = 1.0,
    timeout: tuple[float, float] = DEFAULT_TIMEOUT,
) -> requests.Session:
    """Return a session that retries idempotent requests on 429/5xx and connection errors.

    Backoff between attempts is backoff_factor * 2 ** (attempt - 1) seconds (1s, 2s, 4s, ...).
    A Retry-After header up to MAX_RETRY_AFTER_SECONDS is respected; a longer one ends the
    retries and returns that response. Every retry is logged (LoggedRetry).
    """
    retry = LoggedRetry(
        total=total_retries,
        connect=total_retries,
        read=total_retries,
        status=total_retries,
        backoff_factor=backoff_factor,
        status_forcelist=RETRY_STATUSES,
        allowed_methods=frozenset({"GET", "HEAD", "OPTIONS"}),
        respect_retry_after_header=True,
        raise_on_status=False,  # return the last response; callers use raise_for_status()
    )
    adapter = HTTPAdapter(max_retries=retry)

    session = TimeoutSession(timeout=timeout)
    session.mount("https://", adapter)
    session.mount("http://", adapter)
    session.headers.update({"User-Agent": USER_AGENT, "Accept": "application/json"})
    return session
