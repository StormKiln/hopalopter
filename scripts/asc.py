#!/usr/bin/env python3
"""App Store Connect helper for TestFlight uploads (docs/release.md).

    asc.py ensure-bundle-id --bundle-id ID --name NAME
        Register the bundle id (platform IOS) if App Store Connect does not have it. Idempotent.
    asc.py preflight --bundle-id ID --name NAME --version 1.0 --build 123 [--allow-branch]
        0. require a clean git tree with HEAD on origin/main's history (--allow-branch lifts only
           the second condition);
        1. ensure the bundle id is registered (above);
        2. require the App Store Connect *app record* for it (the API cannot create apps, so a
           missing one stops with step-by-step instructions);
        3. require BUILD to be greater than every build already uploaded for VERSION.
    asc.py status --bundle-id ID --version 1.0 --build 123 [--wait-minutes 20]
        Poll Apple's processing of one uploaded build. Exit 0 when VALID, 1 when Apple marks it
        FAILED or INVALID (or a query fails), 2 (--pending-exit-code) when still processing.

Credentials come from env ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH (the AuthKey_<id>.p8 file,
kept outside the repo): the same three `xcodebuild -allowProvisioningUpdates` uses.

Adapted from an earlier project's ASC helper. The ES256 token is signed with `cryptography`
(the standard library has no ECDSA). PyJWT is not in this repo's lock and the token is ~20 lines,
so it is built by hand; `cryptography` is a dev dependency of backend/ and the Makefile runs
this inside that locked environment. Everything else is standard library. The pure parts (token
claims, the bundle id / app / build-number decisions) are unit tested in tests/test_asc.py
against recorded responses; no test calls Apple.

A failed query is an error, never a pass: "could not check" is not "no builds found".
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable, Iterable
from typing import Protocol

API = "https://api.appstoreconnect.apple.com/v1/"
AUDIENCE = "appstoreconnect-v1"
# Apple rejects tokens that live longer than 20 minutes; stay clear of the limit.
TOKEN_LIFETIME = 900
POLL_SECONDS = 15
REQUEST_TIMEOUT = 30

VERSION_RE = re.compile(r"^\d+\.\d+(\.\d+)?$")
BUILD_RE = re.compile(r"^\d+(\.\d+){0,2}$")
BUNDLE_RE = re.compile(r"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$")
# Names in the developer portal: letters, digits and spaces.
NAME_RE = re.compile(r"^[A-Za-z0-9 ]{1,60}$")

APP_RECORD_HELP = (
    "App Store Connect has no app record for bundle id {bundle_id}. The API cannot create apps, "
    "so create it once by hand:\n"
    "  1. appstoreconnect.apple.com > Apps > + > New App\n"
    "  2. Platform iOS, your app name, primary language, Bundle ID {bundle_id} "
    "(it is registered now), a SKU (suggestion: magicwoodsplayer), Full Access\n"
    "  3. Run this check again.\n"
    'Details: docs/release.md, section "Create the App Store Connect app record".'
)


class AscError(Exception):
    """A check failed or could not be completed. The message is shown as is."""


# ---- JWT (ES256) ----


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def jwt_header(key_id: str) -> dict:
    return {"alg": "ES256", "kid": key_id, "typ": "JWT"}


def jwt_claims(issuer_id: str, now: int) -> dict:
    return {"iss": issuer_id, "iat": now, "exp": now + TOKEN_LIFETIME, "aud": AUDIENCE}


def signing_input(key_id: str, issuer_id: str, now: int) -> bytes:
    def enc(value: dict) -> str:
        return b64url(json.dumps(value, separators=(",", ":")).encode())

    return f"{enc(jwt_header(key_id))}.{enc(jwt_claims(issuer_id, now))}".encode("ascii")


def der_to_raw(r: int, s: int) -> bytes:
    """JWS wants ES256 signatures as r || s, 32 bytes each, not the DER that OpenSSL returns."""
    return r.to_bytes(32, "big") + s.to_bytes(32, "big")


def make_token(key_id: str, issuer_id: str, key_pem: bytes, now: int | None = None) -> str:
    from cryptography.exceptions import UnsupportedAlgorithm
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

    try:
        key = serialization.load_pem_private_key(key_pem, password=None)
    except (ValueError, TypeError, UnsupportedAlgorithm):
        raise AscError("ASC_KEY_PATH is not a readable unencrypted PEM private key (.p8)") from None
    if not isinstance(key, ec.EllipticCurvePrivateKey) or key.curve.name != "secp256r1":
        raise AscError("ASC_KEY_PATH is not an App Store Connect (P-256) private key")
    body = signing_input(key_id, issuer_id, int(time.time()) if now is None else now)
    r, s = decode_dss_signature(key.sign(body, ec.ECDSA(hashes.SHA256())))
    return f"{body.decode('ascii')}.{b64url(der_to_raw(r, s))}"


# ---- Build numbers ----


def build_key(build: str) -> tuple[int, int, int]:
    if not BUILD_RE.match(build):
        raise ValueError(f"not a build number: {build!r}")
    parts = [int(p) for p in build.split(".")]
    return tuple(parts + [0] * (3 - len(parts)))  # type: ignore[return-value]


def highest_build(builds: Iterable[str]) -> str | None:
    """The highest numeric build number. Apple's build strings are digits and dots; anything
    else cannot collide with ours and is ignored."""
    numeric = [b for b in builds if BUILD_RE.match(b)]
    return max(numeric, key=build_key) if numeric else None


def check_build_number(build: str, highest: str | None, version: str) -> None:
    if highest is not None and build_key(build) <= build_key(highest):
        raise AscError(
            f"Build {build} is not greater than build {highest}, which App Store Connect already "
            f"has for version {version}. Apple refuses a build number it has seen. Upload from an "
            f"up-to-date main (the build number is the commit count), or pass a higher one: "
            f"BUILD_NUMBER=<n> where n > {highest}."
        )


def builds_in(pages: Iterable[dict]) -> list[str]:
    """Build numbers (attributes.version) from pages of GET /v1/builds."""
    return [item["attributes"]["version"] for page in pages for item in page.get("data", [])]


# ---- Bundle id and app record decisions ----


def find_bundle_id(payload: dict, identifier: str) -> str | None:
    """The resource id of the bundle id registered as exactly `identifier`, else None.

    GET /v1/bundleIds?filter[identifier]= can return near matches (an `.uitests` sibling, or a
    longer identifier sharing the prefix), so the match is on equality, never on "got a result".
    """
    for item in payload.get("data", []):
        if item.get("attributes", {}).get("identifier") == identifier:
            return item["id"]
    return None


def bundle_id_body(identifier: str, name: str) -> dict:
    """POST /v1/bundleIds body: an explicit iOS app id."""
    return {
        "data": {
            "type": "bundleIds",
            "attributes": {"identifier": identifier, "name": name, "platform": "IOS"},
        }
    }


def find_app(payload: dict, bundle_id: str) -> str:
    """The app record's id for exactly `bundle_id`, or an AscError with creation instructions."""
    matches = [
        item["id"]
        for item in payload.get("data", [])
        if item.get("attributes", {}).get("bundleId") == bundle_id
    ]
    if not matches:
        raise AscError(APP_RECORD_HELP.format(bundle_id=bundle_id))
    if len(matches) > 1:
        raise AscError(f"{len(matches)} App Store Connect apps have bundle id {bundle_id}")
    return matches[0]


