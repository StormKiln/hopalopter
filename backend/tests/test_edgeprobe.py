import threading
import urllib.error
from collections.abc import Iterator
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

import pytest

from mwp import edgeprobe

REAL_MAKE_PROBE = edgeprobe.make_probe  # conftest replaces it with a guard


class _Handler(BaseHTTPRequestHandler):
    seen: list[tuple[str, str]] = []

    def do_HEAD(self) -> None:  # noqa: N802
        self.seen.append((self.command, self.path))
        if "k=good" in self.path:
            self.send_response(200)
        elif "k=moved" in self.path:
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1:1/elsewhere")
        else:
            self.send_response(403)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args: Any) -> None:
        pass


@pytest.fixture
def base() -> Iterator[str]:
    _Handler.seen = []
    server = ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield f"http://127.0.0.1:{server.server_address[1]}"
    server.shutdown()
    server.server_close()


def test_head_status_sends_a_head_for_the_catalogue_with_the_key(base: str) -> None:
    assert edgeprobe.head_status(base, "good") == 200
    assert edgeprobe.head_status(base, "bad") == 403
    assert _Handler.seen[0] == ("HEAD", "/catalog.json?k=good")


def test_a_redirect_is_a_status_not_followed(base: str) -> None:
    assert edgeprobe.head_status(base, "moved") == 302


def test_a_connection_failure_raises_and_the_caller_reports_the_class(base: str) -> None:
    with pytest.raises(urllib.error.URLError):
        edgeprobe.head_status("http://127.0.0.1:1", "good")


class _Paginator:
    def __init__(self, items: list[dict[str, str]]) -> None:
        self.items = items

    def paginate(self) -> list[dict[str, Any]]:
        return [{"DistributionList": {"Items": self.items}}]


class _CloudFront:
    def __init__(self, items: list[dict[str, str]]) -> None:
        self.items = items

    def get_paginator(self, name: str) -> _Paginator:
        assert name == "list_distributions"
        return _Paginator(self.items)


def test_the_distribution_is_found_by_its_comment() -> None:
    cf = _CloudFront(
        [
            {"Comment": "something else", "DomainName": "other.example"},
            {"Comment": "mwp audio", "DomainName": "audio.example"},
        ]
    )
    assert edgeprobe.distribution_domain(cf) == "audio.example"


@pytest.mark.parametrize("items", [[], [{"Comment": "mwp audio", "DomainName": "a"}] * 2])
def test_zero_or_two_audio_distributions_is_an_error(items: list[dict[str, str]]) -> None:
    with pytest.raises(LookupError):
        edgeprobe.distribution_domain(_CloudFront(items))


def test_make_probe_is_none_under_the_local_harness(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("MWP_LOCAL", "1")
    assert REAL_MAKE_PROBE() is None
