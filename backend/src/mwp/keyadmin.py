"""Operator workflows for per-family audio keys: issue, resume, abort, retire, status, reconcile.

Order matters, because the KVS and DynamoDB cannot be written together:

  1. record the intent in DynamoDB (`pendingKey`, and its id in `liveKeyIds`), so a crash after
     the KVS put never leaves an untracked name
  2. KVS put, then re-read: if the id is no longer pending, delete the name again
  3. poll the edge until it serves the new key, then wait for the other edges
  4. promote in DynamoDB (the only step that changes what the family is served)

Nothing here prints or logs a key, a key id, a KVS name or a URL: output is family ids, device ids,
counts and statuses. Failures are reported by exception class.
"""

from __future__ import annotations

import time
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Any

from boto3.dynamodb.conditions import Attr, Key
from botocore.exceptions import BotoCoreError, ClientError

from mwp.audiokeys import (
    DeviceMarkers,
    FamilyKeys,
    IssueRefusedError,
    KeyBusyError,
    KeyDisabledError,
    KeyStateChangedError,
    NoKeyError,
    has_key,
    kvs_name,
    new_key,
)
from mwp.auth import Auth
from mwp.edgekeys import EdgeKeyError, EdgeKeys, error_summary, is_family_name

POLL_TIMEOUT_S = 600  # design: poll the nearest edge for up to 10 minutes
POLL_INTERVAL_S = 3.0
DEFAULT_SETTLE_S = 60.0

_REFUSALS = {
    "pending": "a key is already being issued for this family: finish it with RESUME=1 or "
    "undo it with ABORT=1",
    "previous": "the family still has a previous key: run family-audio-retire-previous once "
    "every device has the current key, then rotate",
    "disabled": "the family is disabled",
    "conflict": "the family's key record changed while issuing: run family-audio-status and retry",
}


class KeyAdminError(Exception):
    """A refusal or failure to report to the operator. Never carries a key, id or URL."""


class CreateIncompleteError(KeyAdminError):
    """The family exists but its first key is not live: nothing was handed out."""

    def __init__(self, family_id: str, reason: str) -> None:
        super().__init__(
            f"family {family_id} was created but its key is not live yet ({reason}); finish with "
            f"`make family-audio-key FAMILY={family_id} RESUME=1`, or undo with ABORT=1"
        )
        self.family_id = family_id


@dataclass
class Services:
    """Everything the workflows touch, injectable for tests. `probe(key)` returns the HTTP status
    of a HEAD on the CDN with that key (or raises); None means there is no edge to wait for."""

    table: Any
    keys: FamilyKeys
    edge: EdgeKeys
    probe: Callable[[str], int] | None
    now: Callable[[], int]
    sleep: Callable[[float], None] = time.sleep
    say: Callable[[str], None] = print


# DynamoDB reads ------------------------------------------------------------------------------


def _family_exists(svc: Services, family_id: str) -> bool:
    resp = svc.table.get_item(Key={"pk": f"FAMILY#{family_id}", "sk": "META"}, ConsistentRead=True)
    return "Item" in resp


def _require_family(svc: Services, family_id: str) -> None:
    if not _family_exists(svc, family_id):
        raise KeyAdminError(f"family {family_id} not found")


def _devices(svc: Services, family_id: str) -> list[dict[str, Any]]:
    """The family's non-revoked DEVICE items (a handful: one query is enough)."""
    resp = svc.table.query(
        KeyConditionExpression=Key("pk").eq(f"FAMILY#{family_id}")
        & Key("sk").begins_with("DEVICE#"),
        ConsistentRead=True,
    )
    return [i for i in resp["Items"] if not i.get("revoked")]


def _device_id(device: dict[str, Any]) -> str:
    return str(device["sk"]).removeprefix("DEVICE#")


