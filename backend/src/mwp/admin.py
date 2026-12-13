"""Operator CLI for managing families, pairing codes and devices."""

import argparse
import json
import os
import sys
import time
import urllib.parse
from collections.abc import Callable
from decimal import Decimal
from typing import Any

import boto3
import boto3.dynamodb.conditions
import segno
from botocore.exceptions import BotoCoreError, ClientError

from mwp import edgekeys, edgeprobe, keyadmin, repo
from mwp.audiokeys import FamilyKeys, KeyBusyError, KeyDisabledError, NoKeyError
from mwp.auth import Auth, now_ms
from mwp.edgekeys import EdgeKeyError, EdgeKeys, LocalEdgeKeys, error_summary
from mwp.keyadmin import KeyAdminError, Services
from mwp.localguard import loopback_endpoint_error
from mwp.wire import format_ms


def _table() -> Any:
    return boto3.resource("dynamodb").Table(os.environ.get("MWP_TABLE", repo.TABLE_NAME))


def _auth() -> Auth:
    return Auth(_table())


def _local() -> bool:
    return os.environ.get("MWP_LOCAL") == "1"


def _edge_keys() -> EdgeKeys:
    """The KVS writer: the real store, or a no-op under the local harness."""
    return LocalEdgeKeys() if _local() else edgekeys.KvsEdgeKeys.connect()


def _probe() -> Callable[[str], int] | None:
    """HEAD the real CDN with a key, or None under the local harness. Built before any write."""
    return edgeprobe.make_probe()


def _services(*, with_probe: bool = False) -> Services:
    table = _table()
    return Services(
        table=table,
        keys=FamilyKeys(table, legacy=None),
        edge=_edge_keys(),
        probe=_probe() if with_probe else None,
        now=now_ms,
        sleep=lambda s: time.sleep(s),
        say=lambda msg: print(msg, file=sys.stderr),  # stdout stays clean for --json
    )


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
    family_id = keyadmin.create_family(_services(with_probe=True), auth)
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


def _no_live_key(family_id: str) -> bool:
    """A code for a family that cannot be served a key (created keyed and never issued, off-design,
    or disabled) would only fail at redeem: refuse it here with the way out."""
    try:
        FamilyKeys(_table(), legacy=None).current(family_id)
    except KeyBusyError:
        print(
            f"error: family {family_id} has no live key yet; finish it with "
            f"`make family-audio-key FAMILY={family_id} RESUME=1` (see family-audio-status)",
            file=sys.stderr,
        )
        return True
    except KeyDisabledError:
        print(f"error: family {family_id} is disabled", file=sys.stderr)
        return True
    except NoKeyError:
        pass  # the shared-key family: served the shared key, nothing to wait for
    return False


def _cmd_pair_code(args: argparse.Namespace) -> int:
    api_url = _api_url()
    if api_url is None:
        return 2
    auth = _auth()
    if _family_missing(auth, args.family) or _no_live_key(args.family):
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


_SECRET_ATTRS = {"tokenHash", "token", "audioKey", "pendingKey"}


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
    if isinstance(o, set):  # a DynamoDB string set (AUDIOKEY liveKeyIds)
        return sorted(o)
    raise TypeError(f"cannot serialise {type(o).__name__}")


def _cmd_revoke(args: argparse.Namespace) -> int:
    auth = _auth()
    if args.device not in {d["deviceId"] for d in auth.list_devices(args.family)}:
        print(f"error: device {args.device} not found in family {args.family}", file=sys.stderr)
        return 1
    auth.revoke(args.family, args.device)
    print(f"Revoked {args.device}")
    return 0


def _cmd_audio_key(args: argparse.Namespace) -> int:
    if args.abort:
        keyadmin.abort(_services(), args.family)
        return 0
    svc = _services(with_probe=True)
    if args.resume:
        keyadmin.resume(svc, args.family, settle=args.settle)
    else:
        keyadmin.issue(svc, args.family, settle=args.settle)
    print(f"Key issued for family {args.family}")
    return 0


def _cmd_audio_status(args: argparse.Namespace) -> int:
    report = keyadmin.status(_services(), args.family)
    if not report.families:
        print("no families")
    else:
        _print_table(
            ("familyId", "state", "issue", "liveKeys", "devices"),
            [
                [
                    f.family_id,
                    f.state,
                    "in progress" if f.issue_in_progress else "-",
                    str(f.live_ids),
                    str(len(f.devices)),
                ]
                for f in report.families
            ],
        )
    device_rows = [
        [f.family_id, d.device_id, d.has, format_ms(d.last_seen_at) if d.last_seen_at else "-"]
        for f in report.families
        for d in f.devices
    ]
    if device_rows:
        print()
        _print_table(("familyId", "deviceId", "has", "lastSeenAt"), device_rows)
    print()
    _print_reconcile(report.reconcile)
    print(
        "ok"
        if report.ok
        else "NOT OK: a device lacks its family's current key, or reconcile found something"
    )
    return 0 if report.ok else 1


