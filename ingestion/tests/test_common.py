from __future__ import annotations

import http.server
import logging
import socket
import threading
from collections.abc import Iterator

import pytest
import requests
import urllib3.util.retry

from ingestion.common import http as wl_http
from ingestion.common.http import DEFAULT_TIMEOUT, build_session
from ingestion.common.logging import format_event
from ingestion.common.s3 import S3ConfigError, put_json, s3_client
from ingestion.pipeline import is_transient


def test_s3_client_requires_credentials() -> None:
    with pytest.raises(S3ConfigError, match="S3_ACCESS_KEY, S3_SECRET_KEY"):
        s3_client(env={})


def test_s3_client_uses_generic_env_and_path_style() -> None:
    client = s3_client(
        env={
            "S3_ENDPOINT": "http://seaweedfs:8333",
            "S3_ACCESS_KEY": "a",
            "S3_SECRET_KEY": "b",
            "S3_REGION": "auto",
        }
    )
    assert client.meta.endpoint_url == "http://seaweedfs:8333"
    assert client.meta.region_name == "auto"
    assert client.meta.config.s3["addressing_style"] == "path"


def test_put_json_writes_bytes_and_metadata(s3) -> None:
    body = b'[{"date":"2026-11-17"}]'
    put_json("raw", "x/y.json", body, metadata={"http_status": 200})

    obj = s3.get_object(Bucket="raw", Key="x/y.json")
    assert obj["Body"].read() == body
    assert obj["Metadata"] == {"http_status": "200"}


def test_session_has_default_timeout_and_retries() -> None:
    session = build_session(total_retries=4)
    assert session.timeout == DEFAULT_TIMEOUT
    retry = session.get_adapter("https://example.com").max_retries
    assert retry.total == 4
    assert 429 in retry.status_forcelist and 503 in retry.status_forcelist


def test_format_event_quotes_values_with_spaces() -> None:
    line = format_event("x.done", key="a/b.json", reason="not yet published", rows=3)
    assert line == 'x.done key=a/b.json reason="not yet published" rows=3'


# --- retries: Retry-After cap and log lines (real urllib3 path, local server) -------------------


class Server:
    """Answers each GET with the next (status, headers) from a script; then 200 {}."""

    def __init__(self, script: list[tuple[int, dict[str, str]]]) -> None:
        self.script, self.requests = list(script), 0
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                outer.requests += 1
                status, headers = outer.script.pop(0) if outer.script else (200, {})
                self.send_response(status)
                for key, value in headers.items():
                    self.send_header(key, value)
                self.send_header("Content-Length", "2")
                self.end_headers()
                self.wfile.write(b"{}")

            def log_message(self, *args: object) -> None:
                pass

        self.httpd = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.httpd.server_port}/v1/forecast"


@pytest.fixture
def slept(monkeypatch: pytest.MonkeyPatch) -> Iterator[list[float]]:
    """urllib3's sleeps, recorded instead of slept."""
    waits: list[float] = []
    monkeypatch.setattr(urllib3.util.retry.time, "sleep", waits.append)
    yield waits


def retry_lines(caplog: pytest.LogCaptureFixture) -> list[str]:
    return [r.getMessage() for r in caplog.records if r.name == wl_http.__name__]


def test_long_retry_after_is_not_slept_on(
    slept: list[float], caplog: pytest.LogCaptureFixture
) -> None:
    server = Server([(429, {"Retry-After": "2700"})])
    with caplog.at_level(logging.INFO):
        response = build_session().get(server.url)
    assert response.status_code == 429 and server.requests == 1
    assert slept == []
    (line,) = retry_lines(caplog)
    assert line.startswith("http.retry_after_too_long host=127.0.0.1 status=429")
    assert "retry_after_s=2700 max_s=120" in line
    # The caller's raise_for_status() turns it into an error the runner retries (ADR-0017).
    with pytest.raises(requests.HTTPError) as exc:
        response.raise_for_status()
    assert is_transient(exc.value)


def test_retry_after_as_a_far_http_date_is_capped_too(slept: list[float]) -> None:
    server = Server([(503, {"Retry-After": "Fri, 31 Dec 2100 23:59:59 GMT"})])
    assert build_session().get(server.url).status_code == 503
    assert slept == [] and server.requests == 1


def test_short_retry_after_is_honoured_and_logged(
    slept: list[float], caplog: pytest.LogCaptureFixture
) -> None:
    server = Server([(429, {"Retry-After": "120"})])  # exactly the cap: still waited on
    with caplog.at_level(logging.INFO):
        response = build_session().get(server.url)
    assert response.status_code == 200 and server.requests == 2
    assert slept == [120]
    assert retry_lines(caplog) == ["http.retry host=127.0.0.1 status=429 attempt=1 wait_s=120"]


def test_backoff_retries_are_logged_with_their_wait(
    slept: list[float], caplog: pytest.LogCaptureFixture
) -> None:
    server = Server([(503, {}), (503, {}), (502, {})])
    with caplog.at_level(logging.INFO):
        assert build_session().get(server.url).status_code == 200
    # urllib3 2.x: no wait before the first retry, then backoff_factor * 2 ** (n - 1).
    assert retry_lines(caplog) == [
        "http.retry host=127.0.0.1 status=503 attempt=1 wait_s=0",
        "http.retry host=127.0.0.1 status=503 attempt=2 wait_s=2.0",
        "http.retry host=127.0.0.1 status=502 attempt=3 wait_s=4.0",
    ]
    assert slept == [2.0, 4.0]


def test_connection_errors_are_logged_with_the_error_type(
    slept: list[float], caplog: pytest.LogCaptureFixture
) -> None:
    with socket.socket() as sock:  # a free port with nothing listening on it
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    with caplog.at_level(logging.INFO), pytest.raises(requests.ConnectionError):
        build_session(total_retries=2).get(f"http://127.0.0.1:{port}/")
    assert retry_lines(caplog) == [
        "http.retry host=127.0.0.1 error=NewConnectionError attempt=1 wait_s=0",
        "http.retry host=127.0.0.1 error=NewConnectionError attempt=2 wait_s=2.0",
    ]
