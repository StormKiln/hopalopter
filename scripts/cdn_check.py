#!/usr/bin/env python3
"""Checks the real distribution's viewer function with one HEAD request per key (infra/README.md).

    cdn_check.py

    real legacy key        -> must give 200  (every paired device still plays)
    dummy legacy key       -> must give 403  (the fixture's, not in the serving store)
    dummy family key       -> must give 403  (the fixture's, not in the serving store)
    a random junk key      -> must give 403

The real key is read from SSM (`/mwp/audio-key`) in this process and goes nowhere but the request.
The distribution is found by its comment, so no host or id is needed. This prints only the four
statuses: never a key, the host, the distribution or any response header, and a failure is
reported by exception class. Needs AWS_PROFILE. Run it after `make infra-apply`; a request made
before the function update reaches the edges can still see the old function (a 403 for a dummy
key is the same either way), so rerun after a minute if the real key does not give 200.

Exit 0 when all four match, 1 when one does not, 2 when the check could not run.
"""

from __future__ import annotations

import json
import os
import secrets
import sys
import urllib.error
import urllib.request
from collections.abc import Callable
from pathlib import Path
from typing import Any, TextIO

FIXTURE = Path(__file__).resolve().parents[1] / "docs" / "sync-wire-fixtures" / "audio-key-id.json"
DISTRIBUTION_COMMENT = "mwp audio"  # aws_cloudfront_distribution.audio.comment
KEY_PARAMETER = "/mwp/audio-key"
PATH = "/catalog.json"


def domain_of(cloudfront: Any) -> str:
    """The audio distribution's domain name. Never printed."""
    found = []
    for page in cloudfront.get_paginator("list_distributions").paginate():
        for item in page.get("DistributionList", {}).get("Items", []):
            if item.get("Comment") == DISTRIBUTION_COMMENT:
                found.append(item["DomainName"])
    if len(found) != 1:
        raise LookupError(f"expected one audio distribution, found {len(found)}")
    return found[0]


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """A redirect would send the key to another URL; surface it as its own status instead."""

    def redirect_request(self, *args, **kwargs):
        return None


# No proxy (the real key must not pass through one, whatever the environment says) and no redirects.
_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect)


def head_status(domain: str, key: str) -> int:
    """The status of `HEAD https://<domain>/catalog.json?k=<key>`. Error bodies are not read."""
    request = urllib.request.Request(f"https://{domain}{PATH}?k={key}", method="HEAD")
    try:
        with _OPENER.open(request, timeout=20) as response:
            return response.status
    except urllib.error.HTTPError as exc:  # includes an unfollowed 3xx
        return exc.code


def run(
    keys: list[tuple[str, str, int]],
    status_of: Callable[[str], int],
    out: TextIO,
) -> bool:
    """keys are (label, key, expected status). Prints `ok|FAIL label: status`."""
    ok = True
    for label, key, expected in keys:
        got = status_of(key)
        good = got == expected
        print(f"{'ok  ' if good else 'FAIL'}  {label}: {got} (expected {expected})", file=out)
        ok = ok and good
    return ok


def main() -> int:
    if not os.environ.get("AWS_PROFILE"):
        print("AWS_PROFILE is not set (AWS_PROFILE=<profile> make cdn-check)", file=sys.stderr)
        return 2
    try:
        import boto3  # in the backend's locked environment

        fixture = json.loads(FIXTURE.read_text())
        domain = domain_of(boto3.client("cloudfront"))
        real = boto3.client("ssm").get_parameter(Name=KEY_PARAMETER, WithDecryption=True)[
            "Parameter"
        ]["Value"]
        keys = [
            ("real legacy key", real, 200),
            ("dummy legacy key", fixture["legacyKey"], 403),
            ("dummy family key", fixture["key"], 403),
            ("junk key", secrets.token_urlsafe(32), 403),
        ]
        ok = run(keys, lambda key: head_status(domain, key), sys.stdout)
    except Exception as exc:  # noqa: BLE001 - report the class only, never the message
        print(f"cdn-check could not run: {type(exc).__name__}", file=sys.stderr)
        return 2
    print("all statuses as expected" if ok else "FAILED: see the lines above")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
