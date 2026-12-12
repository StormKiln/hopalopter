import base64
import json
import logging
import uuid
from collections.abc import Iterator
from typing import Any

import boto3
import pytest
from moto import mock_aws

from mwp import handler as h
from mwp.auth import Auth
from mwp.repo import TABLE_SPEC
from mwp.wire import format_ms

AUDIO_KEY = "k3y-secret-value"
CDN_BASE = "https://d111.cloudfront.net"


@pytest.fixture
def env(monkeypatch: pytest.MonkeyPatch) -> Iterator[Any]:
    with mock_aws():
        table = boto3.resource("dynamodb").create_table(**TABLE_SPEC)
        boto3.client("ssm").put_parameter(
            Name="/mwp/audio-key", Value=AUDIO_KEY, Type="SecureString"
        )
        monkeypatch.setenv("TABLE_NAME", table.name)
        monkeypatch.setenv("AUDIO_KEY_PARAM", "/mwp/audio-key")
        monkeypatch.setenv("CDN_BASE", CDN_BASE)
        h._reset_deps()
        yield table
        h._reset_deps()


def call(
    path: str,
    body: Any = None,
    *,
    token: str | None = None,
    method: str = "POST",
    raw_body: str | None = None,
    ip: str = "203.0.113.5",
    b64: bool = False,
    headers: dict[str, str] | None = None,
) -> tuple[int, dict[str, Any]]:
    payload = raw_body if raw_body is not None else json.dumps(body)
    hdrs = dict(headers or {})
    if token:
        hdrs["authorization"] = f"Bearer {token}"
    if b64:
        payload = base64.b64encode(payload.encode()).decode()
    event = {
        "routeKey": f"{method} {path}",
        "requestContext": {"http": {"method": method, "path": path, "sourceIp": ip}},
        "headers": hdrs,
        "body": payload,
        "isBase64Encoded": b64,
    }
    resp = h.handler(event, None)
    assert resp["headers"]["Content-Type"] == "application/json"
    return resp["statusCode"], json.loads(resp["body"])


def pair(table: Any, name: str = "iPad", family_id: str | None = None) -> dict[str, Any]:
    auth = Auth(table)
    fid = family_id or auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    status, body = call("/pair/redeem", {"code": code, "deviceName": name})
    assert status == 200, body
    return body


def progress(dev: dict[str, Any], pos: float = 10, at: str = "2026-01-01T00:00:00.000Z") -> dict:
    return {
        "type": "progress",
        "data": {
            "profileId": "p1",
            "episodeId": "e1",
            "positionSec": pos,
            "updatedAt": at,
            "deviceId": dev["deviceId"],
        },
    }


def favourite(
    dev: dict[str, Any], on: Any = True, at: str = "2026-01-01T00:00:00.000Z", ep: str = "e1"
) -> dict:
    return {
        "type": "favourite",
        "data": {
            "profileId": "p1",
            "episodeId": ep,
            "isFavourite": on,
            "updatedAt": at,
            "deviceId": dev["deviceId"],
        },
    }


def test_round_trip_between_two_devices(env: Any) -> None:
    a = pair(env)
    code_status, code_body = call("/pair/codes", {}, token=a["token"])
    assert code_status == 200
    assert len(code_body["code"]) == 6 and code_body["expiresAt"].endswith("Z")
    status, b = call("/pair/redeem", {"code": code_body["code"], "deviceName": "iPhone"})
    assert status == 200
    assert b["familyId"] == a["familyId"] and b["audioKey"] == AUDIO_KEY

    op = progress(a, 42)
    status, resp = call("/sync", {"ops": [op], "cursor": 0}, token=a["token"])
    assert status == 200 and resp["applied"] == 1

    status, resp = call("/sync", {"ops": [], "cursor": 0}, token=b["token"])
    assert status == 200
    assert resp["changes"] == [op] and resp["hasMore"] is False and resp["cursor"] >= 1


def test_retry_applies_zero(env: Any) -> None:
    a = pair(env)
    body = {"ops": [progress(a)], "cursor": 0}
    assert call("/sync", body, token=a["token"])[1]["applied"] == 1
    assert call("/sync", body, token=a["token"])[1]["applied"] == 0


