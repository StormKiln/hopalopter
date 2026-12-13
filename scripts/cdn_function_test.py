#!/usr/bin/env python3
"""Runs CloudFront TestFunction events against the candidate viewer function (infra/README.md).

    cdn_function_test.py

The candidate (`mwp-audio-auth-candidate`) is the same code as the live function, associated with
the test-only KeyValueStore that holds the committed dummy fixture
(docs/sync-wire-fixtures/audio-key-id.json). It is attached to no distribution, so this touches
nothing real and uses no real key. Six events, expected results in the table below. Needs
AWS_PROFILE; makes read-only `describe_function` and `test_function` calls.

Output discipline. The TestFunction result holds three things that must never reach a terminal or a
log: `FunctionOutput` (it echoes the request, including `querystring.k`), `FunctionSummary` (it
holds the KeyValueStore ARN, which contains the account id) and the execution logs. This script
reads only two derived values per event: the outcome (the status code the function returned, or
"pass" when it let the request through) and ComputeUtilization, and prints those. A failed call is
reported by exception class, never by message.

Exit 0 when every event matches and ComputeUtilization stays within MAX_COMPUTE; 1 when one does
not; 2 when the run itself could not be completed.
"""

from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path
from typing import Any, TextIO

FUNCTION_NAME = "mwp-audio-auth-candidate"
FIXTURE = Path(__file__).resolve().parents[1] / "docs" / "sync-wire-fixtures" / "audio-key-id.json"
# The design's budget for the function: keep ComputeUtilization (percent) under this.
MAX_COMPUTE = 50.0

# A well-shaped key that no store holds, and one that fails the 16-128 [A-Za-z0-9_-] shape check.
JUNK_KEY = "junk-key-not-in-any-store-0000"
BAD_SHAPE_KEY = "bad.shape!"


def events(fixture: dict[str, str]) -> list[tuple[str, str, str | None, str]]:
    """(label, method, k or None, expected outcome) for the six events."""
    return [
        ("OPTIONS preflight", "OPTIONS", None, "204"),
        ("no k", "GET", None, "403"),
        ("junk k", "GET", JUNK_KEY, "403"),
        ("badly shaped k", "GET", BAD_SHAPE_KEY, "403"),
        ("dummy legacy key", "GET", fixture["legacyKey"], "pass"),
        ("dummy family key", "GET", fixture["key"], "pass"),
    ]


def event_object(method: str, k: str | None) -> bytes:
    """A viewer-request event as TestFunction takes it (TEST-NET address, no real host)."""
    querystring = {} if k is None else {"k": {"value": k}}
    return json.dumps(
        {
            "version": "1.0",
            "context": {"eventType": "viewer-request"},
            "viewer": {"ip": "192.0.2.1"},
            "request": {
                "method": method,
                "uri": "/catalog.json",
                "querystring": querystring,
                "headers": {},
                "cookies": {},
            },
        }
    ).encode()


def outcome(function_output: Any) -> str:
    """ "pass" if the function let the request through, else the status code it answered with.

    Only the shape is read; nothing from the output is returned except a status code.
    "unreadable" means the output was none of the shapes we know.
    """
    try:
        data = json.loads(function_output)
    except (TypeError, ValueError):
        return "unreadable"
    if not isinstance(data, dict):
        return "unreadable"
    response = data.get("response")
    for holder in (response, data):
        if isinstance(holder, dict):
            code = holder.get("statusCode")
            if isinstance(code, int) and not isinstance(code, bool) and 100 <= code <= 599:
                return str(code)
    request = data.get("request")
    if isinstance(request, dict) or ("method" in data and "uri" in data):
        return "pass"
    return "unreadable"


def compute(result: dict[str, Any]) -> float | None:
    """ComputeUtilization as a number, or None when absent or not numeric."""
    raw = str(result.get("ComputeUtilization", "")).strip()
    return float(raw) if re.fullmatch(r"\d{1,3}(\.\d+)?", raw) else None


def run(client: Any, fixture: dict[str, str], out: TextIO) -> bool:
    """Run the six events; print one line per event. True when everything matched."""
    described = client.describe_function(Name=FUNCTION_NAME, Stage="LIVE")
    etag = described["ETag"]
    ok = True
    for label, method, k, expected in events(fixture):
        result = client.test_function(
            Name=FUNCTION_NAME,
            IfMatch=etag,
            Stage="LIVE",
            EventObject=event_object(method, k),
        )["TestResult"]
        got = (
            "function-error"
            if result.get("FunctionErrorMessage")
            else outcome(result.get("FunctionOutput"))
        )
        used = compute(result)
        good = got == expected
        within = used is not None and used < MAX_COMPUTE
        used_text = "n/a" if used is None else f"{used:g}"
        verdict = "ok" if good and within else "FAIL"
        note = "" if within else f" (ComputeUtilization must be under {MAX_COMPUTE:g})"
        print(
            f"{verdict}  {label}: expected {expected}, got {got}, compute {used_text}{note}",
            file=out,
        )
        ok = ok and good and within
    return ok


def main() -> int:
    if not os.environ.get("AWS_PROFILE"):
        print(
            "AWS_PROFILE is not set (AWS_PROFILE=<profile> make cdn-function-test)", file=sys.stderr
        )
        return 2
    try:
        import boto3  # in the backend's locked environment

        fixture = json.loads(FIXTURE.read_text())
        ok = run(boto3.client("cloudfront"), fixture, sys.stdout)
    except Exception as exc:  # noqa: BLE001 - report the class only, never the message
        print(f"cdn-function-test could not run: {type(exc).__name__}", file=sys.stderr)
        return 2
    print("all events matched" if ok else "FAILED: see the lines above")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
