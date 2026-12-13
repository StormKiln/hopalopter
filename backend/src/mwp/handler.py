"""Lambda entry point for the sync API (API Gateway HTTP API, payload v2.0).

Routing and HTTP concerns live here; business rules live in `mwp.auth` and `mwp.repo`.
"""

from __future__ import annotations

import base64
import binascii
import json
import logging
import os
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any

import boto3

from mwp.audiokeys import FamilyKeys, KeyBusyError, KeyDisabledError
from mwp.auth import Auth, AuthError, Device
from mwp.repo import Repo
from mwp.wire import OP_TYPES, WireError, dump_op, format_ms, parse_ms, parse_op

log = logging.getLogger(__name__)

MAX_BODY_BYTES = 1024 * 1024
MAX_OPS = 500
MAX_SKEW_MS = 24 * 3600 * 1000
MAX_CURSOR = 2**63
AUDIO_KEY_TTL_S = 300  # rotated keys reach warm Lambda containers within this long

_AUTH_STATUS = {
    "invalid_code": 400,
    "invalid_device_name": 400,
    "rate_limited": 429,
    "unauthorized": 401,
    "busy": 503,
}


class HttpError(Exception):
    def __init__(self, status: int, code: str, **extra: Any) -> None:
        super().__init__(code)
        self.status = status
        self.body = {"error": code, **extra}


@dataclass
class _Deps:
    table: Any
    audio_key_param: str  # the shared legacy key's SSM parameter; empty once it is retired
    clock: Callable[[], float] = time.monotonic
    _audio_key: str | None = None
    _fetched_at: float = 0.0

    def __post_init__(self) -> None:
        legacy = self.audio_key if self.audio_key_param else None
        self.keys = FamilyKeys(self.table, legacy)
        self.auth = Auth(self.table, keys=self.keys)
        self.repo = Repo(self.table)

    def audio_key(self) -> str:
        """The shared legacy key, cached per container."""
        now = self.clock()
        if self._audio_key is None or now - self._fetched_at >= AUDIO_KEY_TTL_S:
            resp = boto3.client("ssm").get_parameter(Name=self.audio_key_param, WithDecryption=True)
            self._audio_key = str(resp["Parameter"]["Value"])
            self._fetched_at = now
        return self._audio_key


_cached_deps: _Deps | None = None


def _deps() -> _Deps:
    """Lazily build (once per container) the AWS-backed collaborators."""
    global _cached_deps
    if _cached_deps is None:
        table = boto3.resource("dynamodb").Table(os.environ["TABLE_NAME"])
        param = os.environ.get("AUDIO_KEY_PARAM", "")
        if not param:
            log.warning("AUDIO_KEY_PARAM is not set: the shared audio key is treated as retired")
        _cached_deps = _Deps(table, param)
    return _cached_deps


def _reset_deps() -> None:
    """Test seam: drop cached clients and the cached audio key."""
    global _cached_deps
    _cached_deps = None


def _now_ms() -> int:
    return time.time_ns() // 1_000_000


def _response(status: int, body: dict[str, Any]) -> dict[str, Any]:
    return {
        "statusCode": status,
        "headers": {"Content-Type": "application/json"},
        "body": json.dumps(body, separators=(",", ":")),
    }


def _json_body(event: dict[str, Any]) -> dict[str, Any]:
    raw = event.get("body") or ""
    if not isinstance(raw, str):
        raise HttpError(400, "invalid_json")
    if event.get("isBase64Encoded"):
        try:
            data = base64.b64decode(raw, validate=True)
        except (binascii.Error, ValueError) as e:
            raise HttpError(400, "invalid_json") from e
    else:
        data = raw.encode()
    if len(data) > MAX_BODY_BYTES:
        raise HttpError(413, "too_large")
    try:
        obj = json.loads(data)
    except (ValueError, RecursionError) as e:
        raise HttpError(400, "invalid_json") from e
    if not isinstance(obj, dict):
        raise HttpError(400, "invalid_json")
    return obj


