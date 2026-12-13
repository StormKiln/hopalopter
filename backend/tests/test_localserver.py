import json
import os
import threading
import urllib.error
import urllib.request
from collections.abc import Iterator
from http.server import ThreadingHTTPServer
from pathlib import Path
from typing import Any

import boto3
import pytest

from mwp import admin, localserver
from mwp.audiokeys import FamilyKeys, key_id
from mwp.auth import Auth

AUDIO_KEY = "localdevaudiokey0123456789abcdef"


def _serve(server: ThreadingHTTPServer) -> Iterator[str]:
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()
    yield f"http://127.0.0.1:{server.server_address[1]}"
    server.shutdown()
    server.server_close()
    t.join(5)


def _open(
    url: str,
    *,
    data: bytes | None = None,
    headers: dict[str, str] | None = None,
    method: str | None = None,
) -> tuple[int, dict[str, str], bytes]:
    req = urllib.request.Request(url, data=data, headers=headers or {}, method=method)
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, dict(r.headers), r.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


@pytest.fixture
def captured(monkeypatch: pytest.MonkeyPatch) -> list[dict[str, Any]]:
    events: list[dict[str, Any]] = []

    def fake(event: dict[str, Any], context: object) -> dict[str, Any]:
        events.append(event)
        return {
            "statusCode": 418,
            "headers": {"Content-Type": "application/json", "X-Test": "1"},
            "body": '{"error":"teapot"}',
        }

    monkeypatch.setattr(localserver, "_lambda_handler", lambda: fake)
    return events


@pytest.fixture
def fake_api(captured: list[dict[str, Any]]) -> Iterator[str]:
    yield from _serve(localserver.make_api_server("127.0.0.1", 0))


def test_adapter_builds_v2_event(fake_api: str, captured: list[dict[str, Any]]) -> None:
    status, headers, body = _open(
        fake_api + "/sync", data=b'{"a":1}', headers={"Authorization": "Bearer abc", "X-Foo": "B"}
    )
    assert (status, json.loads(body)) == (418, {"error": "teapot"})
    assert headers["X-Test"] == "1"
    (event,) = captured
    assert event["routeKey"] == "POST /sync"
    assert event["requestContext"]["http"]["sourceIp"] == "127.0.0.1"
    assert event["headers"]["authorization"] == "Bearer abc"
    assert event["headers"]["x-foo"] == "B"
    assert event["body"] == '{"a":1}'
    assert event["isBase64Encoded"] is False


def test_adapter_routes_other_methods_and_paths_through(
    fake_api: str, captured: list[dict[str, Any]]
) -> None:
    _open(fake_api + "/nope?x=1", method="GET")
    assert captured[0]["routeKey"] == "GET /nope"
    assert captured[0]["body"] == ""


def test_adapter_non_utf8_body_is_base64(fake_api: str, captured: list[dict[str, Any]]) -> None:
    _open(fake_api + "/sync", data=b"\xff\xfe")
    assert captured[0]["isBase64Encoded"] is True


def test_adapter_rejects_huge_declared_body(fake_api: str, captured: list[dict[str, Any]]) -> None:
    status, _, body = _open(fake_api + "/sync", data=b"x" * (3 * 1024 * 1024))
    assert status == 413
    assert json.loads(body) == {"error": "too_large"}
    assert captured == []


@pytest.fixture
def real_api(env: Any, monkeypatch: pytest.MonkeyPatch) -> Iterator[str]:
    monkeypatch.setattr(localserver, "_lambda_handler", localserver._real_handler)
    yield from _serve(localserver.make_api_server("127.0.0.1", 0))