# ---- Processing status ----

DONE_OK = {"VALID"}
DONE_BAD = {"FAILED", "INVALID"}


def processing_state(payload: dict, version: str, build: str) -> str:
    """The processing state of exactly this build, from GET /v1/builds?include=preReleaseVersion.

    NOT_VISIBLE_YET when Apple has not listed it yet (normal for a few minutes after upload).
    """
    data = payload.get("data", [])
    if len(data) > 1:
        raise AscError(f"App Store Connect returned {len(data)} builds for {version} ({build})")
    if not data:
        return "NOT_VISIBLE_YET"
    item = data[0]
    pre_id = (item.get("relationships", {}).get("preReleaseVersion", {}).get("data") or {}).get(
        "id"
    )
    pre = next(
        (
            inc
            for inc in payload.get("included", [])
            if inc.get("type") == "preReleaseVersions" and inc.get("id") == pre_id
        ),
        None,
    )
    got_build = item["attributes"].get("version")
    got_version = (pre or {}).get("attributes", {}).get("version")
    if got_build != build or got_version != version:
        raise AscError(
            f"App Store Connect returned build {got_version} ({got_build}), "
            f"not the requested {version} ({build})"
        )
    return item["attributes"].get("processingState") or "UNKNOWN"


def poll(
    fetch: Callable[[], dict],
    version: str,
    build: str,
    attempts: int,
    sleep: Callable[[float], None],
    log: Callable[[str], None],
) -> str | None:
    """Poll until VALID (returns it), FAILED/INVALID (raises) or attempts run out (None)."""
    previous = None
    for attempt in range(attempts):
        state = processing_state(fetch(), version, build)
        if state != previous:
            log(f"Build processing: {state}")
        previous = state
        if state in DONE_OK:
            return state
        if state in DONE_BAD:
            raise AscError(
                f"Apple marked build {version} ({build}) {state}. Check the email Apple sent."
            )
        if attempt + 1 < attempts:
            sleep(POLL_SECONDS)
    return None