def _authenticate(event: dict[str, Any], deps: _Deps) -> Device:
    headers = {str(k).lower(): v for k, v in (event.get("headers") or {}).items()}
    value = headers.get("authorization")
    if not isinstance(value, str):
        raise HttpError(401, "unauthorized")
    scheme, _, token = value.partition(" ")
    if scheme.lower() != "bearer" or not token.strip():
        raise HttpError(401, "unauthorized")
    return deps.auth.authenticate(token.strip())


def _redeem(event: dict[str, Any], deps: _Deps) -> dict[str, Any]:
    body = _json_body(event)
    code, name = body.get("code"), body.get("deviceName")
    if not isinstance(code, str):
        raise HttpError(400, "invalid_code")
    if not isinstance(name, str):
        raise HttpError(400, "invalid_device_name")
    source_ip = str(event["requestContext"]["http"]["sourceIp"])
    # The family's key is read before the redeem transaction, so a failure there burns no code.
    pairing = deps.auth.redeem(code, name, source_ip)
    return {
        "familyId": pairing.family_id,
        "deviceId": pairing.device_id,
        "token": pairing.token,
        "audioKey": pairing.audio_key,
        "cdnBase": os.environ["CDN_BASE"],
    }


def _pair_codes(event: dict[str, Any], deps: _Deps) -> dict[str, Any]:
    device = _authenticate(event, deps)
    code, expires = deps.auth.create_pairing_code(device.family_id)
    return {"code": code, "expiresAt": format_ms(expires)}


def _validated_ops(raw_ops: list[Any], device: Device) -> list[Any]:
    limit = _now_ms() + MAX_SKEW_MS
    ops = []
    for i, raw in enumerate(raw_ops):
        try:
            op = parse_op(raw)
            stamp = op.data.get("completedAt" if op.type == "listen" else "updatedAt")
            skewed = parse_ms(stamp) > limit
        except WireError as e:
            raise HttpError(400, "invalid_op", index=i) from e
        if op.data["deviceId"] != device.device_id:
            raise HttpError(400, "device_mismatch", index=i)
        if skewed:
            raise HttpError(400, "invalid_op", index=i)
        ops.append(op)
    return ops


def _sync(event: dict[str, Any], deps: _Deps) -> dict[str, Any]:
    device = _authenticate(event, deps)
    body = _json_body(event)
    cursor, raw_ops = body.get("cursor"), body.get("ops")
    if isinstance(cursor, bool) or not isinstance(cursor, int) or not 0 <= cursor < MAX_CURSOR:
        raise HttpError(400, "invalid_cursor")
    if not isinstance(raw_ops, list):
        raise HttpError(400, "invalid_ops")
    if len(raw_ops) > MAX_OPS:
        raise HttpError(413, "too_many_ops")
    ops = _validated_ops(raw_ops, device)
    try:
        key = deps.keys.current(device.family_id)
    except KeyDisabledError as e:
        raise AuthError("unauthorized") from e
    except KeyBusyError as e:
        raise AuthError("busy") from e
    applied = sum(1 for op in ops if deps.repo.apply(device.family_id, op))
    changes, new_cursor, has_more = deps.repo.changes_since(device.family_id, cursor)
    response = {
        "applied": applied,
        "changes": [dump_op(c) for c in changes],
        "cursor": new_cursor,
        "hasMore": has_more,
        "audioKey": key.key,
        "opTypes": list(OP_TYPES),
    }
    deps.keys.mark_delivered(device.family_id, device.device_id, device.markers, key, _now_ms())
    return response


_ROUTES = {"/pair/redeem": _redeem, "/pair/codes": _pair_codes, "/sync": _sync}


def handler(event: dict[str, Any], context: object) -> dict[str, Any]:
    try:
        method, _, path = str(event["routeKey"]).partition(" ")
        route = _ROUTES.get(path)
        if route is None:
            raise HttpError(404, "not_found")
        if method.upper() != "POST":
            raise HttpError(405, "method_not_allowed")
        return _response(200, route(event, _deps()))
    except HttpError as e:
        return _response(e.status, e.body)
    except AuthError as e:
        return _response(_AUTH_STATUS.get(e.code, 400), {"error": e.code})
    except Exception:
        log.exception("unhandled error")
        return _response(500, {"error": "internal"})