@pytest.fixture
def env(monkeypatch: pytest.MonkeyPatch) -> Iterator[Any]:
    from moto import mock_aws

    from mwp import handler as h
    from mwp.repo import TABLE_SPEC

    with mock_aws():
        table = boto3.resource("dynamodb").create_table(**TABLE_SPEC)
        boto3.client("ssm").put_parameter(
            Name="/mwp/audio-key", Value=AUDIO_KEY, Type="SecureString"
        )
        monkeypatch.setenv("TABLE_NAME", table.name)
        monkeypatch.setenv("AUDIO_KEY_PARAM", "/mwp/audio-key")
        monkeypatch.setenv("CDN_BASE", "http://127.0.0.1:8788")
        h._reset_deps()
        yield table
        h._reset_deps()


def _post(base: str, path: str, body: Any, token: str | None = None) -> tuple[int, Any]:
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    status, _, raw = _open(base + path, data=json.dumps(body).encode(), headers=headers)
    return status, json.loads(raw)


def test_redeem_then_sync_round_trip(real_api: str, env: Any) -> None:
    auth = Auth(env)
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    status, paired = _post(real_api, "/pair/redeem", {"code": code, "deviceName": "iPad"})
    assert status == 200
    assert paired["audioKey"] == AUDIO_KEY
    assert paired["cdnBase"] == "http://127.0.0.1:8788"
    op = {
        "type": "progress",
        "data": {
            "profileId": "p1",
            "episodeId": "e1",
            "positionSec": 12,
            "completed": False,
            "updatedAt": "2026-01-01T00:00:00.000Z",
            "deviceId": paired["deviceId"],
        },
    }
    status, resp = _post(real_api, "/sync", {"cursor": 0, "ops": [op]}, token=paired["token"])
    assert status == 200, resp
    assert resp["applied"] == 1
    assert resp["audioKey"] == AUDIO_KEY
    status, again = _post(real_api, "/sync", {"cursor": 0, "ops": []}, token=paired["token"])
    assert status == 200
    assert len(again["changes"]) == 1
    status, body = _post(real_api, "/sync", {"cursor": 0, "ops": []}, token="x" * 43)
    assert (status, body) == (401, {"error": "unauthorized"})


@pytest.fixture
def cdn(tmp_path: Path) -> Iterator[str]:
    root = tmp_path / "root"
    (root / "sub").mkdir(parents=True)
    (root / "catalog.json").write_text('{"ok":true}')
    (root / "sub" / "a.m4a").write_bytes(bytes(range(100)))
    (root / "sub" / "b.mp3").write_bytes(b"mp3")
    (tmp_path / "secret.txt").write_text("outside")
    (root / "link.txt").symlink_to(tmp_path / "secret.txt")
    yield from _serve(localserver.make_cdn_server("127.0.0.1", 0, root, lambda: AUDIO_KEY))


def test_cdn_requires_key(cdn: str) -> None:
    for url in ("/catalog.json", "/catalog.json?k=wrong", "/catalog.json?k="):
        status, _, body = _open(cdn + url)
        assert status == 403
        assert b"{" not in body


def test_cdn_serves_with_key_and_content_type(cdn: str) -> None:
    status, headers, body = _open(f"{cdn}/catalog.json?k={AUDIO_KEY}")
    assert (status, body) == (200, b'{"ok":true}')
    assert headers["Content-Type"] == "application/json"
    assert headers["Accept-Ranges"] == "bytes"
    _, h2, _ = _open(f"{cdn}/sub/a.m4a?k={AUDIO_KEY}")
    assert h2["Content-Type"] == "audio/mp4"
    _, h3, _ = _open(f"{cdn}/sub/b.mp3?k={AUDIO_KEY}")
    assert h3["Content-Type"] == "audio/mpeg"
    assert _open(f"{cdn}/missing.json?k={AUDIO_KEY}")[0] == 404


@pytest.mark.parametrize(
    ("rng", "expected", "content_range"),
    [
        ("bytes=10-19", bytes(range(10, 20)), "bytes 10-19/100"),
        ("bytes=90-", bytes(range(90, 100)), "bytes 90-99/100"),
        ("bytes=95-500", bytes(range(95, 100)), "bytes 95-99/100"),
        ("bytes=-5", bytes(range(95, 100)), "bytes 95-99/100"),
    ],
)
def test_cdn_range(cdn: str, rng: str, expected: bytes, content_range: str) -> None:
    status, headers, body = _open(f"{cdn}/sub/a.m4a?k={AUDIO_KEY}", headers={"Range": rng})
    assert status == 206
    assert body == expected
    assert headers["Content-Range"] == content_range


