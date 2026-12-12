"""Sync wire format: validation and canonical form of SyncOp JSON (docs/sync-wire-contract.md)."""

from __future__ import annotations

import math
import re
from dataclasses import dataclass
from datetime import UTC, datetime
from typing import Any, Literal

OpType = Literal["profile", "progress", "state", "listen", "favourite"]

_UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
_DATE_RE = re.compile(r"([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]{3}))?Z")
_COLOR_RE = re.compile(r"#[0-9A-Fa-f]{6}(?:[0-9A-Fa-f]{2})?")
_SURROGATE_RE = re.compile("[\ud800-\udfff]")
SORT_ORDER_MIN = -(2**31)
SORT_ORDER_MAX = 2**31 - 1
MAX_ID_LEN = 128
MAX_NAME_LEN = 60
MAX_SYMBOL_LEN = 64
MAX_KIND_LEN = 32
_EPOCH = datetime(1970, 1, 1, tzinfo=UTC)


class WireError(ValueError):
    """Raised when wire data violates the sync contract."""


@dataclass(frozen=True)
class Op:
    type: OpType
    data: dict[str, Any]


def parse_ms(s: str) -> int:
    """Parse a UTC `...Z` timestamp (optional exactly 3 fractional digits) to integer epoch ms."""
    if not isinstance(s, str):
        raise WireError("date must be a string")
    m = _DATE_RE.fullmatch(s)
    if not m:
        raise WireError(f"invalid date: {s!r}")
    try:
        base = datetime.strptime(m.group(1), "%Y-%m-%dT%H:%M:%S").replace(tzinfo=UTC)
    except ValueError as e:
        raise WireError(f"invalid date: {s!r}") from e
    frac = (m.group(2) or "").ljust(3, "0")
    delta = base - _EPOCH
    ms = (delta.days * 86400 + delta.seconds) * 1000 + int(frac)
    if ms < 0:
        raise WireError(f"date before 1970: {s!r}")
    return ms


def format_ms(ms: int) -> str:
    """Format integer epoch ms as `YYYY-MM-DDTHH:MM:SS.mmmZ`."""
    secs, milli = divmod(ms, 1000)
    dt = datetime.fromtimestamp(secs, UTC)
    return f"{dt:%Y-%m-%dT%H:%M:%S}.{milli:03d}Z"


def _str(d: dict[str, Any], key: str) -> str:
    v = d.get(key)
    if not isinstance(v, str) or not v:
        raise WireError(f"{key} must be a non-empty string")
    if _SURROGATE_RE.search(v):
        raise WireError(f"{key} must not contain surrogate code points")
    return v


def _bounded(d: dict[str, Any], key: str, limit: int) -> str:
    v = _str(d, key)
    if len(v) > limit:
        raise WireError(f"{key} longer than {limit} characters")
    return v


def _ident(d: dict[str, Any], key: str) -> str:
    v = _bounded(d, key, MAX_ID_LEN)
    if "#" in v:
        raise WireError(f"{key} must not contain '#'")
    return v


def _uuid(d: dict[str, Any], key: str) -> str:
    v = _str(d, key)
    if not _UUID_RE.fullmatch(v):
        raise WireError(f"{key} must be a lowercase uuid")
    return v


def _date(d: dict[str, Any], key: str) -> str:
    return format_ms(parse_ms(_str(d, key)))


def _position(d: dict[str, Any]) -> int | float:
    v = d.get("positionSec")
    if isinstance(v, bool) or not isinstance(v, int | float):
        raise WireError("positionSec must be a number")
    try:
        finite = math.isfinite(v)
    except OverflowError as e:
        raise WireError("positionSec out of range") from e
    if not finite or v < 0:
        raise WireError("positionSec must be finite and >= 0")
    return v


def _color(d: dict[str, Any]) -> str:
    v = _str(d, "colorHex")
    if not _COLOR_RE.fullmatch(v):
        raise WireError("colorHex must be #RRGGBB or #RRGGBBAA")
    return v


def _kind(d: dict[str, Any]) -> str | None:
    """A listener's kind (`kid`, `grownUp`, ...), optional. Older app builds send none, and a
    newer one may send a value this server has never heard of: both are kept as sent, since only
    the apps give the values a meaning (a missing or unknown kind reads as a kid there)."""
    if d.get("kind") is None:
        return None
    return _bounded(d, "kind", MAX_KIND_LEN)


