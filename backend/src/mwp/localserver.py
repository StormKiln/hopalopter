"""Local dev harness: a stdlib HTTP adapter around the Lambda handler plus a key-checking CDN.

Not for production. Both servers bind to 127.0.0.1 only. Run via `make backend-local`.
"""

from __future__ import annotations

import argparse
import base64
import hmac
import logging
import mimetypes
import os
import re
import signal
import sys
import threading
import time
import urllib.parse
from collections.abc import Callable, Collection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

import boto3
from boto3.dynamodb.conditions import Attr

from mwp import handler as lambda_handler
from mwp.audiokeys import key_id
from mwp.localguard import loopback_endpoint_error
from mwp.repo import TABLE_NAME

log = logging.getLogger("mwp.localserver")

HOST = "127.0.0.1"
CHUNK = 64 * 1024
CONTENT_TYPES = {
    ".json": "application/json",
    ".m4a": "audio/mp4",
    ".mp3": "audio/mpeg",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
}


def _real_handler() -> Callable[[dict[str, Any], object], dict[str, Any]]:
    return lambda_handler.handler


# Indirection so tests can substitute the Lambda handler.
_lambda_handler = _real_handler


def _log_path(raw: str) -> str:
    return urllib.parse.urlsplit(raw).path


_K_RE = re.compile(r"([?&;]k)=[^\s&]*")


class _QuietLogMixin(BaseHTTPRequestHandler):
    """Access log with the query string (which holds the audio key) removed."""

    def log_request(self, code: Any = "-", size: Any = "-") -> None:
        sys.stderr.write(f"{self.command} {_log_path(self.path)} -> {code}\n")

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        text = _K_RE.sub(r"\1=<redacted>", format % args)
        sys.stderr.write(f"{self.address_string()} {text}\n")


class _ApiHandler(_QuietLogMixin):
    protocol_version = "HTTP/1.1"

    def _dispatch(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        if length > 2 * lambda_handler.MAX_BODY_BYTES:
            remaining = length  # drain without buffering so the client sees the 413
            while remaining > 0 and (chunk := self.rfile.read(min(CHUNK, remaining))):
                remaining -= len(chunk)
            self._send(413, [("Content-Type", "application/json")], b'{"error":"too_large"}')
            return
        raw = self.rfile.read(length) if length > 0 else b""
        try:
            body, b64 = raw.decode(), False
        except UnicodeDecodeError:
            body, b64 = base64.b64encode(raw).decode(), True
        path = _log_path(self.path)
        event = {
            "version": "2.0",
            "routeKey": f"{self.command} {path}",
            "rawPath": path,
            "rawQueryString": urllib.parse.urlsplit(self.path).query,
            "requestContext": {
                "http": {
                    "method": self.command,
                    "path": path,
                    "sourceIp": self.client_address[0],
                }
            },
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": body,
            "isBase64Encoded": b64,
        }
        try:
            resp = _lambda_handler()(event, None)
        except Exception:
            log.exception("handler raised")
            resp = {"statusCode": 502, "body": '{"message":"Bad Gateway"}'}
        text = str(resp.get("body") or "")
        body = base64.b64decode(text) if resp.get("isBase64Encoded") else text.encode()
        headers: list[tuple[str, str]] = []
        for k, v in (resp.get("headers") or {}).items():
            headers.append((k, str(v)))
        for k, vals in (resp.get("multiValueHeaders") or {}).items():
            headers += [(k, str(v)) for v in vals]
        headers += [("Set-Cookie", str(c)) for c in resp.get("cookies") or []]
        self._send(int(resp["statusCode"]), headers, body)

    def _send(self, status: int, headers: list[tuple[str, str]], body: bytes) -> None:
        self.send_response(status)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = _dispatch  # noqa: N815


def make_api_server(host: str, port: int) -> ThreadingHTTPServer:
    server = ThreadingHTTPServer((host, port), _ApiHandler)
    server.daemon_threads = True
    return server


def _parse_range(header: str, size: int) -> tuple[int, int] | None | str:
    """Return (start, end) inclusive, None to ignore the header, or "bad" if unsatisfiable."""
    unit, _, spec = header.partition("=")
    if unit.strip().lower() != "bytes" or "," in spec:
        return None
    first, dash, last = spec.strip().partition("-")
    if not dash:
        return None
    try:
        if first == "":
            n = int(last)
            if n <= 0:
                return "bad"
            return max(size - n, 0), size - 1
        start = int(first)
        end = int(last) if last else size - 1
    except ValueError:
        return None
    if start >= size or end < start:
        return "bad"
    return start, min(end, size - 1)


# Same CORS headers as the CloudFront response headers policy (infra/modules/audio-cdn).
CDN_CORS_HEADERS = (
    ("Access-Control-Allow-Origin", "*"),
    ("Access-Control-Expose-Headers", "Content-Range, Content-Length, Accept-Ranges"),
)
# Mirrors the 204 the CloudFront viewer-request function (function.js) returns for OPTIONS.
CDN_PREFLIGHT_HEADERS = (
    ("Access-Control-Allow-Origin", "*"),
    ("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS"),
    ("Access-Control-Allow-Headers", "Range"),
    ("Access-Control-Max-Age", "86400"),
)


FAMILY_KEY_CACHE_S = 2.0


def table_key_ids(
    table: Any, clock: Callable[[], float] = time.monotonic
) -> Callable[[], set[str]]:
    """The key ids the edge would find in the KVS for active families: `keyId` and, during a
    rotation, `previousKeyId`, read from the local table's AUDIOKEY items (a scan, cached for 2 s).
    The local CDN hashes the supplied key and looks it up, like `function.js` does. A pending,
    disabled or never-issued key is not in it."""
    cached: tuple[float, set[str]] | None = None

    def ids() -> set[str]:
        nonlocal cached
        now = clock()
        if cached is None or now - cached[0] >= FAMILY_KEY_CACHE_S:
            kwargs: dict[str, Any] = {
                "FilterExpression": Attr("sk").eq("AUDIOKEY") & Attr("state").eq("active"),
                "ConsistentRead": True,
            }
            found: set[str] = set()
            while True:
                page = table.scan(**kwargs)
                for item in page["Items"]:
                    found |= {str(item[a]) for a in ("keyId", "previousKeyId") if item.get(a)}
                if "LastEvaluatedKey" not in page:
                    break
                kwargs["ExclusiveStartKey"] = page["LastEvaluatedKey"]
            cached = (now, found)
        return cached[1]

    return ids


def _make_cdn_handler(
    root: Path, key: Callable[[], str], family_key_ids: Callable[[], Collection[str]]
) -> type[_QuietLogMixin]:
    root = root.resolve()

    class CdnHandler(_QuietLogMixin):
        protocol_version = "HTTP/1.1"

        def end_headers(self) -> None:
            for name, value in CDN_CORS_HEADERS:
                self.send_header(name, value)
            super().end_headers()

        def _preflight(self) -> None:
            self.send_response(204)
            for name, value in CDN_PREFLIGHT_HEADERS:
                self.send_header(name, value)
            self.send_header("Content-Length", "0")
            super().end_headers()  # preflight carries exactly CDN_PREFLIGHT_HEADERS

        def _text(self, status: int, text: str, extra: dict[str, str] | None = None) -> None:
            body = text.encode()
            self.send_response(status)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def _resolve(self, path: str) -> Path | None:
            decoded = urllib.parse.unquote(path)
            parts = decoded.split("/")
            if "\x00" in decoded or "\\" in decoded or ".." in parts:
                return None
            target = (root / decoded.lstrip("/")).resolve()
            return target if target.is_relative_to(root) else None

        def _serve(self) -> None:
            parts = urllib.parse.urlsplit(self.path)
            supplied = urllib.parse.parse_qs(parts.query).get("k", [""])[0]
            if not supplied or not (
                key_id(supplied) in family_key_ids()
                or hmac.compare_digest(supplied.encode(), key().encode())
            ):
                self._text(403, "forbidden")
                return
            target = self._resolve(parts.path)
            if target is None:
                self._text(400, "bad path")
                return
            if not target.is_file():
                self._text(404, "not found")
                return
            size = target.stat().st_size
            ctype = CONTENT_TYPES.get(target.suffix.lower()) or (
                mimetypes.guess_type(target.name)[0] or "application/octet-stream"
            )
            start, end, status = 0, size - 1, 200
            header = self.headers.get("Range")
            if header:
                rng = _parse_range(header, size)
                if rng == "bad":
                    self._text(416, "range not satisfiable", {"Content-Range": f"bytes */{size}"})
                    return
                if isinstance(rng, tuple):
                    (start, end), status = rng, 206
            length = end - start + 1 if size else 0
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(length))
            if status == 206:
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            self.end_headers()
            if self.command == "HEAD" or length == 0:
                return
            with target.open("rb") as f:
                f.seek(start)
                remaining = length
                while remaining > 0 and (chunk := f.read(min(CHUNK, remaining))):
                    self.wfile.write(chunk)
                    remaining -= len(chunk)

        do_GET = do_HEAD = _serve  # noqa: N815
        do_OPTIONS = _preflight  # noqa: N815

    return CdnHandler


