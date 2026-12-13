"""Families, devices and pairing codes.

Item layout (none carry `seq`, so they stay out of the change-feed LSI):
  DEVICE  pk FAMILY#{fid}   sk DEVICE#{did}  name, tokenHash, createdAt, revoked,
                                             audioKeyId, audioKeyAt, lastSeenAt (key markers)
  TOKEN   pk TOKEN#{sha256} sk TOKEN         familyId, deviceId
  PAIR    pk PAIR#{code}    sk PAIR          familyId, ttl (epoch s), expiresAtMs, used

DynamoDB TTL deletes lazily, so expiry is enforced in conditions via expiresAtMs, never by TTL.
Raw tokens are never stored, only their SHA-256 hex.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import ipaddress
import logging
import re
import secrets
import time
import unicodedata
import uuid
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Any, Protocol

from botocore.exceptions import BotoCoreError, ClientError

from mwp.audiokeys import (
    DeviceMarkers,
    FamilyKey,
    FamilyKeys,
    KeyBusyError,
    KeyDisabledError,
)
from mwp.repo import Repo
from mwp.wire import format_ms

log = logging.getLogger(__name__)

CODE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
CODE_LENGTH = 6
CODE_TTL_MS = 10 * 60 * 1000
MAX_CODE_ATTEMPTS = 10
MAX_NAME_LENGTH = 40
RATE_WINDOW_MS = 10 * 60 * 1000
RATE_MAX_FAILS_PER_IP = 10
RATE_MAX_FAILS_GLOBAL = 50
# Accepted residual risk: an attacker with many source IPs can exhaust the global tier and lock
# pairing for one 10-minute window. Codes are 31^6 and single-use, so guessing stays infeasible.
RATE_ITEM_GRACE_S = 3600
_TX_PAIR, _TX_META, _TX_AUDIOKEY, _TX_TOKEN = 0, 1, 2, 4  # redeem transaction item order
_TOKEN_RE = re.compile(r"[A-Za-z0-9_-]{43}")  # 32 bytes, urlsafe base64, no padding


def now_ms() -> int:
    return time.time_ns() // 1_000_000


class AuthError(Exception):
    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


@dataclass(frozen=True)
class Device:
    family_id: str
    device_id: str
    name: str
    markers: DeviceMarkers = DeviceMarkers()


@dataclass(frozen=True)
class Pairing:
    device_id: str
    token: str = field(repr=False)
    family_id: str
    audio_key: str = field(repr=False)


def _hash_token(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def _is_condition_failure(e: ClientError) -> bool:
    return e.response["Error"]["Code"] == "ConditionalCheckFailedException"


def _plain_item(reason: dict[str, Any]) -> dict[str, Any]:
    """The `ALL_OLD` item of a cancellation reason: low-level typed values, or empty."""
    return reason.get("Item") or {}


def _ip_bucket(source_ip: str) -> str:
    """Rate-limit bucket: IPv4 as-is, tunnelled IPv6 as its IPv4, other IPv6 by /64."""
    try:
        addr = ipaddress.ip_address(source_ip.strip().split("%", 1)[0])
    except ValueError:
        return "unknown"
    if isinstance(addr, ipaddress.IPv6Address):
        if addr.ipv4_mapped is not None:
            return str(addr.ipv4_mapped)
        if addr.sixtofour is not None:
            return str(addr.sixtofour)
        if addr.teredo is not None:
            return str(addr.teredo[1])
        return str(ipaddress.ip_network(f"{addr}/64", strict=False))
    return str(addr)


# ZWJ and VS16 are Cf/Mn but are needed for emoji sequences such as family emoji.
_NAME_ALLOWED = frozenset("\u200d\ufe0f")
_NAME_BAD = frozenset(("Cc", "Cf", "Cs", "Co", "Cn", "Zl", "Zp"))


def _clean_device_name(raw: str) -> str:
    name = unicodedata.normalize("NFC", raw).strip()
    if not 1 <= len(name) <= MAX_NAME_LENGTH:
        raise AuthError("invalid_device_name")
    if any(c not in _NAME_ALLOWED and unicodedata.category(c) in _NAME_BAD for c in name):
        raise AuthError("invalid_device_name")
    return name


class _Chooser(Protocol):
    def choice(self, seq: str, /) -> str: ...


class Auth:
    def __init__(
        self,
        table: Any,
        clock: Callable[[], int] = now_ms,
        rng: _Chooser | None = None,
        keys: FamilyKeys | None = None,
    ) -> None:
        self._table = table
        self._clock = clock
        self._rng = rng or secrets.SystemRandom()
        self._repo = Repo(table)
        # Without a legacy key a family that has no key of its own cannot be redeemed into.
        self._keys = keys or FamilyKeys(table, legacy=None)

    def create_family(self, *, keyed: bool = False) -> str:
        """A new family. `keyed` families (made by the admin CLI) get an AUDIOKEY item holding
        only `keyedAtCreation`, in the same transaction as META, so they are never served the
        shared key: until their key is live they are `busy`."""
        family_id = str(uuid.uuid4())
        now = self._clock()
        if not keyed:
            self._repo.create_family(family_id, now)
            return family_id
        self._table.meta.client.transact_write_items(
            TransactItems=[
                {
                    "Put": {
                        "TableName": self._table.name,
                        "Item": Repo.meta_item(family_id, now),
                        "ConditionExpression": "attribute_not_exists(pk)",
                    }
                },
                {
                    "Put": {
                        "TableName": self._table.name,
                        "Item": {
                            "pk": f"FAMILY#{family_id}",
                            "sk": "AUDIOKEY",
                            "keyedAtCreation": True,
                            "createdAt": now,
                            "updatedAt": now,
                        },
                        "ConditionExpression": "attribute_not_exists(pk)",
                    }
                },
            ]
        )
        return family_id

    def create_pairing_code(self, family_id: str) -> tuple[str, int]:
        """Issue a single-use code. `family_id` must come from an authenticated source."""
        expires = self._clock() + CODE_TTL_MS
        for _ in range(MAX_CODE_ATTEMPTS):
            code = "".join(self._rng.choice(CODE_ALPHABET) for _ in range(CODE_LENGTH))
            try:
                self._table.put_item(
                    Item={
                        "pk": f"PAIR#{code}",
                        "sk": "PAIR",
                        "familyId": family_id,
                        "ttl": expires // 1000 + 1,  # epoch seconds, for lazy cleanup only
                        "expiresAtMs": expires,
                        "used": False,
                    },
                    # an expired-but-undeleted code may be reused; a live one is a collision
                    ConditionExpression="attribute_not_exists(pk) OR expiresAtMs <= :now",
                    ExpressionAttributeValues={":now": self._clock()},
                )
            except ClientError as e:
                if _is_condition_failure(e):
                    continue
                raise
            return code, expires
        raise RuntimeError("could not allocate a unique pairing code")

    def _slot_keys(self, source_ip: str, window: int) -> list[tuple[dict[str, str], int]]:
        ip = _ip_bucket(source_ip)
        return [
            ({"pk": f"RATE#redeem-ip#{ip}#{window}", "sk": "RATE"}, RATE_MAX_FAILS_PER_IP),
            ({"pk": f"RATE#redeem#{window}", "sk": "RATE"}, RATE_MAX_FAILS_GLOBAL),
        ]

    def _refund(self, key: dict[str, str]) -> None:
        """Best-effort: a refund failure must never undo or hide a committed result."""
        try:
            self._table.update_item(
                Key=key,
                UpdateExpression="ADD fails :m",
                ConditionExpression="fails > :zero",
                ExpressionAttributeValues={":m": -1, ":zero": 0},
            )
        except ClientError as e:
            if not _is_condition_failure(e):
                log.exception("could not refund redeem rate slot")
        except BotoCoreError:
            log.exception("could not refund redeem rate slot")

    def _reserve(self, source_ip: str, window: int) -> list[dict[str, str]]:
        """Atomically take one slot in each tier; fail closed with rate_limited."""
        ttl = (window + 1) * RATE_WINDOW_MS // 1000 + RATE_ITEM_GRACE_S
        taken: list[dict[str, str]] = []
        for key, limit in self._slot_keys(source_ip, window):
            try:
                self._table.update_item(
                    Key=key,
                    UpdateExpression="ADD fails :one SET #ttl = :ttl",
                    ConditionExpression="attribute_not_exists(fails) OR fails < :max",
                    ExpressionAttributeNames={"#ttl": "ttl"},
                    ExpressionAttributeValues={":one": 1, ":ttl": ttl, ":max": limit},
                )
            except (ClientError, BotoCoreError) as e:
                if not (isinstance(e, ClientError) and _is_condition_failure(e)):
                    log.exception("redeem rate limiter error; failing closed")
                for k in taken:
                    self._refund(k)
                raise AuthError("rate_limited") from e
            taken.append(key)
        return taken

    def redeem(self, code: str, device_name: str, source_ip: str) -> Pairing:
        """Redeem a pairing code.

        `source_ip` MUST come from the gateway's requestContext, never from client headers.
        """
        name = _clean_device_name(device_name)
        slots = self._reserve(source_ip, self._clock() // RATE_WINDOW_MS)
        # Failed attempts keep their slot; a success gives it back. So does `busy`: a key change or
        # a write conflict raced the request and the caller did nothing wrong.
        try:
            pairing = self._redeem(code, name, slots)
        except AuthError as e:
            if e.code == "busy":
                for key in slots:
                    self._refund(key)
            raise
        for key in slots:
            self._refund(key)
        return pairing

    def _redeem(self, code: str, name: str, slots: list[dict[str, str]]) -> Pairing:
        code = code.strip().upper()
        if len(code) != CODE_LENGTH or any(c not in CODE_ALPHABET for c in code):
            raise AuthError("invalid_code")
        pair = self._table.get_item(Key={"pk": f"PAIR#{code}", "sk": "PAIR"}, ConsistentRead=True)
        item = pair.get("Item")
        if item is None:
            raise AuthError("invalid_code")
        family_id = str(item["familyId"])
        # The key is read before the transaction, so a failure (SSM, DynamoDB) burns no code. A
        # key change between this read and the transaction cancels it, and one retry re-reads.
        for _ in range(2):
            try:
                key = self._read_key(family_id)
            except AuthError as e:
                if e.code == "busy" and self._is_spent(item):
                    raise AuthError("invalid_code") from e  # a dead code is never "busy"
                raise
            except Exception:
                # An SSM or DynamoDB error before the transaction is not the caller's fault.
                for slot in slots:
                    self._refund(slot)
                raise
            try:
                return self._redeem_transaction(code, family_id, name, key)
            except ClientError as e:
                self._raise_unless_retryable(e)
        if self._is_spent(item):
            raise AuthError("invalid_code")  # a dead code is never "busy", even after conflicts
        raise AuthError("busy")

    def _is_spent(self, pair_item: dict[str, Any]) -> bool:
        return bool(pair_item.get("used")) or int(pair_item["expiresAtMs"]) <= self._clock()

    def _read_key(self, family_id: str) -> FamilyKey:
        try:
            return self._keys.current(family_id)
        except KeyDisabledError as e:
            raise AuthError("invalid_code") from e  # a disabled family is not disclosed
        except KeyBusyError as e:
            raise AuthError("busy") from e

    def _redeem_transaction(self, code: str, family_id: str, name: str, key: FamilyKey) -> Pairing:
        now = self._clock()
        device_id = str(uuid.uuid4())
        token = base64.urlsafe_b64encode(secrets.token_bytes(32)).decode().rstrip("=")
        token_hash = _hash_token(token)
        old = "ALL_OLD"
        self._table.meta.client.transact_write_items(
            TransactItems=[
                {
                    "Update": {
                        "TableName": self._table.name,
                        "Key": {"pk": f"PAIR#{code}", "sk": "PAIR"},
                        "UpdateExpression": "SET used = :t",
                        "ConditionExpression": (
                            "attribute_exists(pk) AND used = :f AND expiresAtMs > :now "
                            "AND familyId = :fid"
                        ),
                        "ExpressionAttributeValues": {
                            ":t": True,
                            ":f": False,
                            ":now": now,
                            ":fid": family_id,
                        },
                        "ReturnValuesOnConditionCheckFailure": old,
                    }
                },
                {
                    "ConditionCheck": {
                        "TableName": self._table.name,
                        "Key": {"pk": f"FAMILY#{family_id}", "sk": "META"},
                        "ConditionExpression": (
                            "attribute_exists(pk) AND attribute_not_exists(disabledAt)"
                        ),
                        "ReturnValuesOnConditionCheckFailure": old,
                    }
                },
                {
                    "ConditionCheck": {
                        "TableName": self._table.name,
                        "Key": {"pk": f"FAMILY#{family_id}", "sk": "AUDIOKEY"},
                        "ReturnValuesOnConditionCheckFailure": old,
                        **self._keys.audiokey_condition(key),
                    }
                },
                {
                    "Put": {
                        "TableName": self._table.name,
                        "Item": {
                            "pk": f"FAMILY#{family_id}",
                            "sk": f"DEVICE#{device_id}",
                            "name": name,
                            "tokenHash": token_hash,
                            "createdAt": now,
                            "revoked": False,
                            "audioKeyId": key.key_id,
                            "audioKeyAt": now,
                            "lastSeenAt": now,
                        },
                    }
                },
                {
                    "Put": {
                        "TableName": self._table.name,
                        "Item": {
                            "pk": f"TOKEN#{token_hash}",
                            "sk": "TOKEN",
                            "familyId": family_id,
                            "deviceId": device_id,
                        },
                        "ConditionExpression": "attribute_not_exists(pk)",
                        "ReturnValuesOnConditionCheckFailure": old,
                    }
                },
            ]
        )
        return Pairing(device_id=device_id, token=token, family_id=family_id, audio_key=key.key)

    @staticmethod
    def _raise_unless_retryable(e: ClientError) -> None:
        """Classify a cancelled redeem from the reasons and the `ALL_OLD` items, never from the
        earlier read. Returns when the family's key changed or a write conflicted, so the caller
        reads again. Raises AuthError("invalid_code") when the code or family is refused, and
        re-raises anything else."""
        if e.response["Error"]["Code"] != "TransactionCanceledException":
            raise e
        reasons = e.response.get("CancellationReasons", [])
        codes = [r.get("Code") for r in reasons]
        if not all(c in ("None", "ConditionalCheckFailed", "TransactionConflict") for c in codes):
            raise e
        if "TransactionConflict" in codes:
            return
        failed = {i for i, c in enumerate(codes) if c == "ConditionalCheckFailed"}
        if failed & {_TX_PAIR, _TX_META, _TX_TOKEN}:
            raise AuthError("invalid_code") from e
        if _TX_AUDIOKEY in failed:
            if _plain_item(reasons[_TX_AUDIOKEY]).get("state") == {"S": "disabled"}:
                raise AuthError("invalid_code") from e
            return  # any other shape: the key changed after we read it
        raise e

    def authenticate(self, token: str) -> Device:
        if not _TOKEN_RE.fullmatch(token):
            raise AuthError("unauthorized")
        token_hash = _hash_token(token)
        lookup = self._table.get_item(
            Key={"pk": f"TOKEN#{token_hash}", "sk": "TOKEN"}, ConsistentRead=True
        ).get("Item")
        if lookup is None:
            raise AuthError("unauthorized")
        family_id, device_id = str(lookup["familyId"]), str(lookup["deviceId"])
        dev = self._table.get_item(
            Key={"pk": f"FAMILY#{family_id}", "sk": f"DEVICE#{device_id}"}, ConsistentRead=True
        ).get("Item")
        if (
            dev is None
            or dev.get("revoked")
            or not hmac.compare_digest(str(dev["tokenHash"]), token_hash)
        ):
            raise AuthError("unauthorized")
        return Device(
            family_id=family_id,
            device_id=device_id,
            name=str(dev["name"]),
            markers=DeviceMarkers(
                audio_key_id=str(dev["audioKeyId"]) if "audioKeyId" in dev else None,
                audio_key_at=int(dev["audioKeyAt"]) if "audioKeyAt" in dev else None,
                last_seen_at=int(dev["lastSeenAt"]) if "lastSeenAt" in dev else None,
            ),
        )

    def family_exists(self, family_id: str) -> bool:
        resp = self._table.get_item(
            Key={"pk": f"FAMILY#{family_id}", "sk": "META"}, ConsistentRead=True
        )
        return "Item" in resp

    def list_families(self) -> list[dict[str, Any]]:
        """Every family with its device count. A full-table scan: fine at family scale."""
        kw: dict[str, Any] = {
            "FilterExpression": "begins_with(pk, :f)",
            "ExpressionAttributeValues": {":f": "FAMILY#"},
            "ProjectionExpression": "pk, sk, createdAt",
            "ConsistentRead": True,
        }
        metas: dict[str, int] = {}
        devices: dict[str, int] = {}
        while True:
            resp = self._table.scan(**kw)
            for i in resp["Items"]:
                fid = str(i["pk"]).removeprefix("FAMILY#")
                if i["sk"] == "META":
                    metas[fid] = int(i["createdAt"])
                elif str(i["sk"]).startswith("DEVICE#"):
                    devices[fid] = devices.get(fid, 0) + 1
            if "LastEvaluatedKey" not in resp:
                break
            kw["ExclusiveStartKey"] = resp["LastEvaluatedKey"]
        return [
            {"familyId": f, "createdAt": c, "devices": devices.get(f, 0)}
            for f, c in sorted(metas.items(), key=lambda kv: (kv[1], kv[0]))
        ]

    def list_devices(self, family_id: str) -> list[dict[str, Any]]:
        # Single query, no pagination: a family has a handful of devices, far below 1 MB.
        resp = self._table.query(
            KeyConditionExpression="pk = :pk AND begins_with(sk, :p)",
            ExpressionAttributeValues={":pk": f"FAMILY#{family_id}", ":p": "DEVICE#"},
            ConsistentRead=True,
        )
        return [
            {
                "deviceId": str(i["sk"]).removeprefix("DEVICE#"),
                "name": str(i["name"]),
                "createdAt": format_ms(int(i["createdAt"])),
                "revoked": bool(i["revoked"]),
            }
            for i in resp["Items"]
        ]

    def revoke(self, family_id: str, device_id: str) -> None:
        key = {"pk": f"FAMILY#{family_id}", "sk": f"DEVICE#{device_id}"}
        try:
            resp = self._table.update_item(
                Key=key,
                UpdateExpression="SET revoked = :t",
                ConditionExpression="attribute_exists(pk)",
                ExpressionAttributeValues={":t": True},
                ReturnValues="ALL_NEW",
            )
        except ClientError as e:
            if _is_condition_failure(e):
                return  # unknown device: nothing to revoke
            raise
        self._table.delete_item(
            Key={"pk": f"TOKEN#{resp['Attributes']['tokenHash']}", "sk": "TOKEN"}
        )