def test_cdn_unsatisfiable_range(cdn: str) -> None:
    status, headers, _ = _open(f"{cdn}/sub/a.m4a?k={AUDIO_KEY}", headers={"Range": "bytes=500-"})
    assert status == 416
    assert headers["Content-Range"] == "bytes */100"


CORS = {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Expose-Headers": "Content-Range, Content-Length, Accept-Ranges",
}


def _assert_cors(headers: dict[str, str]) -> None:
    got = {k.lower(): v for k, v in headers.items()}
    for name, value in CORS.items():
        assert got[name.lower()] == value
    assert "access-control-allow-credentials" not in got


def test_cdn_cors_on_200_206_403_404_416(cdn: str) -> None:
    url = f"{cdn}/sub/a.m4a?k={AUDIO_KEY}"
    assert _open(url)[0] == 200
    _assert_cors(_open(url)[1])
    status, headers, _ = _open(url, headers={"Range": "bytes=0-9"})
    assert status == 206
    _assert_cors(headers)
    status, headers, _ = _open(f"{cdn}/sub/a.m4a?k=wrong")
    assert status == 403
    _assert_cors(headers)
    status, headers, _ = _open(f"{cdn}/missing?k={AUDIO_KEY}")
    assert status == 404
    _assert_cors(headers)
    status, headers, _ = _open(url, headers={"Range": "bytes=500-"})
    assert status == 416
    _assert_cors(headers)


@pytest.mark.parametrize("query", ["", "?k=wrong", f"?k={AUDIO_KEY}"])
def test_cdn_options_preflight_needs_no_key(cdn: str, query: str) -> None:
    status, headers, body = _open(
        f"{cdn}/sub/a.m4a{query}",
        method="OPTIONS",
        headers={
            "Origin": "https://cast.example",
            "Access-Control-Request-Method": "GET",
            "Access-Control-Request-Headers": "range",
        },
    )
    assert (status, body) == (204, b"")
    got = {k.lower(): v for k, v in headers.items()}
    assert got["access-control-allow-origin"] == "*"
    assert got["access-control-allow-methods"] == "GET, HEAD, OPTIONS"
    assert got["access-control-allow-headers"] == "Range"
    assert got["access-control-max-age"] == "86400"


def test_cdn_blocks_traversal(cdn: str) -> None:
    import socket

    host, port = cdn.removeprefix("http://").split(":")
    for target in (
        f"/link.txt?k={AUDIO_KEY}",
        f"/../secret.txt?k={AUDIO_KEY}",
        f"/sub/../../secret.txt?k={AUDIO_KEY}",
        f"/%2e%2e/secret.txt?k={AUDIO_KEY}",
        f"/sub/%2e%2e%2f%2e%2e%2fsecret.txt?k={AUDIO_KEY}",
    ):
        with socket.create_connection((host, int(port))) as s:
            s.sendall(f"GET {target} HTTP/1.0\r\nHost: x\r\n\r\n".encode())
            data = b""
            while chunk := s.recv(4096):
                data += chunk
        assert b"outside" not in data
        assert data.split(b" ", 2)[1] in {b"400", b"403", b"404"}


def test_cdn_logs_no_query(cdn: str, capsys: pytest.CaptureFixture[str]) -> None:
    _open(f"{cdn}/catalog.json?k={AUDIO_KEY}")
    err = capsys.readouterr().err
    assert "/catalog.json" in err
    assert AUDIO_KEY not in err