# ---- Inputs ----


def validate(bundle_id: str, version: str | None = None, build: str | None = None) -> None:
    if not BUNDLE_RE.match(bundle_id):
        raise AscError(f"Not a bundle ID: {bundle_id!r}")
    if version is not None and not VERSION_RE.match(version):
        raise AscError(f"Not a marketing version (x.y.z): {version!r}")
    if build is not None and not BUILD_RE.match(build):
        raise AscError(f"Not a build number: {build!r}")


def credentials() -> tuple[str, str, bytes]:
    names = ("ASC_KEY_ID", "ASC_ISSUER_ID", "ASC_KEY_PATH")
    missing = [n for n in names if not os.environ.get(n)]
    if missing:
        raise AscError(f"Missing env: {', '.join(missing)} (docs/release.md)")
    path = os.path.expanduser(os.environ["ASC_KEY_PATH"])
    try:
        with open(path, "rb") as f:
            pem = f.read()
    except OSError as e:
        raise AscError(f"Cannot read ASC_KEY_PATH: {e.strerror}") from None
    return os.environ["ASC_KEY_ID"], os.environ["ASC_ISSUER_ID"], pem


# ---- HTTP ----


class Api(Protocol):
    """What the commands need from App Store Connect (a fake in the tests)."""

    def get(self, path: str, params: dict[str, str]) -> dict: ...

    def pages(self, path: str, params: dict[str, str]) -> Iterable[dict]: ...

    def post(self, path: str, body: dict) -> dict: ...

    def delete(self, path: str) -> None: ...