@pytest.mark.parametrize("path", ["/sync", "/pair/codes"])
def test_revoked_token_is_401(env: Any, path: str) -> None:
    a = pair(env)
    Auth(env).revoke(a["familyId"], a["deviceId"])
    status, body = call(path, {"ops": [], "cursor": 0}, token=a["token"])
    assert (status, body) == (401, {"error": "unauthorized"})


@pytest.mark.parametrize(
    "headers",
    [{}, {"authorization": "Basic abc"}, {"authorization": "Bearer"}, {"authorization": "x"}],
)
def test_missing_or_malformed_bearer_is_401(env: Any, headers: dict[str, str]) -> None:
    for path in ("/sync", "/pair/codes"):
        assert call(path, {"ops": [], "cursor": 0}, headers=headers)[0] == 401


def test_header_name_case_insensitive(env: Any) -> None:
    a = pair(env)
    status, _ = call(
        "/sync", {"ops": [], "cursor": 0}, headers={"Authorization": f"bearer {a['token']}"}
    )
    assert status == 200


def test_too_many_ops_413(env: Any) -> None:
    a = pair(env)
    ops = [progress(a)] * 501
    assert call("/sync", {"ops": ops, "cursor": 0}, token=a["token"]) == (
        413,
        {"error": "too_many_ops"},
    )


def test_invalid_op_rejects_whole_batch(env: Any) -> None:
    a = pair(env)
    bad = {"type": "progress", "data": {"profileId": "p1"}}
    status, body = call("/sync", {"ops": [progress(a), bad], "cursor": 0}, token=a["token"])
    assert (status, body) == (400, {"error": "invalid_op", "index": 1})
    _, resp = call("/sync", {"ops": [], "cursor": 0}, token=a["token"])
    assert resp["changes"] == []


def test_device_mismatch_400_writes_nothing(env: Any) -> None:
    a = pair(env)
    b = pair(env, family_id=a["familyId"])
    ops = [progress(a), progress(b)]
    status, body = call("/sync", {"ops": ops, "cursor": 0}, token=a["token"])
    assert (status, body) == (400, {"error": "device_mismatch", "index": 1})
    assert call("/sync", {"ops": [], "cursor": 0}, token=a["token"])[1]["changes"] == []


def test_future_skew_rejected_with_index(env: Any) -> None:
    a = pair(env)
    far = format_ms(h._now_ms() + 25 * 3600 * 1000)
    listen = {
        "type": "listen",
        "data": {
            "id": str(uuid.uuid4()),
            "profileId": "p1",
            "episodeId": "e1",
            "completedAt": far,
            "deviceId": a["deviceId"],
        },
    }
    status, body = call("/sync", {"ops": [progress(a), listen], "cursor": 0}, token=a["token"])
    assert (status, body) == (400, {"error": "invalid_op", "index": 1})
    assert call("/sync", {"ops": [], "cursor": 0}, token=a["token"])[1]["changes"] == []
    near = format_ms(h._now_ms() + 3600 * 1000)
    assert call("/sync", {"ops": [progress(a, at=near)], "cursor": 0}, token=a["token"])[0] == 200


@pytest.mark.parametrize(
    ("body", "code"),
    [
        ({"ops": []}, "invalid_cursor"),
        ({"cursor": -1, "ops": []}, "invalid_cursor"),
        ({"cursor": 2**63, "ops": []}, "invalid_cursor"),
        ({"cursor": "0", "ops": []}, "invalid_cursor"),
        ({"cursor": True, "ops": []}, "invalid_cursor"),
        ({"cursor": 0}, "invalid_ops"),
        ({"cursor": 0, "ops": {}}, "invalid_ops"),
    ],
)
def test_bad_sync_shape_400(env: Any, body: dict[str, Any], code: str) -> None:
    a = pair(env)
    assert call("/sync", body, token=a["token"]) == (400, {"error": code})


def test_max_cursor_accepted(env: Any) -> None:
    a = pair(env)
    assert call("/sync", {"cursor": 2**63 - 1, "ops": []}, token=a["token"])[0] == 200