def make_cdn_server(
    host: str,
    port: int,
    root: Path,
    key: Callable[[], str],
    family_key_ids: Callable[[], Collection[str]] = lambda: (),
) -> ThreadingHTTPServer:
    """`key` is the shared legacy key; `family_key_ids` the ids of the active per-family keys."""
    server = ThreadingHTTPServer((host, port), _make_cdn_handler(root, key, family_key_ids))
    server.daemon_threads = True
    return server


def _ssm_key(param: str) -> Callable[[], str]:
    client = boto3.client("ssm")

    def fetch() -> str:
        resp = client.get_parameter(Name=param, WithDecryption=True)
        return str(resp["Parameter"]["Value"])

    return fetch


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--api-port", type=int, default=8787)
    p.add_argument("--cdn-port", type=int, default=8788)
    p.add_argument("--cdn-root", type=Path, required=True)
    args = p.parse_args(argv)
    if (err := loopback_endpoint_error(os.environ)) is not None:
        print(f"refusing to start: {err}", file=sys.stderr)
        return 2
    logging.basicConfig(level=logging.INFO)
    api = make_api_server(HOST, args.api_port)
    table = boto3.resource("dynamodb").Table(os.environ.get("TABLE_NAME", TABLE_NAME))
    cdn = make_cdn_server(
        HOST,
        args.cdn_port,
        args.cdn_root,
        _ssm_key(os.environ["AUDIO_KEY_PARAM"]),
        table_key_ids(table),
    )
    stop = threading.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stop.set())
    for srv in (api, cdn):
        threading.Thread(target=srv.serve_forever, daemon=True).start()
    print(f"API on http://{HOST}:{args.api_port}  CDN on http://{HOST}:{args.cdn_port}", flush=True)
    # A timed wait: on macOS a bare Event.wait() blocks in a condition variable that signals
    # don't interrupt, so the SIGTERM handler would never run and the process would hang.
    while not stop.wait(0.2):
        pass
    api.shutdown()
    cdn.shutdown()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