class Client:
    def __init__(self, key_id: str, issuer_id: str, pem: bytes):
        self._creds = (key_id, issuer_id, pem)

    def _send(self, request: urllib.request.Request) -> dict:
        # A fresh token per request: status polling outlives one token's lifetime.
        request.add_header("Authorization", f"Bearer {make_token(*self._creds)}")
        try:
            with urllib.request.urlopen(request, timeout=REQUEST_TIMEOUT) as response:
                return json.load(response)
        except urllib.error.HTTPError as e:
            # Apple's error body names the problem (and never echoes the token).
            detail = ""
            try:
                errors = json.load(e).get("errors", [])
                detail = "; ".join(x.get("detail") or x.get("title") or "" for x in errors)
            except (ValueError, OSError):
                pass
            raise AscError(
                f"App Store Connect request failed: HTTP {e.code} for {e.url.split('?')[0]}"
                + (f": {detail}" if detail else "")
            ) from None
        except (urllib.error.URLError, TimeoutError) as e:
            reason = getattr(e, "reason", e)
            raise AscError(f"App Store Connect unreachable: {reason}") from None

    def get_url(self, url: str) -> dict:
        # `links.next` comes from the response: never send the bearer token anywhere else.
        if not url.startswith(API):
            raise AscError(f"Refusing to send the App Store Connect token to {url.split('?')[0]}")
        return self._send(urllib.request.Request(url))

    def get(self, path: str, params: dict[str, str]) -> dict:
        return self.get_url(f"{API}{path}?{urllib.parse.urlencode(params)}")

    def post(self, path: str, body: dict) -> dict:
        request = urllib.request.Request(
            f"{API}{path}",
            data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        return self._send(request)

    def delete(self, path: str) -> None:
        request = urllib.request.Request(f"{API}{path}", method="DELETE")
        request.add_header("Authorization", f"Bearer {make_token(*self._creds)}")
        try:
            with urllib.request.urlopen(request, timeout=REQUEST_TIMEOUT):
                return
        except urllib.error.HTTPError as e:
            raise AscError(f"App Store Connect delete failed: HTTP {e.code}") from None
        except (urllib.error.URLError, TimeoutError) as e:
            raise AscError(f"App Store Connect unreachable: {getattr(e, 'reason', e)}") from None

    def pages(self, path: str, params: dict[str, str], limit: int = 50) -> Iterable[dict]:
        page = self.get(path, params)
        for _ in range(limit):
            yield page
            nxt = page.get("links", {}).get("next")
            if not nxt:
                return
            page = self.get_url(nxt)
        raise AscError(f"More than {limit} pages of {path}; refusing to guess")


# ---- Where the upload comes from ----


def check_source(
    allow_branch: bool, run: Callable[..., subprocess.CompletedProcess] = subprocess.run
) -> None:
    """Uploads come from a clean checkout of origin/main's history.

    The build number is the commit count, so a stale or divergent branch can reuse a number
    or ship code that never merged. ALLOW_BRANCH=1 lifts only the origin/main requirement; a
    dirty tree is always refused (the upload would not match any commit).
    """
    dirty = run(["git", "status", "--porcelain"], capture_output=True, text=True)
    if dirty.returncode != 0:
        raise AscError("Could not read the git status (is this a git checkout?)")
    if dirty.stdout.strip():
        raise AscError(
            "The working tree has uncommitted changes. An upload must match a commit: "
            "commit or discard them first."
        )
    if allow_branch:
        return
    fetch = run(["git", "fetch", "--quiet", "origin", "main"], capture_output=True)
    if fetch.returncode != 0:
        raise AscError("Could not `git fetch origin main`, so HEAD cannot be compared with it")
    ancestor = run(
        ["git", "merge-base", "--is-ancestor", "HEAD", "origin/main"], capture_output=True
    )
    if ancestor.returncode == 1:
        raise AscError(
            "HEAD is not on origin/main's history. TestFlight builds come from main: merge "
            "first, then check out an up-to-date main. (Rehearsing from a branch on purpose: "
            "ALLOW_BRANCH=1.)"
        )
    if ancestor.returncode != 0:
        raise AscError("Could not compare HEAD with origin/main (a full clone is needed)")


# ---- Commands ----


def ensure_bundle_id(api: Api, identifier: str, name: str, log: Callable[[str], None]) -> str:
    """Register `identifier` if missing. Returns its resource id."""
    found = find_bundle_id(
        api.get("bundleIds", {"filter[identifier]": identifier, "limit": "200"}), identifier
    )
    if found:
        log(f"Bundle id {identifier} is registered.")
        return found
    created = api.post("bundleIds", bundle_id_body(identifier, name))
    log(f"Registered bundle id {identifier} (name: {name}).")
    return created["data"]["id"]


def run_preflight(
    api: Api, bundle_id: str, name: str, version: str, build: str, log: Callable[[str], None]
) -> None:
    ensure_bundle_id(api, bundle_id, name, log)
    app = find_app(api.get("apps", {"filter[bundleId]": bundle_id, "limit": "10"}), bundle_id)
    log(f"App Store Connect app record found for {bundle_id}.")
    pages = api.pages(
        "builds",
        {"filter[app]": app, "filter[preReleaseVersion.version]": version, "limit": "200"},
    )
    highest = highest_build(builds_in(pages))
    log(f"Highest build App Store Connect has for {version}: {highest or 'none'}")
    log(f"This build: {build}")
    check_build_number(build, highest, version)
    log("App Store Connect preflight passed.")


def cmd_ensure_bundle_id(args: argparse.Namespace) -> int:
    ensure_bundle_id(Client(*credentials()), args.bundle_id, args.name, print)
    return 0


def cmd_preflight(args: argparse.Namespace) -> int:
    check_source(args.allow_branch)
    print(
        "Source check passed"
        + (
            " (ALLOW_BRANCH: branch history not checked)."
            if args.allow_branch
            else ": clean tree, HEAD is on origin/main."
        )
    )
    run_preflight(
        Client(*credentials()), args.bundle_id, args.name, args.version, args.build, print
    )
    return 0


def cmd_status(args: argparse.Namespace) -> int:
    if not 1 <= args.wait_minutes <= 60:
        raise AscError("--wait-minutes must be 1 to 60")
    client = Client(*credentials())
    app = find_app(
        client.get("apps", {"filter[bundleId]": args.bundle_id, "limit": "10"}), args.bundle_id
    )
    params = {
        "filter[app]": app,
        "filter[version]": args.build,
        "filter[preReleaseVersion.version]": args.version,
        "include": "preReleaseVersion",
    }
    print(f"Waiting up to {args.wait_minutes} min for {args.version} ({args.build}) to process.")
    state = poll(
        lambda: client.get("builds", params),
        args.version,
        args.build,
        attempts=args.wait_minutes * 60 // POLL_SECONDS,
        sleep=time.sleep,
        log=print,
    )
    if state:
        print(f"Build {args.version} ({args.build}) is VALID: TestFlight can offer it.")
        return 0
    print(
        f"Still processing after {args.wait_minutes} min. Check again later with "
        f"`make app-testflight-status BUILD={args.build}`. Do not re-upload just to check.",
        file=sys.stderr,
    )
    return args.pending_exit_code


# ---- Internal testers ----

GROUP_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9 _-]{0,49}")
EMAIL_RE = re.compile(r"[^@\s]+@[^@\s]+\.[^@\s]+")
# The least App Store Connect access that can still be an internal tester, on this app only.
TESTER_ROLES = ["CUSTOMER_SUPPORT"]