def test_dump_excludes_secrets(
    env: Any, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    auth = Auth(env, keys=FamilyKeys(env, lambda: AUDIO_KEY))
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    paired = auth.redeem(code, "iPad", "203.0.113.5")
    monkeypatch.setenv("MWP_TABLE", env.name)
    assert admin.main(["dump", "--family", fid]) == 0
    out = capsys.readouterr().out
    items = json.loads(out)
    assert any(i["sk"].startswith("DEVICE#") for i in items)
    assert "tokenHash" not in out
    assert paired.token not in out
    assert not any(str(i["pk"]).startswith("TOKEN#") for i in items)
    assert admin.main(["dump", "--family", "nope"]) == 1


def test_main_refuses_non_loopback_endpoint(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], tmp_path: Path
) -> None:
    for value in (None, "https://dynamodb.us-east-1.amazonaws.com", "http://10.0.0.5:5005"):
        if value is None:
            monkeypatch.delenv("AWS_ENDPOINT_URL", raising=False)
        else:
            monkeypatch.setenv("AWS_ENDPOINT_URL", value)
        assert localserver.main(["--cdn-root", str(tmp_path)]) == 2
        assert "refusing to start" in capsys.readouterr().err


def test_malformed_request_log_redacts_key(cdn: str, capsys: pytest.CaptureFixture[str]) -> None:
    import socket

    host, port = cdn.removeprefix("http://").split(":")
    with socket.create_connection((host, int(port))) as s:
        s.sendall(f"GET /x?k={AUDIO_KEY} BOGUS/9.9 EXTRA\r\n\r\n".encode())
        while s.recv(4096):
            pass
    err = capsys.readouterr().err
    assert AUDIO_KEY not in err