def _markers(device: dict[str, Any]) -> DeviceMarkers:
    return DeviceMarkers(
        audio_key_id=str(device["audioKeyId"]) if "audioKeyId" in device else None,
        audio_key_at=int(device["audioKeyAt"]) if "audioKeyAt" in device else None,
        last_seen_at=int(device["lastSeenAt"]) if "lastSeenAt" in device else None,
    )


def _scan(svc: Services, condition: Any) -> list[dict[str, Any]]:
    """A strongly consistent scan with a filter, followed to the end."""
    kwargs: dict[str, Any] = {"FilterExpression": condition, "ConsistentRead": True}
    items: list[dict[str, Any]] = []
    while True:
        page = svc.table.scan(**kwargs)
        items += page["Items"]
        if "LastEvaluatedKey" not in page:
            return items
        kwargs["ExclusiveStartKey"] = page["LastEvaluatedKey"]


# issue, resume, abort ------------------------------------------------------------------------


def issue(svc: Services, family_id: str, *, settle: float = DEFAULT_SETTLE_S) -> str:
    """Issue a key for a family (its first, or a rotation). Returns the key id."""
    _require_family(svc, family_id)
    key = new_key()
    try:
        kid = svc.keys.begin_issue(family_id, key, svc.now())
    except IssueRefusedError as e:
        raise KeyAdminError(_REFUSALS[e.reason]) from None
    _finish(svc, family_id, key, kid, settle)
    return kid


def resume(svc: Services, family_id: str, *, settle: float = DEFAULT_SETTLE_S) -> str:
    """Continue an interrupted issue from the KVS put (every step is idempotent)."""
    _require_family(svc, family_id)
    item = svc.keys.item(family_id)
    if "pendingKeyId" not in item or not item.get("pendingKey"):
        raise KeyAdminError("nothing to resume: no key is being issued for this family")
    kid = str(item["pendingKeyId"])
    _finish(svc, family_id, str(item["pendingKey"]), kid, settle)
    return kid


def _finish(svc: Services, family_id: str, key: str, kid: str, settle: float) -> None:
    svc.edge.put(kvs_name(kid))
    state = svc.keys.item(family_id)
    if state.get("pendingKeyId") != kid:
        if state.get("keyId") == kid:
            return  # another run of this issue already promoted it: the name is the live key's
        _discard(svc, family_id, kid)
        raise KeyAdminError("the issue was aborted or the family disabled meanwhile; undone")
    _wait_for_edge(svc, key)
    if svc.probe is not None and _devices(svc, family_id):
        svc.say(f"waiting {settle:g}s for the other edges")
        svc.sleep(settle)
    try:
        svc.keys.promote(family_id, kid, svc.now())
    except KeyStateChangedError:
        if svc.keys.item(family_id).get("keyId") == kid:
            return  # promoted by another run meanwhile
        _discard(svc, family_id, kid)
        raise KeyAdminError(
            "the issue was aborted or the family disabled before the promote; undone"
        ) from None
    svc.say("key issued: devices pick it up on their next sync")


def _discard(svc: Services, family_id: str, kid: str) -> None:
    """Delete our own KVS name, then stop tracking it. A failed delete leaves it tracked."""
    svc.edge.delete(kvs_name(kid))
    svc.keys.forget(family_id, kid)


def _wait_for_edge(svc: Services, key: str) -> None:
    """HEAD the new key on our nearest edge until it answers 200. The URL (and with it the key)
    never appears in output: a failure is reported by exception class only."""
    if svc.probe is None:
        svc.say("local harness: no edge to wait for")
        return
    started = svc.now()
    last = "no answer yet"
    while True:
        try:
            status = svc.probe(key)
        except Exception as e:  # noqa: BLE001 - the message can hold the URL; keep the class only
            status, last = 0, type(e).__name__
        else:
            last = f"status {status}"
        if status == 200:
            svc.say(f"the edge serves the new key after {(svc.now() - started) // 1000}s")
            return
        if (svc.now() - started) / 1000 >= POLL_TIMEOUT_S:
            raise KeyAdminError(
                f"the edge did not serve the new key within 10 minutes (last: {last}); "
                "finish with RESUME=1 or undo with ABORT=1"
            )
        svc.sleep(POLL_INTERVAL_S)


