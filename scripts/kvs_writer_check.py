#!/usr/bin/env python3
"""Exercises the real key-value store writer against the TEST store only (infra/README.md).

    kvs_writer_check.py

Uses `mwp.edgekeys.KvsEdgeKeys` (the code `mwp-admin` writes the live store with) against
`mwp-audio-keys-test`, the test-only store that no distribution serves. Any other store name is
refused before a single AWS call, and the live `mwp-audio-keys` is never touched. Steps, with fresh
random names `k-<64 hex>` (never a real key; the writer's value is the constant `1`):

    a  put a name                       must succeed
    b  list the store                   must contain it
    c  delete it                        must succeed
    d  delete it again                  REPORT: what the service answers for a missing key (success
                                        or an error code), and what the writer does with it
    e  list the store                   must not contain it
    f  PutKey of a second fresh name    REPORT: the error code and HTTP status for a stale IfMatch
       with a stale ETag                (ConflictException / 409, or 412?), then make sure that name
                                        does not exist
    g  clean up, always                 delete both names (a missing one is fine), then list

Output discipline: one line per step, `ok|FAIL <step>: <outcome>`, where the outcome is only an
exception class, an AWS error code or an HTTP status. Never an ARN, account id, ETag, store id or
name: no message from botocore is printed. Needs AWS_PROFILE; region us-east-1.

Exit 0 when every step is as expected, 1 when one is not (or cleanup failed), 2 when the check
could not run.
"""

from __future__ import annotations

import os
import secrets
import sys
from typing import Any, TextIO

from botocore.exceptions import BotoCoreError, ClientError
from mwp.edgekeys import STORE_NAME, EdgeKeyError, KvsEdgeKeys, error_summary

TEST_STORE = "mwp-audio-keys-test"  # aws_cloudfront_key_value_store.test.name
REGION = "us-east-1"
STALE_ETAG = "E0000000000000"  # used only if the real, earlier ETag could not be taken


class RefusedError(Exception):
    """The store name is not the test store."""


def fresh_name() -> str:
    return "k-" + secrets.token_hex(32)


def _outcome(e: BaseException) -> str:
    """Class, AWS error code and HTTP status of an error, never its message."""
    status = None
    if isinstance(e, ClientError):
        status = e.response.get("ResponseMetadata", {}).get("HTTPStatusCode")
    text = error_summary(e)
    return text if status is None else f"{text}, HTTP {status}"


def _writer_outcome(e: Exception) -> str:
    # EdgeKeyError messages are built from the class and code only (mwp.edgekeys).
    return str(e) if isinstance(e, EdgeKeyError) else _outcome(e)


class _Report:
    def __init__(self, out: TextIO) -> None:
        self._out = out
        self.ok = True

    def line(self, good: bool, step: str, outcome: str) -> None:
        self.ok = self.ok and good
        print(f"{'ok' if good else 'FAIL'} {step}: {outcome}", file=self._out)


def run(kvs: Any, cloudfront: Any, store_name: str, out: TextIO) -> bool:
    """Run the sequence against `store_name` (only the test store). True when all as expected."""
    if store_name != TEST_STORE or store_name == STORE_NAME:
        raise RefusedError("refusing to run against any store but the test store")
    edge = KvsEdgeKeys(kvs, cloudfront, store_name=store_name)
    report = _Report(out)
    name, other = fresh_name(), fresh_name()
    try:
        _steps(kvs, cloudfront, edge, store_name, name, other, report)
    finally:
        _cleanup(edge, (name, other), report)
    return report.ok


def _steps(
    kvs: Any, cloudfront: Any, edge: KvsEdgeKeys, store_name: str, name: str, other: str, r: _Report
) -> None:
    try:
        arn = str(cloudfront.describe_key_value_store(Name=store_name)["KeyValueStore"]["ARN"])
        earlier_etag = str(kvs.describe_key_value_store(KvsARN=arn)["ETag"])  # stale after a write
    except (ClientError, BotoCoreError, KeyError) as e:
        r.line(False, "a put", f"could not find the store: {_outcome(e)}")
        return

    try:
        edge.put(name)
        r.line(True, "a put", "written")
        present = edge.names()
        r.line(name in present, "b names", "contains the name" if name in present else "missing")
        if name not in present:
            return
        edge.delete(name)
        r.line(True, "c delete", "deleted")
    except Exception as e:  # noqa: BLE001 - reported by class and code only
        r.line(False, "a-c put, names, delete", _writer_outcome(e))
        return

    _report_missing_delete(kvs, edge, arn, name, r)

    try:
        gone = name not in edge.names()
    except Exception as e:  # noqa: BLE001
        r.line(False, "e names", _writer_outcome(e))
    else:
        r.line(gone, "e names", "no longer contains the name" if gone else "still contains it")

    _stale_etag_probe(kvs, arn, earlier_etag, other, r)


def _report_missing_delete(kvs: Any, edge: KvsEdgeKeys, arn: str, name: str, r: _Report) -> None:
    """Step d: what the service itself says to deleting a key that is not there."""
    try:
        etag = str(kvs.describe_key_value_store(KvsARN=arn)["ETag"])
        kvs.delete_key(Key=name, KvsARN=arn, IfMatch=etag)
        service = "success"
    except (ClientError, BotoCoreError, KeyError) as e:
        service = _outcome(e)
    try:
        edge.delete(name)
        writer = "ok"
    except Exception as e:  # noqa: BLE001
        writer = _writer_outcome(e)
    r.line(writer == "ok", "d delete again", f"service answered {service}; writer.delete {writer}")


def _stale_etag_probe(kvs: Any, arn: str, stale: str, other: str, r: _Report) -> None:
    """Step f: PutKey with an ETag that is no longer current, straight on the client."""
    try:
        kvs.put_key(Key=other, Value="1", KvsARN=arn, IfMatch=stale or STALE_ETAG)
    except (ClientError, BotoCoreError) as e:
        r.line(True, "f stale etag", f"PutKey answered {_outcome(e)}")
    except Exception as e:  # noqa: BLE001
        r.line(False, "f stale etag", _outcome(e))
    else:
        r.line(True, "f stale etag", "PutKey answered success (the stale ETag was accepted)")


def _cleanup(edge: KvsEdgeKeys, names: tuple[str, ...], r: _Report) -> None:
    """Step g: delete every name (a missing key is fine) and check none is left."""
    failed: list[str] = []
    for n in names:
        try:
            edge.delete(n)
        except Exception as e:  # noqa: BLE001
            failed.append(_writer_outcome(e))
    try:
        left = [n for n in names if n in edge.names()]
    except Exception as e:  # noqa: BLE001
        failed.append(_writer_outcome(e))
        left = []
    if left:
        failed.append(f"{len(left)} name(s) still in the store")
    r.line(not failed, "g cleanup", "; ".join(failed) if failed else "both names gone")


def main() -> int:
    if not os.environ.get("AWS_PROFILE"):
        print(
            "AWS_PROFILE is not set (AWS_PROFILE=<profile> make kvs-writer-check)", file=sys.stderr
        )
        return 2
    try:
        import boto3  # in the backend's locked environment (awscrt does the SigV4A)

        kvs = boto3.client("cloudfront-keyvaluestore", region_name=REGION)
        cloudfront = boto3.client("cloudfront", region_name=REGION)
        ok = run(kvs, cloudfront, TEST_STORE, sys.stdout)
    except Exception as exc:  # noqa: BLE001 - report the class only, never the message
        print(f"kvs-writer-check could not run: {type(exc).__name__}", file=sys.stderr)
        return 2
    print("all steps as expected" if ok else "FAILED: see the lines above")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