def test_adapter_decodes_base64_response_and_passes_cookies(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import base64

    def fake(event: dict[str, Any], context: object) -> dict[str, Any]:
        return {
            "statusCode": 200,
            "isBase64Encoded": True,
            "body": base64.b64encode(b"\x00\xffbin").decode(),
            "headers": {"Content-Type": "application/octet-stream"},
            "multiValueHeaders": {"X-Multi": ["a", "b"]},
            "cookies": ["c1=1", "c2=2"],
        }

    monkeypatch.setattr(localserver, "_lambda_handler", lambda: fake)
    gen = _serve(localserver.make_api_server("127.0.0.1", 0))
    base = next(gen)
    req = urllib.request.Request(base + "/sync", data=b"{}")
    with urllib.request.urlopen(req) as r:
        assert r.read() == b"\x00\xffbin"
        assert r.headers.get_all("X-Multi") == ["a", "b"]
        assert r.headers.get_all("Set-Cookie") == ["c1=1", "c2=2"]
    gen.close()


def test_main_stops_on_sigterm(tmp_path: Path) -> None:
    """make e2e-local / backend-local stop the adapter with SIGTERM; it must exit promptly."""
    import signal
    import socket
    import subprocess
    import sys
    import time

    def free_port() -> int:
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            return int(s.getsockname()[1])

    api, cdn = free_port(), free_port()
    env = {
        **os.environ,
        "AWS_ENDPOINT_URL": "http://127.0.0.1:1",
        "AWS_ACCESS_KEY_ID": "x",
        "AWS_SECRET_ACCESS_KEY": "x",
        "AWS_DEFAULT_REGION": "us-east-1",
        "AUDIO_KEY_PARAM": "/mwp/audio-key",
    }
    proc = subprocess.Popen(
        [sys.executable, "-m", "mwp.localserver", "--api-port", str(api), "--cdn-port", str(cdn)]
        + ["--cdn-root", str(tmp_path)],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    try:
        assert proc.stdout is not None
        for _ in range(50):  # botocore may log first
            if b"API on" in proc.stdout.readline():
                break
        else:
            raise AssertionError("the adapter did not start")
        time.sleep(0.2)  # the main thread is now waiting for a signal
        proc.send_signal(signal.SIGTERM)
        assert proc.wait(timeout=5) == 0
    finally:
        proc.kill()
        proc.wait()


# per-family keys at the local CDN -----------------------------------------------------------------

FAMILY_KEY = "familykey0123456789abcdefABCDEFGHIJ"


@pytest.fixture
def cdn_with_family_keys(tmp_path: Path) -> Iterator[tuple[str, set[str]]]:
    root = tmp_path / "root"
    root.mkdir()
    (root / "catalog.json").write_text('{"ok":true}')
    ids = {key_id(FAMILY_KEY)}
    yield from (
        (url, ids)
        for url in _serve(
            localserver.make_cdn_server("127.0.0.1", 0, root, lambda: AUDIO_KEY, lambda: ids)
        )
    )


def test_cdn_accepts_the_legacy_key_or_a_key_whose_hash_is_listed(
    cdn_with_family_keys: tuple[str, set[str]],
) -> None:
    cdn, ids = cdn_with_family_keys
    assert _open(f"{cdn}/catalog.json?k={AUDIO_KEY}")[0] == 200
    assert _open(f"{cdn}/catalog.json?k={FAMILY_KEY}")[0] == 200
    assert _open(f"{cdn}/catalog.json?k=wrong")[0] == 403
    assert _open(f"{cdn}/catalog.json")[0] == 403
    assert _open(f"{cdn}/catalog.json?k={key_id(FAMILY_KEY)}")[0] == 403  # the hash is not a key
    ids.clear()  # a disabled family's key stops working
    assert _open(f"{cdn}/catalog.json?k={FAMILY_KEY}")[0] == 403
    assert _open(f"{cdn}/catalog.json?k={AUDIO_KEY}")[0] == 200


class _Ticker:
    def __init__(self) -> None:
        self.now = 100.0

    def __call__(self) -> float:
        return self.now


def test_key_ids_come_from_active_audiokey_items_with_a_two_second_cache(env: Any) -> None:
    ticker = _Ticker()
    source = localserver.table_key_ids(env, clock=ticker)

    def put(fid: str, **attrs: Any) -> None:
        env.put_item(Item={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY", **attrs})

    put("a", state="active", audioKey="x", keyId="id-a", previousKeyId="id-a-old")  # rotating
    put("b", state="disabled", audioKey="x", keyId="id-b")
    put("c", pendingKey="x", pendingKeyId="id-c", keyedAtCreation=False)
    put("d", keyedAtCreation=True)
    assert source() == {"id-a", "id-a-old"}  # active only: not disabled, not pending
    put("e", state="active", audioKey="x", keyId="id-e")
    ticker.now += 1.9
    assert source() == {"id-a", "id-a-old"}  # cached
    ticker.now += 0.2
    assert source() == {"id-a", "id-a-old", "id-e"}


def test_a_promoted_key_plays_locally_and_the_rotated_one_until_it_is_retired(
    env: Any, tmp_path: Path
) -> None:
    """The admin CLI's issue, then the local CDN: the KVS contract, end to end, with no AWS."""
    from mwp import keyadmin
    from mwp.edgekeys import FakeEdgeKeys

    root = tmp_path / "root"
    root.mkdir()
    (root / "catalog.json").write_text("{}")
    svc = keyadmin.Services(
        table=env,
        keys=FamilyKeys(env, None),
        edge=FakeEdgeKeys(),
        probe=lambda key: 200,
        now=lambda: 1,
        say=lambda _m: None,
    )
    fid = Auth(env).create_family()
    ticker = _Ticker()
    ids = localserver.table_key_ids(env, clock=ticker)
    for server in _serve(localserver.make_cdn_server("127.0.0.1", 0, root, lambda: AUDIO_KEY, ids)):
        keyadmin.issue(svc, fid, settle=0)
        k1 = FamilyKeys(env, None).item(fid)["audioKey"]
        ticker.now += 3
        assert _open(f"{server}/catalog.json?k={k1}")[0] == 200
        keyadmin.issue(svc, fid, settle=0)
        k2 = FamilyKeys(env, None).item(fid)["audioKey"]
        ticker.now += 3
        assert [_open(f"{server}/catalog.json?k={k}")[0] for k in (k1, k2)] == [200, 200]