def mask_email(email: str) -> str:
    """Enough to recognise the address in output, not enough to collect it."""
    local, _, domain = email.partition("@")
    return f"{local[:1]}***@{domain}"


def group_in(payload: dict, name: str) -> str | None:
    """The id of the internal group with exactly this name, if any."""
    for g in payload.get("data", []):
        a = g.get("attributes", {})
        if a.get("name") == name:
            if not a.get("isInternalGroup"):
                raise AscError(f"Group {name!r} exists but is external; pick another name")
            return g["id"]
    return None


def group_body(app: str, name: str) -> dict:
    return {
        "data": {
            "type": "betaGroups",
            "attributes": {"name": name, "isInternalGroup": True, "hasAccessToAllBuilds": True},
            "relationships": {"app": {"data": {"type": "apps", "id": app}}},
        }
    }


def invitation_body(app: str, email: str, first: str, last: str) -> dict:
    return {
        "data": {
            "type": "userInvitations",
            "attributes": {
                "email": email,
                "firstName": first,
                "lastName": last,
                "roles": TESTER_ROLES,
                "allAppsVisible": False,
                "provisioningAllowed": False,
            },
            "relationships": {"visibleApps": {"data": [{"type": "apps", "id": app}]}},
        }
    }


def tester_body(group: str, email: str, first: str, last: str) -> dict:
    return {
        "data": {
            "type": "betaTesters",
            "attributes": {"email": email, "firstName": first, "lastName": last},
            "relationships": {"betaGroups": {"data": [{"type": "betaGroups", "id": group}]}},
        }
    }


def ensure_group(api: Api, app: str, name: str, log: Callable[[str], None]) -> str:
    found = group_in(api.get("betaGroups", {"filter[app]": app, "filter[name]": name}), name)
    if found:
        log(f"Internal group {name!r} exists.")
        return found
    created = api.post("betaGroups", group_body(app, name))["data"]["id"]
    log(f"Created internal group {name!r} (every build).")
    return created


