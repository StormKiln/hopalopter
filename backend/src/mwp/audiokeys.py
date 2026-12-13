"""Per-family audio keys: which key a family is served, and which key each device last received.

Item `pk FAMILY#{fid}  sk AUDIOKEY` (no `seq`, so it stays out of the change feed). The read side
is `current()`; the write side (issue, promote, abort, forget, retire) is only for the admin CLI.
Attributes `current()` reads: `state` (absent until the first promote, then `active`; or
`disabled`), `keyId` and `audioKey` (the current key), `keyedAtCreation`. `current()` and the
redeem condition share one predicate: a family key needs `state = active` and a `keyId`; the legacy
key needs no state, no `keyId` and a `keyedAtCreation` that is absent or false; `disabled` is
disabled; every other shape is busy. Pending fields from an
issue in progress are never read here: they never change what a family is served.

A family with no current key is served the shared legacy key, unless it was created keyed, so the
existing family behaves exactly as before until an operator issues it a key.
"""

from __future__ import annotations

import base64
import hashlib
import logging
import secrets
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Any

from botocore.exceptions import BotoCoreError, ClientError

from mwp.repo import retry_on_conflict

log = logging.getLogger(__name__)

MARKER_REFRESH_MS = 3600 * 1000  # `lastSeenAt` is written at most once per device-hour


def key_id(key: str) -> str:
    """hex(sha256(utf8(key))). The CDN's KVS name is `kvs_name(key_id(key))`."""
    return hashlib.sha256(key.encode()).hexdigest()


def kvs_name(kid: str) -> str:
    return f"k-{kid}"


def new_key() -> str:
    """A fresh per-family key: 32 random bytes, base64url without padding (43 characters)."""
    return base64.urlsafe_b64encode(secrets.token_bytes(32)).decode().rstrip("=")


class KeyDisabledError(Exception):
    """The family is disabled."""


class KeyBusyError(Exception):
    """The family was created keyed and its first key is not live yet."""


class NoKeyError(RuntimeError):
    """The family has no current key and there is no legacy key to fall back to."""


class IssueRefusedError(Exception):
    """A new key cannot be issued now. `reason` is `pending`, `previous` or `disabled`
    (`conflict` when the item changed under us)."""

    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


class KeyStateChangedError(Exception):
    """The AUDIOKEY item no longer has the state this write expected (it was promoted, aborted,
    disabled or retired meanwhile)."""


