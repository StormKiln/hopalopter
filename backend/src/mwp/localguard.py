"""Keeps the local harness (moto) from ever reaching real AWS.

Every local entry point (the API/CDN adapter, the moto seeding step and `mwp-admin` run with
`MWP_LOCAL=1`) checks the environment first.
"""

from __future__ import annotations

import urllib.parse
from collections.abc import Mapping

LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})
# boto3 lets a service-specific endpoint override AWS_ENDPOINT_URL.
_SERVICE_ENDPOINTS = ("AWS_ENDPOINT_URL_DYNAMODB", "AWS_ENDPOINT_URL_SSM")


def _is_loopback(url: str) -> bool:
    return urllib.parse.urlsplit(url).hostname in LOOPBACK_HOSTS


def loopback_endpoint_error(env: Mapping[str, str]) -> str | None:
    """Why `env` could send AWS calls somewhere other than a loopback host, or None."""
    hosts = ", ".join(sorted(LOOPBACK_HOSTS))
    endpoint = env.get("AWS_ENDPOINT_URL", "")
    if not _is_loopback(endpoint):
        return (
            f"AWS_ENDPOINT_URL must point at a loopback host ({hosts}), got {endpoint or 'nothing'}"
        )
    for name in _SERVICE_ENDPOINTS:
        value = env.get(name)
        if value is not None and not _is_loopback(value):
            return f"{name} must be unset or point at a loopback host ({hosts}), got {value}"
    if env.get("AWS_IGNORE_CONFIGURED_ENDPOINT_URLS", "").strip().lower() in ("1", "true"):
        return "AWS_IGNORE_CONFIGURED_ENDPOINT_URLS would bypass the loopback endpoint"
    return None