def add_tester(
    api: Api, app: str, group: str, email: str, first: str, last: str, log: Callable[[str], None]
) -> str:
    """Invite to the team (this app only), or once accepted, add to the group.

    Returns "invited", "pending" or "added". An internal tester must be a team member, so the
    group step only works after the invitation is accepted: run the command again then.
    """
    who = mask_email(email)
    if not api.get("users", {"filter[username]": email}).get("data"):
        if api.get("userInvitations", {"filter[email]": email}).get("data"):
            log(f"{who} has not accepted the team invitation yet; run this again once they have.")
            return "pending"
        api.post("userInvitations", invitation_body(app, email, first, last))
        log(
            f"Invited {who} to the team: Customer Support, this app only. Once they accept the "
            "e-mail, run this again to add them to the group."
        )
        return "invited"
    testers = api.get("betaTesters", {"filter[email]": email, "filter[betaGroups]": group})
    if testers.get("data"):
        log(f"{who} is already in the group.")
        return "added"
    api.post("betaTesters", tester_body(group, email, first, last))
    log(f"Added {who} to the group: TestFlight will e-mail them.")
    return "added"


def cancel_invitation(api: Api, email: str, log: Callable[[str], None]) -> bool:
    """Withdraw a team invitation that has not been accepted. False if there is none."""
    who = mask_email(email)
    found = api.get("userInvitations", {"filter[email]": email}).get("data", [])
    if not found:
        log(f"No pending team invitation for {who}.")
        return False
    for inv in found:
        api.delete(f"userInvitations/{inv['id']}")
    log(f"Cancelled the team invitation for {who}.")
    return True


def cmd_tester(args: argparse.Namespace) -> int:
    if not GROUP_RE.fullmatch(args.group):
        raise AscError("Group name: letters, digits, spaces, - and _ (up to 50)")
    if args.email is not None and not EMAIL_RE.fullmatch(args.email):
        raise AscError("That is not an e-mail address")
    client = Client(*credentials())
    app = find_app(
        client.get("apps", {"filter[bundleId]": args.bundle_id, "limit": "10"}), args.bundle_id
    )
    group = ensure_group(client, app, args.group, print)
    if args.cancel:
        if args.email is None:
            raise AscError("CANCEL needs EMAIL")
        cancel_invitation(client, args.email, print)
        return 0
    if args.email is not None:
        if not args.first or not args.last:
            raise AscError("FIRST and LAST are required with EMAIL (App Store Connect asks)")
        add_tester(client, app, group, args.email, args.first, args.last, print)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("ensure-bundle-id", "preflight", "status"):
        p = sub.add_parser(name)
        p.add_argument("--bundle-id", required=True)
        if name != "status":
            p.add_argument("--name", required=True, help="bundle id name in the developer portal")
        if name != "ensure-bundle-id":
            p.add_argument("--version", required=True)
            p.add_argument("--build", required=True)
        if name == "preflight":
            p.add_argument(
                "--allow-branch",
                action="store_true",
                help="do not require HEAD on origin/main (a dirty tree is still refused)",
            )
        if name == "status":
            p.add_argument("--wait-minutes", type=int, default=20)
            # Still processing is not a failure Apple reported.
            p.add_argument("--pending-exit-code", type=int, default=2)
    t = sub.add_parser("tester", help="ensure an internal group; invite or add one tester")
    t.add_argument("--bundle-id", required=True)
    t.add_argument("--group", required=True)
    t.add_argument("--email")
    t.add_argument("--first")
    t.add_argument("--last")
    t.add_argument("--cancel", action="store_true", help="withdraw a pending team invitation")
    args = parser.parse_args(argv)
    commands = {
        "tester": cmd_tester,
        "ensure-bundle-id": cmd_ensure_bundle_id,
        "preflight": cmd_preflight,
        "status": cmd_status,
    }
    try:
        validate(args.bundle_id, getattr(args, "version", None), getattr(args, "build", None))
        if hasattr(args, "name") and not NAME_RE.match(args.name):
            raise AscError(f"Bundle id name must be letters, digits and spaces: {args.name!r}")
        return commands[args.command](args)
    except AscError as e:
        print(f"error: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