def test_invalid_json_400(env: Any) -> None:
    a = pair(env)
    assert call("/sync", raw_body="{nope", token=a["token"]) == (400, {"error": "invalid_json"})
    assert call("/pair/redeem", raw_body="[]") == (400, {"error": "invalid_json"})


def test_base64_body(env: Any) -> None:
    a = pair(env)
    status, resp = call("/sync", {"ops": [progress(a)], "cursor": 0}, token=a["token"], b64=True)
    assert status == 200 and resp["applied"] == 1


def test_body_over_1mb_413(env: Any) -> None:
    assert call("/pair/redeem", raw_body=" " * (1024 * 1024 + 1)) == (413, {"error": "too_large"})


def test_redeem_errors(env: Any) -> None:
    assert call("/pair/redeem", {"code": "ABCDEF", "deviceName": "x"}) == (
        400,
        {"error": "invalid_code"},
    )
    assert call("/pair/redeem", {"code": "ABCDEF", "deviceName": "  "})[1] == {
        "error": "invalid_device_name"
    }
    assert call("/pair/redeem", {"code": 5, "deviceName": "x"})[1] == {"error": "invalid_code"}


def test_redeem_rate_limited_429_uses_request_context_ip(env: Any) -> None:
    for _ in range(10):
        assert (
            call("/pair/redeem", {"code": "ABCDEF", "deviceName": "x"}, ip="198.51.100.1")[0] == 400
        )
    # spoofed header must not matter; the limited IP stays limited
    status, body = call(
        "/pair/redeem",
        {"code": "ABCDEF", "deviceName": "x"},
        ip="198.51.100.1",
        headers={"x-forwarded-for": "192.0.2.9"},
    )
    assert (status, body) == (429, {"error": "rate_limited"})
    other = call("/pair/redeem", {"code": "ABCDEF", "deviceName": "x"}, ip="198.51.100.2")
    assert other == (400, {"error": "invalid_code"})


def test_routing_errors(env: Any) -> None:
    assert call("/nope", {}) == (404, {"error": "not_found"})
    assert call("/sync", {}, method="GET") == (405, {"error": "method_not_allowed"})