def abort(svc: Services, family_id: str) -> None:
    """Undo an issue in progress: the family keeps being served exactly what it was.

    DynamoDB first: the claim removes the pending key, so no run can promote it from then on. Only
    then is the KVS name deleted, and only after that is the id forgotten. A stop in between leaves
    a tracked dead id (reconcile: stale), never a promoted key without its name. Never run this
    while another issue or RESUME for the family may still be alive."""
    _require_family(svc, family_id)
    item = svc.keys.item(family_id)
    if "pendingKeyId" not in item:
        raise KeyAdminError("no issue in progress for this family")
    kid = str(item["pendingKeyId"])
    try:
        svc.keys.claim_pending(family_id, kid)
    except KeyStateChangedError:
        if svc.keys.item(family_id).get("keyId") == kid:
            raise KeyAdminError("the issue was promoted before it could be aborted") from None
        raise KeyAdminError("the issue already finished or was aborted") from None
    try:
        svc.edge.delete(kvs_name(kid))
    except (EdgeKeyError, ClientError, BotoCoreError) as e:
        # The claim already succeeded: the issue is aborted and the family is served as before; only
        # the name is left (tracked as stale). Class and code only, as everywhere.
        detail = str(e) if isinstance(e, EdgeKeyError) else error_summary(e)  # no message
        raise KeyAdminError(
            f"the issue is aborted, but its key name was not removed ({detail}): "
            "run `make family-audio-reconcile CLEAN_STALE=1`"
        ) from None
    svc.keys.finish_abort(family_id, kid)
    svc.say("issue aborted")


def create_family(svc: Services, auth: Auth) -> str:
    """A new family with its own key, live before anything (a pairing code) is handed out."""
    family_id = auth.create_family(keyed=True)
    svc.say(f"created family {family_id}")  # printed before anything that can fail
    try:
        issue(svc, family_id, settle=0)
    except (KeyAdminError, EdgeKeyError) as e:
        raise CreateIncompleteError(family_id, str(e)) from None
    except (ClientError, BotoCoreError) as e:
        raise CreateIncompleteError(family_id, type(e).__name__) from None
    return family_id


# retire-previous -----------------------------------------------------------------------------


def retire_previous(svc: Services, family_id: str) -> None:
    """Delete the previous key's KVS name once every device has the current key."""
    _require_family(svc, family_id)
    item = svc.keys.item(family_id)
    previous = item.get("previousKeyId")
    if previous is None:
        raise KeyAdminError(
            "no previous key to retire (a family's earlier shared key is retired only when the "
            "shared key itself is retired)"
        )
    current = str(item["keyId"])
    behind = [_device_id(d) for d in _devices(svc, family_id) if not has_key(_markers(d), current)]
    if behind:
        raise KeyAdminError(
            f"{len(behind)} device(s) have not synced since receiving the current key: "
            + ", ".join(sorted(behind))
        )
    svc.edge.delete(kvs_name(str(previous)))
    try:
        svc.keys.retire_previous(family_id, str(previous), svc.now())
    except KeyStateChangedError:
        raise KeyAdminError("the previous key changed meanwhile: run family-audio-status") from None
    svc.say("previous key retired")


# status and reconcile ------------------------------------------------------------------------


@dataclass(frozen=True)
class DeviceStatus:
    device_id: str
    has: str  # current | previous | legacy | none
    last_seen_at: int | None


@dataclass(frozen=True)
class FamilyStatus:
    family_id: str
    state: str  # keyed | legacy | awaiting-key | disabled
    issue_in_progress: bool
    live_ids: int
    devices: list[DeviceStatus]


