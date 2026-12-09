"""Operator CLI for managing families, pairing codes and devices."""

import argparse
import json
import os
import sys
import urllib.parse
from decimal import Decimal

import boto3
import boto3.dynamodb.conditions
import segno

from mwp import repo
from mwp.auth import Auth
from mwp.localguard import loopback_endpoint_error
from mwp.wire import format_ms


def _auth() -> Auth:
    name = os.environ.get("MWP_TABLE", repo.TABLE_NAME)
    return Auth(boto3.resource("dynamodb").Table(name))


def _api_url() -> str | None:
    url = os.environ.get("MWP_API_URL", "").strip()
    if not url:
        print(
            "error: MWP_API_URL is not set. It is the sync API base URL embedded in the pairing "
            "QR (`terraform -chdir=infra/envs/prod output -raw api_url`, or `make infra-output`).",
            file=sys.stderr,
        )
        return None
    _warn_if_not_allowlisted(url)
    return url


def _warn_if_not_allowlisted(url: str) -> None:
    """The app pairs only with hosts in its MWP_ALLOWED_API_HOSTS (space-separated)."""
    allowed = os.environ.get("MWP_ALLOWED_API_HOSTS", "").split()
    host = urllib.parse.urlsplit(url).hostname or ""
    if allowed and host not in allowed:
        print(
            f"warning: the API host {host} is not in MWP_ALLOWED_API_HOSTS "
            f"({' '.join(allowed)}); an app built with that list will refuse this pairing link.",
            file=sys.stderr,
        )


def _print_pairing(auth: Auth, family_id: str, api_url: str, *, as_json: bool = False) -> None:
    code, expires = auth.create_pairing_code(family_id)
    url = f"mwp://pair?code={code}&api={urllib.parse.quote(api_url, safe='')}"
    if as_json:
        print(
            json.dumps(
                {"familyId": family_id, "code": code, "expiresAt": format_ms(expires), "url": url}
            )
        )
        return
    print(f"Pairing code: {code}")
    print(f"Expires:      {format_ms(expires)}")
    print(f"Pairing URL:  {url}")
    segno.make(url).terminal(compact=True)


def _cmd_family_create(args: argparse.Namespace) -> int:
    api_url = _api_url()
    if api_url is None:
        return 2
    auth = _auth()
    family_id = auth.create_family()
    if not args.json:
        print(f"Family ID:    {family_id}")
        print("Save the Family ID: it is needed for more codes (`make family-pair-code`).")
    _print_pairing(auth, family_id, api_url, as_json=args.json)
    return 0


def _family_missing(auth: Auth, family_id: str) -> bool:
    if auth.family_exists(family_id):
        return False
    print(f"error: family {family_id} not found", file=sys.stderr)
    return True


def _cmd_pair_code(args: argparse.Namespace) -> int:
    api_url = _api_url()
    if api_url is None:
        return 2
    auth = _auth()
    if _family_missing(auth, args.family):
        return 1
    _print_pairing(auth, args.family, api_url, as_json=args.json)
    return 0


def _cmd_families(args: argparse.Namespace) -> int:
    rows = [
        [f["familyId"], format_ms(f["createdAt"]), str(f["devices"])]
        for f in _auth().list_families()
    ]
    if not rows:
        print("no families")
        return 0
    _print_table(("familyId", "createdAt", "devices"), rows)
    return 0


def _print_table(cols: tuple[str, ...], rows: list[list[str]]) -> None:
    widths = [max(len(c), *(len(r[i]) for r in rows)) for i, c in enumerate(cols)]
    for line in [list(cols), *rows]:
        print("  ".join(v.ljust(w) for v, w in zip(line, widths, strict=True)).rstrip())


def _cmd_devices(args: argparse.Namespace) -> int:
    auth = _auth()
    if _family_missing(auth, args.family):
        return 1
    cols = ("deviceId", "name", "createdAt", "revoked")
    rows = [[str(d[c]) for c in cols] for d in auth.list_devices(args.family)]
    if not rows:
        print("no devices")
        return 0
    _print_table(cols, rows)
    return 0


_SECRET_ATTRS = {"tokenHash", "token"}


def _cmd_dump(args: argparse.Namespace) -> int:
    """Print a family's DynamoDB items as JSON, minus credential material (local debugging)."""
    auth = _auth()
    if _family_missing(auth, args.family):
        return 1
    table = boto3.resource("dynamodb").Table(os.environ.get("MWP_TABLE", repo.TABLE_NAME))
    key = boto3.dynamodb.conditions.Key
    items: list[dict[str, object]] = []
    kwargs: dict[str, object] = {
        "KeyConditionExpression": key("pk").eq(f"FAMILY#{args.family}"),
        "ConsistentRead": True,
    }
    while True:
        page = table.query(**kwargs)
        # TOKEN# items live under their own pk, so this family query never returns them.
        items += [{k: v for k, v in i.items() if k not in _SECRET_ATTRS} for i in page["Items"]]
        if "LastEvaluatedKey" not in page:
            break
        kwargs["ExclusiveStartKey"] = page["LastEvaluatedKey"]
    print(json.dumps(items, indent=2, sort_keys=True, default=_json_default))
    return 0


def _json_default(o: object) -> object:
    if isinstance(o, Decimal):
        return int(o) if o == o.to_integral_value() else float(o)
    raise TypeError(f"cannot serialise {type(o).__name__}")


def _cmd_revoke(args: argparse.Namespace) -> int:
    auth = _auth()
    if args.device not in {d["deviceId"] for d in auth.list_devices(args.family)}:
        print(f"error: device {args.device} not found in family {args.family}", file=sys.stderr)
        return 1
    auth.revoke(args.family, args.device)
    print(f"Revoked {args.device}")
    return 0


def _parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="mwp-admin", description=__doc__)
    sub = p.add_subparsers(dest="command", required=True)
    fc = sub.add_parser("family-create", help="create a family and a pairing code")
    fc.add_argument("--json", action="store_true", help="print one JSON object (for scripts)")
    fc.set_defaults(func=_cmd_family_create)
    sub.add_parser(
        "families", help="list family ids with creation time and device counts"
    ).set_defaults(func=_cmd_families)
    pc = sub.add_parser("pair-code", help="issue a new pairing code")
    pc.add_argument("--family", required=True)
    pc.add_argument("--json", action="store_true", help="print one JSON object (for scripts)")
    pc.set_defaults(func=_cmd_pair_code)
    dv = sub.add_parser("devices", help="list a family's devices")
    dv.add_argument("--family", required=True)
    dv.set_defaults(func=_cmd_devices)
    dp = sub.add_parser("dump", help="print a family's items as JSON (no credentials)")
    dp.add_argument("--family", required=True)
    dp.set_defaults(func=_cmd_dump)
    rv = sub.add_parser("revoke", help="revoke a device")
    rv.add_argument("--family", required=True)
    rv.add_argument("--device", required=True)
    rv.set_defaults(func=_cmd_revoke)
    return p


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    # The local harness's targets set MWP_LOCAL=1: never let them reach real AWS.
    if os.environ.get("MWP_LOCAL") == "1" and (err := loopback_endpoint_error(os.environ)):
        print(f"refusing to run against the local harness: {err}", file=sys.stderr)
        return 2
    return args.func(args)


def run() -> None:
    raise SystemExit(main())