def test_unexpected_exception_500_logged_not_echoed(
    env: Any, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    a = pair(env)

    def boom(*_a: Any, **_k: Any) -> None:
        raise RuntimeError("secret detail")

    monkeypatch.setattr("mwp.repo.Repo.changes_since", boom)
    with caplog.at_level(logging.ERROR):
        status, body = call("/sync", {"ops": [], "cursor": 0}, token=a["token"])
    assert (status, body) == (500, {"error": "internal"})
    assert "secret detail" in caplog.text


def test_audio_key_fetched_once_with_decryption(env: Any, monkeypatch: pytest.MonkeyPatch) -> None:
    calls: list[dict[str, Any]] = []
    real = boto3.client("ssm")

    class Spy:
        def get_parameter(self, **kw: Any) -> Any:
            calls.append(kw)
            return real.get_parameter(**kw)

    monkeypatch.setattr(h.boto3, "client", lambda name: Spy())
    pair(env)
    pair(env)
    assert calls == [{"Name": "/mwp/audio-key", "WithDecryption": True}]


def test_ssm_failure_does_not_burn_code(env: Any) -> None:
    auth = Auth(env)
    code, _ = auth.create_pairing_code(auth.create_family())
    boto3.client("ssm").delete_parameter(Name="/mwp/audio-key")
    assert call("/pair/redeem", {"code": code, "deviceName": "x"}) == (500, {"error": "internal"})
    boto3.client("ssm").put_parameter(Name="/mwp/audio-key", Value=AUDIO_KEY, Type="SecureString")
    status, body = call("/pair/redeem", {"code": code, "deviceName": "x"})
    assert status == 200 and body["audioKey"] == AUDIO_KEY


def test_routes_by_route_key_not_raw_path(env: Any) -> None:
    a = pair(env)
    event = {
        "routeKey": "POST /sync",
        "requestContext": {"http": {"method": "POST", "path": "/prod/sync", "sourceIp": "1.2.3.4"}},
        "headers": {"authorization": f"Bearer {a['token']}"},
        "body": json.dumps({"ops": [], "cursor": 0}),
    }
    assert h.handler(event, None)["statusCode"] == 200
    event["routeKey"] = "$default"
    assert h.handler(event, None)["statusCode"] == 404


def test_redeem_returns_cdn_base(env: Any) -> None:
    assert pair(env)["cdnBase"] == CDN_BASE


def test_sync_returns_audio_key(env: Any) -> None:
    a = pair(env)
    status, body = call("/sync", {"ops": [], "cursor": 0}, token=a["token"])
    assert status == 200 and body["audioKey"] == AUDIO_KEY


def test_audio_key_rotation_picked_up_after_ttl(env: Any) -> None:
    now = [1000.0]
    h._deps().clock = lambda: now[0]
    a = pair(env)
    ssm = boto3.client("ssm")
    ssm.put_parameter(Name="/mwp/audio-key", Value="rotated", Type="SecureString", Overwrite=True)
    now[0] += h.AUDIO_KEY_TTL_S - 1
    assert call("/sync", {"ops": [], "cursor": 0}, token=a["token"])[1]["audioKey"] == AUDIO_KEY
    now[0] += 2  # past 5 minutes
    assert h.AUDIO_KEY_TTL_S == 300
    assert call("/sync", {"ops": [], "cursor": 0}, token=a["token"])[1]["audioKey"] == "rotated"
    assert pair(env)["audioKey"] == "rotated"


def test_favourite_round_trips_with_canonical_json(env: Any) -> None:
    a, b = pair(env), None
    code = call("/pair/codes", {}, token=a["token"])[1]["code"]
    b = call("/pair/redeem", {"code": code, "deviceName": "iPhone"})[1]
    op = favourite(a, True)
    status, resp = call("/sync", {"ops": [op], "cursor": 0}, token=a["token"])
    assert status == 200 and resp["applied"] == 1
    status, resp = call("/sync", {"ops": [], "cursor": 0}, token=b["token"])
    assert status == 200 and resp["changes"] == [op]
    # Un-hearting is a write that replaces the heart, not a delete.
    off = favourite(a, False, at="2026-01-01T00:00:01.000Z")
    assert call("/sync", {"ops": [off], "cursor": 0}, token=a["token"])[1]["applied"] == 1
    status, resp = call("/sync", {"ops": [], "cursor": 0}, token=b["token"])
    assert resp["changes"] == [off]


def profile_op(dev: dict[str, Any], at: str = "2026-01-01T00:00:00.000Z", **over: Any) -> dict:
    data = {
        "id": "p1",
        "name": "Ada",
        "avatar": {"symbol": "star", "colorHex": "#FFAA00"},
        "sortOrder": 0,
        "updatedAt": at,
        "deviceId": dev["deviceId"],
        "deleted": False,
    }
    return {"type": "profile", "data": {**data, **over}}


def test_profile_kind_reaches_the_other_device_and_a_later_write_replaces_it(env: Any) -> None:
    a = pair(env)
    code = call("/pair/codes", {}, token=a["token"])[1]["code"]
    b = call("/pair/redeem", {"code": code, "deviceName": "iPhone"})[1]
    grown = profile_op(a, kind="grownUp")
    assert call("/sync", {"ops": [grown], "cursor": 0}, token=a["token"])[1]["applied"] == 1
    assert call("/sync", {"ops": [], "cursor": 0}, token=b["token"])[1]["changes"] == [grown]
    kid = profile_op(a, at="2026-01-01T00:00:05.000Z", kind="kid")
    assert call("/sync", {"ops": [kid], "cursor": 0}, token=a["token"])[1]["applied"] == 1
    assert call("/sync", {"ops": [], "cursor": 0}, token=b["token"])[1]["changes"] == [kid]


def test_profile_without_a_kind_is_accepted_and_served_without_one(env: Any) -> None:
    a = pair(env)
    old = profile_op(a)  # what an older app build sends
    assert call("/sync", {"ops": [old], "cursor": 0}, token=a["token"])[1]["applied"] == 1
    changes = call("/sync", {"ops": [], "cursor": 0}, token=a["token"])[1]["changes"]
    assert changes == [old] and "kind" not in changes[0]["data"]


def test_profile_with_an_unknown_kind_is_accepted_and_served_as_sent(env: Any) -> None:
    a = pair(env)
    newer = profile_op(a, kind="teen")
    assert call("/sync", {"ops": [newer], "cursor": 0}, token=a["token"])[1]["applied"] == 1
    assert call("/sync", {"ops": [], "cursor": 0}, token=a["token"])[1]["changes"] == [newer]


@pytest.mark.parametrize("kind", ["", 7, True, ["kid"], "k" * 33])
def test_profile_with_a_malformed_kind_is_rejected_with_its_index(env: Any, kind: Any) -> None:
    a = pair(env)
    status, body = call(
        "/sync", {"ops": [progress(a), profile_op(a, kind=kind)], "cursor": 0}, token=a["token"]
    )
    assert (status, body) == (400, {"error": "invalid_op", "index": 1})


def test_favourite_and_progress_in_one_batch_both_apply(env: Any) -> None:
    a = pair(env)
    ops = [favourite(a), progress(a, 7)]
    status, resp = call("/sync", {"ops": ops, "cursor": 0}, token=a["token"])
    assert status == 200 and resp["applied"] == 2
    got = call("/sync", {"ops": [], "cursor": 0}, token=a["token"])[1]["changes"]
    assert sorted(c["type"] for c in got) == ["favourite", "progress"]


def test_favourite_older_write_does_not_replace_newer(env: Any) -> None:
    a = pair(env)
    newer = favourite(a, False, at="2026-01-01T00:00:05.000Z")
    older = favourite(a, True, at="2026-01-01T00:00:01.000Z")
    assert call("/sync", {"ops": [newer], "cursor": 0}, token=a["token"])[1]["applied"] == 1
    assert call("/sync", {"ops": [older], "cursor": 0}, token=a["token"])[1]["applied"] == 0
    assert call("/sync", {"ops": [], "cursor": 0}, token=a["token"])[1]["changes"] == [newer]


@pytest.mark.parametrize(
    "mutate",
    [
        lambda d: d.pop("isFavourite"),
        lambda d: d.update(isFavourite="true"),
        lambda d: d.update(isFavourite=1),
        lambda d: d.update(profileId="a#b"),
        lambda d: d.update(episodeId="a#b"),
        lambda d: d.update(episodeId="x" * 129),
    ],
)
def test_invalid_favourite_rejected_with_index_and_nothing_applied(env: Any, mutate: Any) -> None:
    a = pair(env)
    bad = favourite(a, ep="e2")
    mutate(bad["data"])
    status, body = call("/sync", {"ops": [progress(a), bad], "cursor": 0}, token=a["token"])
    assert (status, body) == (400, {"error": "invalid_op", "index": 1})
    assert call("/sync", {"ops": [], "cursor": 0}, token=a["token"])[1]["changes"] == []


def test_favourite_from_another_device_is_device_mismatch(env: Any) -> None:
    a, b = pair(env), pair(env)
    status, body = call("/sync", {"ops": [favourite(b)], "cursor": 0}, token=a["token"])
    assert (status, body) == (400, {"error": "device_mismatch", "index": 0})


def test_favourite_dated_over_a_day_ahead_rejected(env: Any) -> None:
    a = pair(env)
    far = favourite(a, at="2999-01-01T00:00:00.000Z")
    status, body = call("/sync", {"ops": [far], "cursor": 0}, token=a["token"])
    assert (status, body) == (400, {"error": "invalid_op", "index": 0})


def test_sync_advertises_supported_op_types(env: Any) -> None:
    """Clients hold `favourite` ops until the server names the type here (older servers omit it)."""
    a = pair(env)
    status, resp = call("/sync", {"ops": [], "cursor": 0}, token=a["token"])
    assert status == 200
    assert resp["opTypes"] == ["profile", "progress", "state", "listen", "favourite"]
