"""Per-family audio keys: which key a family is served, and which key each device last received.

Item `pk FAMILY#{fid}  sk AUDIOKEY` (no `seq`, so it stays out of the change feed). This module
is the read side. Attributes it reads: `state` (absent until the first promote, then `active`; or
`disabled`), `keyId` and `audioKey` (the current key), `keyedAtCreation`. `current()` and the
redeem condition share one predicate: a family key needs `state = active` and a `keyId`; the legacy
key needs no state, no `keyId` and a `keyedAtCreation` that is absent or false; `disabled` is
disabled; every other shape is busy. Pending fields from an
issue in progress are never read here: they never change what a family is served.

A family with no current key is served the shared legacy key, unless it was created keyed, so the
existing family behaves exactly as before until an operator issues it a key.
"""

from __future__ import annotations

import hashlib
import logging
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Any

from botocore.exceptions import BotoCoreError, ClientError

log = logging.getLogger(__name__)

MARKER_REFRESH_MS = 3600 * 1000  # `lastSeenAt` is written at most once per device-hour


def key_id(key: str) -> str:
    """hex(sha256(utf8(key))). The CDN's KVS name is `kvs_name(key_id(key))`."""
    return hashlib.sha256(key.encode()).hexdigest()


def kvs_name(kid: str) -> str:
    return f"k-{kid}"


class KeyDisabledError(Exception):
    """The family is disabled."""


class KeyBusyError(Exception):
    """The family was created keyed and its first key is not live yet."""


class NoKeyError(RuntimeError):
    """The family has no current key and there is no legacy key to fall back to."""


@dataclass(frozen=True)
class FamilyKey:
    key: str = field(repr=False)
    key_id: str
    legacy: bool


@dataclass(frozen=True)
class DeviceMarkers:
    """What a DEVICE item records about the key last sent to it (all absent on older devices)."""

    audio_key_id: str | None = None
    audio_key_at: int | None = None
    last_seen_at: int | None = None


def has_key(markers: DeviceMarkers, kid: str) -> bool:
    """A device has a key only if it was sent that key and then synced again afterwards."""
    return (
        markers.audio_key_id == kid
        and markers.audio_key_at is not None
        and markers.last_seen_at is not None
        and markers.last_seen_at > markers.audio_key_at
    )


def _needs_seen_write(markers: DeviceMarkers, now: int) -> bool:
    """For a device that already has this key's marker: is this the first sync after the key was
    sent (the proof it finished the earlier one), or has a device-hour passed?"""
    if markers.audio_key_at is None or markers.last_seen_at is None:
        return True
    return markers.last_seen_at <= markers.audio_key_at or (
        now - markers.last_seen_at > MARKER_REFRESH_MS
    )


class FamilyKeys:
    """`legacy` returns the shared key; None means it has been retired."""

    def __init__(self, table: Any, legacy: Callable[[], str] | None) -> None:
        self._table = table
        self._legacy = legacy

    def current(self, family_id: str) -> FamilyKey:
        """The key to serve this family now. Strongly consistent, so a disable or promote is seen
        at once. Raises KeyDisabledError, KeyBusyError or NoKeyError."""
        item = self._table.get_item(
            Key={"pk": f"FAMILY#{family_id}", "sk": "AUDIOKEY"}, ConsistentRead=True
        ).get("Item")
        item = item or {}
        state = item.get("state")
        if state == "disabled":
            raise KeyDisabledError
        if state == "active" and item.get("keyId"):
            return FamilyKey(str(item["audioKey"]), str(item["keyId"]), legacy=False)
        # The legacy shape: no state, no current key, not created keyed. It is the exact shape
        # `audiokey_condition` accepts for the legacy key. Anything else is mid-change or
        # off-design, and answers busy rather than guessing.
        if (
            state is not None
            or item.get("keyId")
            or item.get("keyedAtCreation", False) is not False
        ):
            raise KeyBusyError
        if self._legacy is None:
            raise NoKeyError
        legacy = self._legacy()
        return FamilyKey(legacy, key_id(legacy), legacy=True)

    def audiokey_condition(self, key: FamilyKey) -> dict[str, Any]:
        """The transaction `ConditionCheck` that holds only while `current()` would still return
        `key`. Pending fields from an issue in progress do not affect it."""
        if key.legacy:
            return {
                "ConditionExpression": (
                    "attribute_not_exists(pk) OR (attribute_not_exists(keyId) "
                    "AND (attribute_not_exists(keyedAtCreation) OR keyedAtCreation = :false) "
                    "AND attribute_not_exists(#state))"
                ),
                "ExpressionAttributeNames": {"#state": "state"},
                "ExpressionAttributeValues": {":false": False},
            }
        return {
            "ConditionExpression": "#state = :active AND keyId = :kid",
            "ExpressionAttributeNames": {"#state": "state"},
            "ExpressionAttributeValues": {":active": "active", ":kid": key.key_id},
        }

    def mark_delivered(
        self, family_id: str, device_id: str, markers: DeviceMarkers, key: FamilyKey, now: int
    ) -> None:
        """Record on the DEVICE that `key` was sent. Advisory: a failure is logged and ignored."""
        if markers.audio_key_id != key.key_id:
            update = "SET audioKeyId = :kid, audioKeyAt = :now, lastSeenAt = :now"
            values: dict[str, Any] = {":kid": key.key_id, ":now": now}
        elif _needs_seen_write(markers, now):
            update = "SET lastSeenAt = :now"
            values = {":now": now}
        else:
            return
        try:
            self._table.update_item(
                Key={"pk": f"FAMILY#{family_id}", "sk": f"DEVICE#{device_id}"},
                UpdateExpression=update,
                ConditionExpression="attribute_exists(pk)",
                ExpressionAttributeValues=values,
            )
        except (ClientError, BotoCoreError) as e:
            log.warning("could not update a device key marker: %s", type(e).__name__)
