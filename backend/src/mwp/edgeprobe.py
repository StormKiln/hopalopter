"""Ask the real CDN whether it serves a key yet: one HEAD for the catalogue (admin CLI only).

The URL holds `?k=<key>`, so nothing here prints, logs or raises it: callers report a failure by
exception class only. No proxy and no redirects, so the key goes to exactly one host.
"""

from __future__ import annotations

import os
import urllib.error
import urllib.request
from collections.abc import Callable
from typing import Any

DISTRIBUTION_COMMENT = "mwp audio"  # aws_cloudfront_distribution.audio.comment
PATH = "/catalog.json"


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args: Any, **kwargs: Any) -> None:
        return None


_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect)


def head_status(base: str, key: str) -> int:
    """The status of `HEAD <base>/catalog.json?k=<key>`. Error bodies are not read."""
    request = urllib.request.Request(f"{base}{PATH}?k={key}", method="HEAD")
    try:
        with _OPENER.open(request, timeout=20) as response:
            return int(response.status)
    except urllib.error.HTTPError as e:  # includes an unfollowed 3xx
        return e.code


def distribution_domain(cloudfront: Any) -> str:
    """The audio distribution's domain name, found by its comment. Never printed."""
    found = [
        item["DomainName"]
        for page in cloudfront.get_paginator("list_distributions").paginate()
        for item in page.get("DistributionList", {}).get("Items", [])
        if item.get("Comment") == DISTRIBUTION_COMMENT
    ]
    if len(found) != 1:
        raise LookupError(f"expected one audio distribution, found {len(found)}")
    return str(found[0])


def make_probe() -> Callable[[str], int] | None:
    """A function from a key to the CDN's HEAD status, or None under the local harness (the local
    CDN only serves a key once it is promoted, so there is nothing to wait for)."""
    if os.environ.get("MWP_LOCAL") == "1":
        return None
    import boto3  # noqa: PLC0415

    base = f"https://{distribution_domain(boto3.client('cloudfront'))}"
    return lambda key: head_status(base, key)