@dataclass(frozen=True)
class ReconcileReport:
    """Counts and family ids only: never a key id or a KVS name.

    orphans: `k-<hash>` names no family records. foreign: `k-` names that are not a hash; they are
    never touched. stale: ids a family tracks that nothing refers to (a dead abort or discard).
    missing_families: families tracking a current, previous or pending id the KVS lacks."""

    orphans: int = 0
    foreign: int = 0
    stale: int = 0
    stale_families: list[str] = field(default_factory=list)
    missing_families: list[str] = field(default_factory=list)
    pending_families: list[str] = field(default_factory=list)
    deleted: int = 0
    stale_cleaned: int = 0
    failed: int = 0

    @property
    def clean(self) -> bool:
        return not (
            self.orphans
            or self.foreign
            or self.stale
            or self.missing_families
            or self.pending_families
        )


@dataclass(frozen=True)
class StatusReport:
    families: list[FamilyStatus]
    reconcile: ReconcileReport | None

    @property
    def ok(self) -> bool:
        """Every device of a keyed family has its family's current key, no issue is pending, no
        family is stuck without a key, and reconcile is clean. A family still on the shared key is
        reported, not failed: it is simply not migrated."""
        behind = any(
            d.has != "current" for f in self.families if f.state == "keyed" for d in f.devices
        )
        stuck = any(
            f.issue_in_progress or f.state in ("busy", "awaiting-key") for f in self.families
        )
        return not behind and not stuck and (self.reconcile is None or self.reconcile.clean)


def _state(svc: Services, family_id: str, item: dict[str, Any]) -> str:
    """The label for what `current()` would do, so status never disagrees with the Lambda."""
    try:
        key = svc.keys.current(family_id)
    except KeyDisabledError:
        return "disabled"
    except NoKeyError:
        return "legacy"  # no shared key configured here, and none needed to say so
    except KeyBusyError:
        created_keyed = item.get("keyedAtCreation") is True
        plain = "state" not in item and "keyId" not in item
        return "awaiting-key" if created_keyed and plain else "busy"
    return "legacy" if key.legacy else "keyed"


def _has(markers: DeviceMarkers, item: dict[str, Any]) -> str:
    sent = markers.audio_key_id
    if sent is None or not has_key(markers, sent):
        return "none"  # nothing sent, or sent and not seen again
    if sent == item.get("keyId"):
        return "current"
    if sent == item.get("previousKeyId"):
        return "previous"
    return "legacy"  # any other key a device was sent is the shared one (or an older retired key)


def _family_status(svc: Services, family_id: str) -> FamilyStatus:
    item = svc.keys.item(family_id)
    devices = [
        DeviceStatus(_device_id(d), _has(_markers(d), item), _markers(d).last_seen_at)
        for d in sorted(_devices(svc, family_id), key=_device_id)
    ]
    return FamilyStatus(
        family_id=family_id,
        state=_state(svc, family_id, item),
        issue_in_progress="pendingKeyId" in item,
        live_ids=len(item.get("liveKeyIds", ())),
        devices=devices,
    )


def status(svc: Services, family_id: str | None) -> StatusReport:
    if family_id is not None:
        _require_family(svc, family_id)
        ids = [family_id]
    else:
        metas = _scan(svc, Attr("sk").eq("META") & Attr("pk").begins_with("FAMILY#"))
        ids = [str(m["pk"]).removeprefix("FAMILY#") for m in sorted(metas, key=_created)]
    families = [_family_status(svc, f) for f in ids]
    return StatusReport(families, reconcile(svc) if svc.edge.reconcilable else None)


def _created(meta: dict[str, Any]) -> tuple[int, str]:
    return int(meta.get("createdAt", 0)), str(meta["pk"])