def _is_condition_failure(e: ClientError) -> bool:
    return e.response["Error"]["Code"] == "ConditionalCheckFailedException"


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

    @staticmethod
    def _key(family_id: str) -> dict[str, str]:
        return {"pk": f"FAMILY#{family_id}", "sk": "AUDIOKEY"}

    def item(self, family_id: str) -> dict[str, Any]:
        """The family's AUDIOKEY item (strongly consistent), or {} when it has none."""
        resp = self._table.get_item(Key=self._key(family_id), ConsistentRead=True)
        return dict(resp.get("Item") or {})

    def current(self, family_id: str) -> FamilyKey:
        """The key to serve this family now. Strongly consistent, so a disable or promote is seen
        at once. Raises KeyDisabledError, KeyBusyError or NoKeyError."""
        item = self.item(family_id)
        state = item.get("state")
        if state == "disabled":
            raise KeyDisabledError
        # Presence of `keyId` decides, never its value: the redeem condition says
        # `attribute_not_exists(keyId)`, so an empty or NULL keyId must not read as "no key".
        if state == "active" and "keyId" in item:
            if not item["keyId"] or not item.get("audioKey"):
                raise KeyBusyError  # off-design shape: never guess, never a KeyError
            return FamilyKey(str(item["audioKey"]), str(item["keyId"]), legacy=False)
        # The legacy shape: no state, no current key, not created keyed. It is the exact shape
        # `audiokey_condition` accepts for the legacy key. Anything else is mid-change or
        # off-design, and answers busy rather than guessing.
        if state is not None or "keyId" in item or item.get("keyedAtCreation", False) is not False:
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
            "ConditionExpression": (
                "#state = :active AND keyId = :kid AND attribute_exists(audioKey)"
            ),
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

    # The write side, admin CLI only. Every write is a plain UpdateItem or DeleteItem on an item
    # that a redeem's transaction also holds, so each retries TransactionConflictException.

    def begin_issue(self, family_id: str, key: str, now: int) -> str:
        """Issue step 1: record the intent before anything reaches the KVS. Sets the pending key
        and adds its id to `liveKeyIds`; never touches `state`, so what the family is served does
        not change. Refused while a key is pending or a previous key is still live, or when the
        family is disabled. Returns the key id."""
        kid = key_id(key)
        try:
            retry_on_conflict(
                lambda: self._table.update_item(
                    Key=self._key(family_id),
                    UpdateExpression=(
                        "SET pendingKey = :k, pendingKeyId = :id, updatedAt = :now, "
                        "createdAt = if_not_exists(createdAt, :now), "
                        "keyedAtCreation = if_not_exists(keyedAtCreation, :false) "
                        "ADD liveKeyIds :ids"
                    ),
                    ConditionExpression=(
                        "attribute_not_exists(previousKeyId) "
                        "AND attribute_not_exists(pendingKeyId) "
                        "AND (attribute_not_exists(#state) OR #state <> :disabled)"
                    ),
                    ExpressionAttributeNames={"#state": "state"},
                    ExpressionAttributeValues={
                        ":k": key,
                        ":id": kid,
                        ":now": now,
                        ":false": False,
                        ":ids": {kid},
                        ":disabled": "disabled",
                    },
                )
            )
        except ClientError as e:
            if not _is_condition_failure(e):
                raise
            raise IssueRefusedError(self._refusal(family_id)) from None
        return kid

    def _refusal(self, family_id: str) -> str:
        item = self.item(family_id)
        if item.get("state") == "disabled":
            return "disabled"
        if "pendingKeyId" in item:
            return "pending"
        if "previousKeyId" in item:
            return "previous"
        return "conflict"

    def promote(self, family_id: str, kid: str, now: int) -> None:
        """Issue step 4: the pending key becomes current. The old current key, when there is one
        (a family key, never the legacy key), becomes `previousKeyId`. Raises KeyStateChangedError
        unless `kid` is still pending on an enabled family and the current key is unchanged."""
        old = self.item(family_id).get("keyId")
        values: dict[str, Any] = {
            ":id": kid,
            ":active": "active",
            ":disabled": "disabled",
            ":now": now,
        }
        cond = "pendingKeyId = :id AND (attribute_not_exists(#state) OR #state <> :disabled)"
        sets = "audioKey = pendingKey, keyId = pendingKeyId, #state = :active, updatedAt = :now"
        if old is None:
            cond += " AND attribute_not_exists(keyId)"
        else:
            cond += " AND keyId = :old"
            sets += ", previousKeyId = keyId"
            values[":old"] = old
        self._write(
            family_id,
            f"SET {sets} REMOVE pendingKey, pendingKeyId",
            cond,
            values,
            names={"#state": "state"},
        )

    def claim_pending(self, family_id: str, kid: str) -> None:
        """ABORT step 1: take the pending key away so no run can promote it. Removes only the
        pending fields; the id stays in `liveKeyIds` until its KVS name is deleted, so a stop
        after this leaves a tracked dead id (reconcile reports it as stale) and nothing nameless
        is ever served. Raises KeyStateChangedError unless `kid` is still pending."""
        self._write(
            family_id,
            "REMOVE pendingKey, pendingKeyId",
            "pendingKeyId = :id",
            {":id": kid},
        )

    def finish_abort(self, family_id: str, kid: str) -> None:
        """ABORT step 3, after the KVS name is deleted: stop tracking the id, then delete the item
        if step 1 of the issue created it, which is exactly the shape with nothing else left. A
        `keyedAtCreation` item keeps its flag, and an active family keeps its current key."""
        self.forget(family_id, kid)
        try:
            retry_on_conflict(
                lambda: self._table.delete_item(
                    Key=self._key(family_id),
                    ConditionExpression=(
                        "attribute_not_exists(keyId) AND attribute_not_exists(#state) "
                        "AND attribute_not_exists(previousKeyId) "
                        "AND attribute_not_exists(pendingKeyId) "
                        "AND attribute_not_exists(liveKeyIds) AND keyedAtCreation = :false"
                    ),
                    ExpressionAttributeNames={"#state": "state"},
                    ExpressionAttributeValues={":false": False},
                )
            )
        except ClientError as e:
            if not _is_condition_failure(e):
                raise

    def forget(self, family_id: str, kid: str) -> None:
        """Stop tracking `kid`. Call only after its KVS name has been deleted. Never creates the
        item."""
        try:
            self._write(
                family_id,
                "DELETE liveKeyIds :ids",
                "attribute_exists(pk)",
                {":ids": {kid}},
            )
        except KeyStateChangedError:
            pass  # no item: nothing to forget

    def retire_previous(self, family_id: str, previous_id: str, now: int) -> None:
        """After the previous key's KVS name is deleted: clear `previousKeyId` and its tracking.
        Raises KeyStateChangedError unless `previous_id` is still the previous key."""
        self._write(
            family_id,
            "SET updatedAt = :now REMOVE previousKeyId DELETE liveKeyIds :ids",
            "previousKeyId = :id",
            {":id": previous_id, ":ids": {previous_id}, ":now": now},
        )

    def _write(
        self,
        family_id: str,
        update: str,
        condition: str,
        values: dict[str, Any],
        names: dict[str, str] | None = None,
    ) -> None:
        kwargs: dict[str, Any] = {
            "Key": self._key(family_id),
            "UpdateExpression": update,
            "ConditionExpression": condition,
            "ExpressionAttributeValues": values,
        }
        if names:
            kwargs["ExpressionAttributeNames"] = names
        try:
            retry_on_conflict(lambda: self._table.update_item(**kwargs))
        except ClientError as e:
            if _is_condition_failure(e):
                raise KeyStateChangedError from None
            raise