def _profile(d: dict[str, Any]) -> dict[str, Any]:
    avatar = d.get("avatar")
    if not isinstance(avatar, dict):
        raise WireError("avatar must be an object")
    sort_order = d.get("sortOrder")
    if isinstance(sort_order, bool) or not isinstance(sort_order, int):
        raise WireError("sortOrder must be an int")
    if not SORT_ORDER_MIN <= sort_order <= SORT_ORDER_MAX:
        raise WireError("sortOrder out of range")
    deleted = d.get("deleted")
    if not isinstance(deleted, bool):
        raise WireError("deleted must be a bool")
    out = {
        "id": _ident(d, "id"),
        "name": _bounded(d, "name", MAX_NAME_LEN),
        "avatar": {
            "symbol": _bounded(avatar, "symbol", MAX_SYMBOL_LEN),
            "colorHex": _color(avatar),
        },
        "sortOrder": sort_order,
        "updatedAt": _date(d, "updatedAt"),
        "deviceId": _uuid(d, "deviceId"),
        "deleted": deleted,
    }
    kind = _kind(d)
    if kind is not None:
        out["kind"] = kind
    return out


def _progress(d: dict[str, Any]) -> dict[str, Any]:
    return {
        "profileId": _ident(d, "profileId"),
        "episodeId": _ident(d, "episodeId"),
        "positionSec": _position(d),
        "updatedAt": _date(d, "updatedAt"),
        "deviceId": _uuid(d, "deviceId"),
    }


def _bool(d: dict[str, Any], key: str) -> bool:
    v = d.get(key)
    if not isinstance(v, bool):
        raise WireError(f"{key} must be a bool")
    return v


def _favourite(d: dict[str, Any]) -> dict[str, Any]:
    return {
        "profileId": _ident(d, "profileId"),
        "episodeId": _ident(d, "episodeId"),
        "isFavourite": _bool(d, "isFavourite"),
        "updatedAt": _date(d, "updatedAt"),
        "deviceId": _uuid(d, "deviceId"),
    }


def _state(d: dict[str, Any]) -> dict[str, Any]:
    return {
        "profileId": _ident(d, "profileId"),
        "lastEpisodeId": _ident(d, "lastEpisodeId"),
        "updatedAt": _date(d, "updatedAt"),
        "deviceId": _uuid(d, "deviceId"),
    }


def _listen(d: dict[str, Any]) -> dict[str, Any]:
    return {
        "id": _uuid(d, "id"),
        "profileId": _ident(d, "profileId"),
        "episodeId": _ident(d, "episodeId"),
        "completedAt": _date(d, "completedAt"),
        "deviceId": _uuid(d, "deviceId"),
    }


_VALIDATORS = {
    "profile": _profile,
    "progress": _progress,
    "state": _state,
    "listen": _listen,
    "favourite": _favourite,
}

# Op types this server accepts, in contract order. `/sync` returns them so a client can hold
# back a type an older server would reject (the whole batch is all-or-nothing).
OP_TYPES: tuple[str, ...] = tuple(_VALIDATORS)


def parse_op(obj: Any) -> Op:
    """Validate a decoded JSON op and return it with normalised dates."""
    if not isinstance(obj, dict):
        raise WireError("op must be an object")
    t = obj.get("type")
    validator = _VALIDATORS.get(t) if isinstance(t, str) else None
    if validator is None:
        raise WireError(f"unknown op type: {t!r}")
    data = obj.get("data")
    if not isinstance(data, dict):
        raise WireError("data must be an object")
    return Op(t, validator(data))  # type: ignore[arg-type]


def dump_op(op: Op) -> dict[str, Any]:
    """Canonical wire dict; values (including int vs float) are preserved as given."""
    return {"type": op.type, "data": _VALIDATORS[op.type](op.data)}


def item_key(op: Op) -> str:
    d = op.data
    match op.type:
        case "profile":
            return f"PROFILE#{d['id']}"
        case "progress":
            return f"PROGRESS#{d['profileId']}#{d['episodeId']}"
        case "state":
            return f"STATE#{d['profileId']}"
        case "listen":
            return f"LISTEN#{d['id']}"
        case "favourite":
            return f"FAVOURITE#{d['profileId']}#{d['episodeId']}"


def lww_key(op: Op) -> str | None:
    if op.type == "listen":
        return None
    return f"{parse_ms(op.data['updatedAt']):015d}#{op.data['deviceId']}"