def reconcile(
    svc: Services, *, delete_orphans: bool = False, clean_stale: bool = False
) -> ReconcileReport:
    """Compare the KVS with what families record. KVS names are read FIRST and the strongly
    consistent scan of `liveKeyIds` SECOND: a name present at the first read was put after its id
    was recorded, so the later scan must see that id. The reverse order could call a fresh issue
    an orphan. The report is of what was found; the counts of deletions say what was done."""
    names = svc.edge.names()
    items = _scan(svc, Attr("sk").eq("AUDIOKEY"))
    recorded: dict[str, str] = {}  # key id -> family id
    referenced: dict[str, str] = {}  # current, previous or pending ids -> family id
    pending: list[str] = []
    for item in items:
        fid = str(item["pk"]).removeprefix("FAMILY#")
        for kid in item.get("liveKeyIds", ()):
            recorded[str(kid)] = fid
        for attr in ("keyId", "previousKeyId", "pendingKeyId"):
            if item.get(attr):
                referenced[str(item[attr])] = fid
        if "pendingKeyId" in item:
            pending.append(fid)
    family_names = {n for n in names if is_family_name(n)}
    foreign = len(names) - len(family_names)
    orphans = {n for n in family_names if n.removeprefix("k-") not in recorded}
    stale = sorted((fid, kid) for kid, fid in recorded.items() if kid not in referenced)
    missing = sorted(
        {fid for kid, fid in recorded.items() if kid in referenced and kvs_name(kid) not in names}
    )
    deleted = cleaned = failed = 0
    if delete_orphans or clean_stale:
        if pending:
            raise KeyAdminError(
                f"refusing to delete while {len(pending)} family(ies) have a key pending: "
                "finish or abort those first"
            )
        if delete_orphans:
            deleted, bad = delete_orphan_names(svc, orphans)
            failed += bad
        if clean_stale:
            cleaned, bad = clean_stale_ids(svc, stale)
            failed += bad
    return ReconcileReport(
        orphans=len(orphans),
        foreign=foreign,
        stale=len(stale),
        stale_families=sorted({fid for fid, _ in stale}),
        missing_families=missing,
        pending_families=sorted(pending),
        deleted=deleted,
        stale_cleaned=cleaned,
        failed=failed,
    )


def delete_orphan_names(svc: Services, names: set[str]) -> tuple[int, int]:
    """Delete KVS names that no family records: (deleted, failed). Before each delete a strongly
    consistent scan confirms that still holds; a name recorded since the report is skipped. A
    failed delete is counted and the rest go on. Only hashed family names are ever deleted."""
    deleted = failed = 0
    for name in sorted(n for n in names if is_family_name(n)):
        if _scan(svc, Attr("liveKeyIds").contains(name.removeprefix("k-"))):
            continue
        try:
            svc.edge.delete(name)
        except EdgeKeyError:
            failed += 1
        else:
            deleted += 1
    return deleted, failed


def clean_stale_ids(svc: Services, stale: list[tuple[str, str]]) -> tuple[int, int]:
    """Delete the KVS name of each stale (family, id), then forget the id: (cleaned, failed). Each
    is re-checked with a strongly consistent read first: an id that is now current, previous or
    pending is never touched. A failed delete leaves the id tracked."""
    cleaned = failed = 0
    for fid, kid in stale:
        item = svc.keys.item(fid)
        if kid not in item.get("liveKeyIds", ()) or kid in (
            item.get("keyId"),
            item.get("previousKeyId"),
            item.get("pendingKeyId"),
        ):
            continue
        try:
            svc.edge.delete(kvs_name(kid))
        except EdgeKeyError:
            failed += 1
            continue
        svc.keys.forget(fid, kid)
        cleaned += 1
    return cleaned, failed


__all__ = [
    "CreateIncompleteError",
    "KeyAdminError",
    "ReconcileReport",
    "Services",
    "StatusReport",
    "abort",
    "clean_stale_ids",
    "create_family",
    "delete_orphan_names",
    "issue",
    "reconcile",
    "resume",
    "retire_previous",
    "status",
]