def _print_reconcile(r: keyadmin.ReconcileReport | None) -> None:
    if r is None:
        print("reconcile: skipped (the local harness has no key-value store)")
        return
    print(
        f"reconcile: orphans {r.orphans}, foreign {r.foreign}, stale {r.stale}, "
        f"missing {len(r.missing_families)}, issues pending {len(r.pending_families)}"
    )
    for label, families in (
        ("families with a stale tracked id", r.stale_families),
        ("families with a key id absent from the KVS", r.missing_families),
        ("families with an issue in progress", r.pending_families),
    ):
        if families:
            print(f"  {label}: " + ", ".join(families))
    if r.foreign:
        print("  foreign `k-` names are never deleted by this tool: inspect the store by hand")


def _cmd_audio_reconcile(args: argparse.Namespace) -> int:
    svc = _services()
    if not svc.edge.reconcilable:
        _print_reconcile(None)
        return 0
    r = keyadmin.reconcile(svc, delete_orphans=args.delete_orphans, clean_stale=args.clean_stale)
    _print_reconcile(r)
    if args.delete_orphans or args.clean_stale:
        print(
            f"deleted {r.deleted} orphan name(s); cleaned {r.stale_cleaned} stale id(s); "
            f"{r.failed} failed"
        )
        print("after:")
        r = keyadmin.reconcile(svc)  # the exit status is what is left, not what was found
        _print_reconcile(r)
    return 0 if r.clean else 1


def _cmd_audio_retire_previous(args: argparse.Namespace) -> int:
    keyadmin.retire_previous(_services(), args.family)
    return 0


def _non_negative_seconds(text: str) -> float:
    try:
        value = float(text)
    except ValueError:
        raise argparse.ArgumentTypeError(f"not a number: {text!r}") from None
    if not value >= 0:  # also rejects nan
        raise argparse.ArgumentTypeError("must be zero or more")
    return value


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
    ak = sub.add_parser(
        "audio-key", help="issue or rotate a family's audio key (the only KVS writer)"
    )
    ak.add_argument("--family", required=True)
    mode = ak.add_mutually_exclusive_group()
    mode.add_argument("--resume", action="store_true", help="finish an interrupted issue")
    mode.add_argument("--abort", action="store_true", help="undo an interrupted issue")
    ak.add_argument(
        "--settle",
        type=_non_negative_seconds,
        default=keyadmin.DEFAULT_SETTLE_S,
        help="seconds to wait for other edges when the family has devices (default: %(default)s)",
    )
    ak.set_defaults(func=_cmd_audio_key)
    st = sub.add_parser(
        "audio-status", help="which key each device has, then reconcile; non-zero if not clean"
    )
    st.add_argument("--family")
    st.set_defaults(func=_cmd_audio_status)
    rc = sub.add_parser("audio-reconcile", help="compare the KVS with what families record")
    rc.add_argument("--delete-orphans", action="store_true", help="delete unrecorded hashed names")
    rc.add_argument(
        "--clean-stale", action="store_true", help="delete and forget ids nothing refers to"
    )
    rc.set_defaults(func=_cmd_audio_reconcile)
    rp = sub.add_parser(
        "audio-retire-previous", help="delete a family's previous key once every device has moved"
    )
    rp.add_argument("--family", required=True)
    rp.set_defaults(func=_cmd_audio_retire_previous)
    return p


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    # The local harness's targets set MWP_LOCAL=1: never let them reach real AWS.
    if os.environ.get("MWP_LOCAL") == "1" and (err := loopback_endpoint_error(os.environ)):
        print(f"refusing to run against the local harness: {err}", file=sys.stderr)
        return 2
    try:
        return int(args.func(args))
    except (KeyAdminError, EdgeKeyError) as e:  # messages carry no key, id, host or ARN
        print(f"error: {e}", file=sys.stderr)
        return 1
    except (ClientError, BotoCoreError, ValueError, LookupError) as e:
        # Class and AWS error code only: the message can hold an account id or a role ARN.
        print(f"error: {error_summary(e)}", file=sys.stderr)
        return 1


def run() -> None:
    raise SystemExit(main())
