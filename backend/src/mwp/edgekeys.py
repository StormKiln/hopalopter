"""The CDN's key-value store, written by the admin CLI only.

The viewer function reads `k-<sha256 hex of the key>` entries (value `1`) from one KeyValueStore.
Terraform owns the legacy `audio-key` entry; this module never writes or deletes anything that is
not a hashed family name. Imported only by `mwp.admin`, so the Lambda never loads `awscrt` (the
KVS data plane needs SigV4A).

Errors are reported by exception class (and the AWS error code) only. A KVS ARN contains the
account id, so no message, chained cause or traceback from botocore is ever carried.
"""

from __future__ import annotations

import random
import re
import time
from collections.abc import Callable
from typing import Any, Protocol

from botocore.exceptions import BotoCoreError, ClientError

STORE_NAME = "mwp-audio-keys"  # aws_cloudfront_key_value_store.audio.name
_NAME_RE = re.compile(r"k-[0-9a-f]{64}")
_PREFIX = "k-"
_WRITE_RETRIES = 5
_CONFLICT_CODES = frozenset({"ConflictException", "412", "PreconditionFailed"})


class EdgeKeyError(Exception):
    """A KVS operation failed. The message names the operation and the exception class only."""


class EdgeKeys(Protocol):
    reconcilable: bool

    def put(self, name: str) -> None: ...
    def delete(self, name: str) -> None: ...
    def names(self) -> set[str]: ...


def is_family_name(name: str) -> bool:
    """`k-` plus 64 lowercase hex: the only names this CLI writes or deletes."""
    return _NAME_RE.fullmatch(name) is not None


def _family_name(name: str) -> str:
    if not is_family_name(name):
        raise ValueError("not a hashed family name")
    return name


def _code(e: Exception) -> str:
    return str(e.response.get("Error", {}).get("Code", "")) if isinstance(e, ClientError) else ""


def _is_conflict(e: Exception) -> bool:
    if not isinstance(e, ClientError):
        return False
    status = e.response.get("ResponseMetadata", {}).get("HTTPStatusCode")
    return _code(e) in _CONFLICT_CODES or status == 412


def error_summary(e: BaseException) -> str:
    """The exception class and, for an AWS error, its code: never the message, which can carry an
    account id or a role ARN. A modelled error class is named by its code already."""
    name, code = type(e).__name__, _code(e) if isinstance(e, Exception) else ""
    return name if not code or code == name else f"{name} ({code})"


def _fail(op: str, e: Exception) -> EdgeKeyError:
    return EdgeKeyError(f"{op} failed: {error_summary(e)}")


class KvsEdgeKeys:
    reconcilable = True

    def __init__(self, kvs: Any, cloudfront: Any, store_name: str = STORE_NAME) -> None:
        self._kvs = kvs
        self._cloudfront = cloudfront
        self._store_name = store_name
        self._arn_cache: str | None = None

    @classmethod
    def connect(cls) -> KvsEdgeKeys:
        import boto3  # noqa: PLC0415 - the admin CLI only

        return cls(boto3.client("cloudfront-keyvaluestore"), boto3.client("cloudfront"))

    def _arn(self) -> str:
        if self._arn_cache is None:
            try:
                resp = self._cloudfront.describe_key_value_store(Name=self._store_name)
            except (ClientError, BotoCoreError) as e:
                raise _fail("find the key-value store", e) from None
            self._arn_cache = str(resp["KeyValueStore"]["ARN"])
        return self._arn_cache

    def _etag(self, arn: str) -> str:
        try:
            return str(self._kvs.describe_key_value_store(KvsARN=arn)["ETag"])
        except (ClientError, BotoCoreError) as e:
            raise _fail("describe the key-value store", e) from None

    def _write(self, op: str, call: Callable[[str, str], None]) -> None:
        """DescribeKeyValueStore for the ETag, then `call(arn, etag)`; a conflict (the ETag moved)
        starts again with a fresh ETag, up to five more times, with jitter."""
        arn = self._arn()
        for attempt in range(_WRITE_RETRIES + 1):
            etag = self._etag(arn)  # the store is proved to exist before the write below
            try:
                call(arn, etag)
                return
            except (ClientError, BotoCoreError) as e:
                if _is_conflict(e) and attempt < _WRITE_RETRIES:
                    time.sleep(random.uniform(0.05, 0.3))
                    continue
                raise _fail(op, e) from None
        raise AssertionError("unreachable")  # pragma: no cover

    def put(self, name: str) -> None:
        _family_name(name)
        self._write(
            "put key",
            lambda arn, etag: self._kvs.put_key(Key=name, Value="1", KvsARN=arn, IfMatch=etag),
        )

    def delete(self, name: str) -> None:
        """Delete `name`. A key that is already gone is success, but only because the store itself
        was described in this same call: a wrong or missing store is an error."""
        _family_name(name)

        def call(arn: str, etag: str) -> None:
            try:
                self._kvs.delete_key(Key=name, KvsARN=arn, IfMatch=etag)
            except ClientError as e:
                if _code(e) != "ResourceNotFoundException":
                    raise

        self._write("delete key", call)

    def names(self) -> set[str]:
        arn = self._arn()
        out: set[str] = set()
        token: str | None = None
        while True:
            kwargs: dict[str, Any] = {"KvsARN": arn}
            if token:
                kwargs["NextToken"] = token
            try:
                resp = self._kvs.list_keys(**kwargs)
            except (ClientError, BotoCoreError) as e:
                raise _fail("list keys", e) from None
            out |= {i["Key"] for i in resp.get("Items", []) if str(i["Key"]).startswith(_PREFIX)}
            token = resp.get("NextToken")
            if not token:
                return out


class FakeEdgeKeys:
    """An in-memory KVS for tests. `calls` records every put and delete in order; `after_names`
    runs once after each `names()` snapshot (to simulate a write between two reads); `fail_on`
    maps an operation to an exception to raise."""

    reconcilable = True

    def __init__(self) -> None:
        self._names: set[str] = set()
        self.calls: list[tuple[str, str]] = []
        self.after_names: Callable[[], None] | None = None
        self.on_put: Callable[[str], None] | None = None
        self.fail_on: dict[str, Exception] = {}

    def put(self, name: str) -> None:
        _family_name(name)
        if (e := self.fail_on.get("put")) is not None:
            raise e
        self.calls.append(("put", name))
        if self.on_put:
            self.on_put(name)
        self._names.add(name)

    def put_raw(self, name: str) -> None:
        """Add a name without the writer's validation (a name someone else put in the store)."""
        self._names.add(name)

    def delete(self, name: str) -> None:
        _family_name(name)
        if (e := self.fail_on.get("delete")) is not None:
            raise e
        self.calls.append(("delete", name))
        self._names.discard(name)

    def names(self) -> set[str]:
        snapshot = set(self._names)
        hook, self.after_names = self.after_names, None
        if hook:
            hook()
        return snapshot


class LocalEdgeKeys:
    """Under MWP_LOCAL=1 there is no KVS: the local CDN reads AUDIOKEY items directly."""

    reconcilable = False

    def put(self, name: str) -> None:
        pass

    def delete(self, name: str) -> None:
        pass

    def names(self) -> set[str]:
        return set()
