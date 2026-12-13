import logging
from typing import Any

import pytest

from mwp import keyadmin
from mwp.audiokeys import FamilyKeys, key_id, kvs_name
from mwp.auth import Auth
from mwp.edgekeys import EdgeKeyError, FakeEdgeKeys
from mwp.keyadmin import KeyAdminError, Services

LEGACY = "legacy-key-0123456789abcdef"
NOW = 1_700_000_000_000
SETTLE = 60.0


class Env:
    """Services with a fake KVS, a scripted edge probe and a clock that sleeping advances."""

    def __init__(self, table: Any) -> None:
        self.table = table
        self.edge = FakeEdgeKeys()
        self.keys = FamilyKeys(table, lambda: LEGACY)
        self.ms = NOW
        self.sleeps: list[float] = []
        self.said: list[str] = []
        self.probed: list[str] = []
        self.statuses: list[int] = []  # popped per probe; 200 once empty
        self.on_probe: Any = None
        self.probe_error: Exception | None = None
        self.svc = Services(
            table=table,
            keys=self.keys,
            edge=self.edge,
            probe=self._probe,
            now=lambda: self.ms,
            sleep=self._sleep,
            say=self.said.append,
        )

    def _probe(self, key: str) -> int:
        self.probed.append(key)
        if self.on_probe:
            self.on_probe()
        if self.probe_error:
            raise self.probe_error
        return self.statuses.pop(0) if self.statuses else 200

    def _sleep(self, s: float) -> None:
        self.sleeps.append(s)
        self.ms += int(s * 1000)

    def item(self, fid: str) -> dict[str, Any]:
        return self.keys.item(fid)

    def issue(self, fid: str, settle: float = SETTLE) -> str:
        return keyadmin.issue(self.svc, fid, settle=settle)

    def served(self, fid: str) -> str:
        return self.keys.current(fid).key


@pytest.fixture
def env(table: Any) -> Env:
    return Env(table)


@pytest.fixture
def fid(table: Any) -> str:
    return Auth(table).create_family()  # the existing family: no AUDIOKEY item, served LEGACY


def add_device(table: Any, fid: str, did: str, *, revoked: bool = False, **markers: Any) -> None:
    table.put_item(
        Item={
            "pk": f"FAMILY#{fid}",
            "sk": f"DEVICE#{did}",
            "name": "x",
            "revoked": revoked,
            "createdAt": 1,
            **markers,
        }
    )


def put_audiokey(table: Any, fid: str, **attrs: Any) -> None:
    table.put_item(Item={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY", **attrs})


def active(key: str, **extra: Any) -> dict[str, Any]:
    return {"state": "active", "audioKey": key, "keyId": key_id(key), **extra}


def snap(env: Env, fid: str) -> dict[str, Any]:
    item = env.item(fid)
    return {
        "pending": item.get("pendingKeyId"),
        "live": set(item.get("liveKeyIds", set())),
        "state": item.get("state"),
        "served": env.served(fid),
        "names": env.edge.names(),
    }


# issue: order and what the family is served -------------------------------------------------------


def test_issue_order_is_record_then_kvs_put_then_poll_then_promote(env: Env, fid: str) -> None:
    events: list[tuple[str, dict[str, Any]]] = []
    env.edge.on_put = lambda name: events.append(("put", snap(env, fid)))
    env.on_probe = lambda: events.append(("poll", snap(env, fid)))
    kid = env.issue(fid)
    assert [e for e, _ in events] == ["put", "poll"]
    put, poll = events[0][1], events[1][1]
    assert put["pending"] == kid and kid in put["live"]  # recorded before the KVS put
    assert put["names"] == set()  # ...and the name was not there yet
    assert poll["names"] == {kvs_name(kid)} and poll["pending"] == kid  # polled before promote
    final = env.item(fid)
    assert final["state"] == "active" and final["keyId"] == kid and "pendingKey" not in final


def test_the_legacy_family_is_served_the_shared_key_until_the_promote(env: Env, fid: str) -> None:
    seen: list[tuple[str, bool]] = []
    env.edge.on_put = lambda name: seen.append((env.served(fid), env.keys.current(fid).legacy))
    env.on_probe = lambda: seen.append((env.served(fid), env.keys.current(fid).legacy))
    env.issue(fid)
    assert seen == [(LEGACY, True), (LEGACY, True)]
    assert env.served(fid) != LEGACY and env.keys.current(fid).legacy is False


def test_issue_always_polls_even_with_no_devices_and_does_not_settle(env: Env, fid: str) -> None:
    env.issue(fid)
    assert len(env.probed) == 1 and env.sleeps == []


def test_issue_polls_with_the_pending_key_until_the_edge_serves_it(env: Env, fid: str) -> None:
    env.statuses = [403, 403, 200]
    kid = env.issue(fid)
    assert len(env.probed) == 3 and len(set(env.probed)) == 1
    assert key_id(env.probed[0]) == kid
    assert len(env.sleeps) == 2  # between polls only


def test_issue_settles_when_the_family_has_devices(env: Env, table: Any, fid: str) -> None:
    add_device(table, fid, "d1")
    env.issue(fid)
    assert env.sleeps == [SETTLE]


def test_revoked_devices_do_not_need_a_settle_wait(env: Env, table: Any, fid: str) -> None:
    add_device(table, fid, "d1", revoked=True)
    env.issue(fid)
    assert env.sleeps == []


def test_the_poll_times_out_and_leaves_the_issue_resumable(env: Env, fid: str) -> None:
    env.statuses = [403] * 10_000
    with pytest.raises(KeyAdminError) as e:
        env.issue(fid)
    assert "RESUME" in str(e.value) and "10 minutes" in str(e.value)
    item = env.item(fid)
    assert "pendingKeyId" in item and item["pendingKeyId"] in item["liveKeyIds"]
    assert env.served(fid) == LEGACY
    assert 600 <= sum(env.sleeps) <= 620


def test_a_probe_failure_is_reported_by_class_name_only(env: Env, fid: str) -> None:
    secret_url = "https://edge.example/catalog.json?k=SECRETKEYVALUE"
    env.probe_error = RuntimeError(f"connect failed for {secret_url}")
    with pytest.raises(KeyAdminError) as e:
        env.issue(fid)
    text = str(e.value) + " ".join(env.said)
    assert "RuntimeError" in text
    assert "SECRET" not in text and "edge.example" not in text
    assert "pendingKey" not in text


def test_no_key_or_name_is_ever_said(env: Env, fid: str) -> None:
    kid = env.issue(fid)
    said = "\n".join(env.said)
    pending_key = env.probed[0]
    assert pending_key not in said and kid not in said and kvs_name(kid) not in said


def test_issue_is_refused_for_a_family_that_does_not_exist(env: Env) -> None:
    with pytest.raises(KeyAdminError) as e:
        env.issue("no-such-family")
    assert "not found" in str(e.value)
    assert env.edge.calls == []


# issue: refusals and rotation -------------------------------------------------------------------


@pytest.mark.parametrize(
    ("attrs", "fragment"),
    [
        ({"pendingKeyId": "a" * 64, "pendingKey": "p" * 43}, "RESUME"),
        ({"previousKeyId": "b" * 64}, "retire-previous"),
        ({"state": "disabled"}, "disabled"),
    ],
)
def test_issue_refusals_say_what_to_do_and_touch_nothing(
    env: Env, table: Any, fid: str, attrs: dict[str, Any], fragment: str
) -> None:
    put_audiokey(table, fid, **{**active("k" * 43), **attrs})
    before = env.item(fid)
    with pytest.raises(KeyAdminError) as e:
        env.issue(fid)
    assert fragment in str(e.value)
    assert env.item(fid) == before and env.edge.calls == []


def test_rotation_promotes_with_the_old_key_as_previous_then_refuses_a_second(
    env: Env, table: Any, fid: str
) -> None:
    k1 = env.issue(fid)
    k2 = env.issue(fid)
    item = env.item(fid)
    assert (item["keyId"], item["previousKeyId"]) == (k2, k1)
    assert item["liveKeyIds"] == {k1, k2} and env.edge.names() == {kvs_name(k1), kvs_name(k2)}
    with pytest.raises(KeyAdminError) as e:
        env.issue(fid)
    assert "retire-previous" in str(e.value)
    assert env.edge.names() == {kvs_name(k1), kvs_name(k2)}


def test_the_first_promote_for_the_legacy_family_has_no_previous_key(env: Env, fid: str) -> None:
    env.issue(fid)
    assert "previousKeyId" not in env.item(fid)


# issue: races and failures ----------------------------------------------------------------------


def test_a_kvs_put_failure_leaves_the_id_tracked_and_pending(env: Env, fid: str) -> None:
    env.edge.fail_on = {"put": EdgeKeyError("put key failed: ClientError")}
    with pytest.raises(EdgeKeyError):
        env.issue(fid)
    item = env.item(fid)
    assert item["pendingKeyId"] in item["liveKeyIds"] and env.served(fid) == LEGACY


def test_issue_deletes_its_name_again_when_aborted_meanwhile(env: Env, fid: str) -> None:
    def abort_now(name: str) -> None:
        env.table.update_item(
            Key={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY"},
            UpdateExpression="REMOVE pendingKey, pendingKeyId",
        )

    env.edge.on_put = abort_now
    with pytest.raises(KeyAdminError):
        env.issue(fid)
    assert env.edge.names() == set() and env.probed == []  # never polled, never promoted


def test_promote_failing_on_a_disabled_family_deletes_the_name(env: Env, fid: str) -> None:
    def disable() -> None:
        env.table.update_item(
            Key={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY"},
            UpdateExpression="SET #s = :d REMOVE pendingKey, pendingKeyId",
            ExpressionAttributeNames={"#s": "state"},
            ExpressionAttributeValues={":d": "disabled"},
        )

    env.on_probe = disable
    with pytest.raises(KeyAdminError) as e:
        env.issue(fid)
    assert "undone" in str(e.value)
    assert env.edge.names() == set()
    assert "keyId" not in env.item(fid)


def test_promote_failing_for_any_other_reason_also_deletes_the_name(env: Env, fid: str) -> None:
    env.on_probe = lambda: env.table.update_item(
        Key={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY"},
        UpdateExpression="SET pendingKeyId = :o",
        ExpressionAttributeValues={":o": "c" * 64},
    )
    with pytest.raises(KeyAdminError):
        env.issue(fid)
    assert env.edge.names() == set()


def test_a_concurrent_resume_that_already_promoted_is_not_undone(env: Env, fid: str) -> None:
    """If another run promoted our id, the name is the live key's: never delete it."""
    state: dict[str, str] = {}

    def other_run_promotes() -> None:
        item = env.item(fid)
        state["kid"] = item["pendingKeyId"]
        env.keys.promote(fid, item["pendingKeyId"], env.ms)

    env.on_probe = other_run_promotes
    kid = env.issue(fid)  # finds its own promote already done
    assert kid == state["kid"] and env.edge.names() == {kvs_name(kid)}
    assert env.item(fid)["keyId"] == kid


# resume and abort ---------------------------------------------------------------------------------


def stop_at(env: Env, where: str) -> None:
    if where == "after-record":
        env.edge.fail_on = {"put": EdgeKeyError("put key failed: ClientError")}
    elif where == "after-put":
        env.probe_error = KeyboardInterrupt()  # a crash: probe errors themselves are retried
    elif where == "after-poll":
        env.sleeps = []

        def boom(s: float) -> None:
            raise KeyboardInterrupt

        env.svc.sleep = boom  # only reached when there are devices (the settle wait)


def run_to_stop(env: Env, table: Any, fid: str, where: str) -> None:
    if where == "after-poll":
        add_device(table, fid, "d1")
    stop_at(env, where)
    with pytest.raises((EdgeKeyError, KeyboardInterrupt)):
        env.issue(fid)


@pytest.mark.parametrize("where", ["after-record", "after-put", "after-poll"])
def test_resume_finishes_the_same_pending_key_from_every_stop(
    env: Env, table: Any, fid: str, where: str
) -> None:
    run_to_stop(env, table, fid, where)
    pending = env.item(fid)["pendingKey"]
    assert env.served(fid) == LEGACY  # the stop changed nothing the family is served
    env.edge.fail_on, env.probe_error = {}, None
    env.svc.sleep = env._sleep
    keyadmin.resume(env.svc, fid, settle=SETTLE)
    item = env.item(fid)
    assert item["audioKey"] == pending and item["state"] == "active"  # the same key, not a new one
    assert env.edge.names() == {kvs_name(item["keyId"])}


def test_resume_without_a_pending_key_is_an_error(env: Env, fid: str) -> None:
    with pytest.raises(KeyAdminError) as e:
        keyadmin.resume(env.svc, fid, settle=SETTLE)
    assert "nothing to resume" in str(e.value)


@pytest.mark.parametrize("where", ["after-record", "after-put", "after-poll"])
def test_abort_from_every_stop_restores_the_legacy_family(
    env: Env, table: Any, fid: str, where: str
) -> None:
    run_to_stop(env, table, fid, where)
    keyadmin.abort(env.svc, fid)
    assert env.item(fid) == {}  # no AUDIOKEY item, as before the run
    assert env.edge.names() == set()
    assert env.keys.current(fid).legacy is True


def test_abort_keeps_the_flag_of_a_family_created_keyed(env: Env, table: Any, fid: str) -> None:
    put_audiokey(table, fid, keyedAtCreation=True, createdAt=1, updatedAt=1)
    run_to_stop(env, table, fid, "after-put")
    keyadmin.abort(env.svc, fid)
    item = env.item(fid)
    assert item["keyedAtCreation"] is True and "pendingKeyId" not in item
    assert "liveKeyIds" not in item and env.edge.names() == set()


def test_abort_leaves_an_active_family_on_its_key(env: Env, table: Any, fid: str) -> None:
    k1 = env.issue(fid)
    env.edge.fail_on = {"put": EdgeKeyError("x")}
    with pytest.raises(EdgeKeyError):
        env.issue(fid)  # a rotation that stopped after step 1
    env.edge.fail_on = {}
    keyadmin.abort(env.svc, fid)
    item = env.item(fid)
    assert (item["state"], item["keyId"], item["liveKeyIds"]) == ("active", k1, {k1})
    assert env.edge.names() == {kvs_name(k1)}


def test_abort_without_an_issue_in_progress_is_an_error(env: Env, fid: str) -> None:
    with pytest.raises(KeyAdminError) as e:
        keyadmin.abort(env.svc, fid)
    assert "no issue in progress" in str(e.value)


def stopped_after_put(env: Env, fid: str) -> str:
    """An issue that put its name and then died: pending, tracked, named in the KVS."""
    env.probe_error = KeyboardInterrupt()
    with pytest.raises(KeyboardInterrupt):
        env.issue(fid)
    env.probe_error = None
    return str(env.item(fid)["pendingKeyId"])


def test_abort_claims_in_dynamodb_before_it_deletes_the_name(env: Env, fid: str) -> None:
    kid = stopped_after_put(env, fid)
    seen: list[dict[str, Any]] = []
    real_delete = env.edge.delete

    def spy(name: str) -> None:
        seen.append(env.item(fid))  # what DynamoDB holds at the moment of the KVS delete
        real_delete(name)

    env.edge.delete = spy  # type: ignore[method-assign]
    keyadmin.abort(env.svc, fid)
    assert len(seen) == 1
    assert "pendingKeyId" not in seen[0] and kid in seen[0]["liveKeyIds"]  # claimed, still tracked


def test_abort_that_loses_the_claim_to_a_promote_deletes_nothing(env: Env, fid: str) -> None:
    """M1: the promote wins the race, so the live key's name must still be there."""
    kid = stopped_after_put(env, fid)
    real_claim = env.keys.claim_pending

    def promote_first(family_id: str, pending_id: str) -> None:
        env.keys.promote(family_id, pending_id, env.ms)
        real_claim(family_id, pending_id)

    env.keys.claim_pending = promote_first  # type: ignore[method-assign]
    env.edge.calls.clear()
    with pytest.raises(KeyAdminError) as e:
        keyadmin.abort(env.svc, fid)
    assert "promoted" in str(e.value)
    assert env.edge.calls == [] and env.edge.names() == {kvs_name(kid)}
    assert env.item(fid)["keyId"] == kid


def test_an_issue_still_running_cannot_promote_after_abort_claimed_it(env: Env, fid: str) -> None:
    aborted: list[bool] = []

    def abort_mid_issue() -> None:
        if not aborted:
            aborted.append(True)
            keyadmin.abort(env.svc, fid)

    env.on_probe = abort_mid_issue
    with pytest.raises(KeyAdminError) as e:
        env.issue(fid)
    assert "undone" in str(e.value)
    assert env.edge.names() == set() and env.keys.current(fid).legacy is True
    assert "keyId" not in env.item(fid)


def test_a_stop_after_the_claim_leaves_a_stale_id_that_clean_stale_removes(
    env: Env, fid: str
) -> None:
    kid = stopped_after_put(env, fid)
    env.edge.fail_on = {"delete": EdgeKeyError("delete key failed: ClientError")}
    with pytest.raises(KeyAdminError, match="CLEAN_STALE=1"):
        keyadmin.abort(env.svc, fid)  # dies at the KVS delete, after the claim
    env.edge.fail_on = {}
    item = env.item(fid)
    assert "pendingKeyId" not in item and kid in item["liveKeyIds"]
    assert env.edge.names() == {kvs_name(kid)} and env.served(fid) == LEGACY
    r = keyadmin.reconcile(env.svc)
    assert r.stale == 1 and r.stale_families == [fid] and r.orphans == 0 and not r.clean
    r = keyadmin.reconcile(env.svc, clean_stale=True)
    assert r.stale_cleaned == 1 and env.edge.names() == set()
    assert keyadmin.reconcile(env.svc).clean


def test_a_failed_kvs_delete_after_the_claim_says_the_issue_is_aborted_and_how_to_clean_up(
    env: Env, fid: str
) -> None:
    kid = stopped_after_put(env, fid)
    env.edge.fail_on = {"delete": EdgeKeyError("delete key failed: ClientError (AccessDenied)")}
    with pytest.raises(KeyAdminError) as e:
        keyadmin.abort(env.svc, fid)
    msg = str(e.value)
    assert "aborted" in msg and "make family-audio-reconcile CLEAN_STALE=1" in msg
    assert "ClientError (AccessDenied)" in msg and kid not in msg and kvs_name(kid) not in msg


def test_a_failed_kvs_delete_message_never_carries_the_aws_message(env: Env, fid: str) -> None:
    from botocore.exceptions import ClientError

    stopped_after_put(env, fid)
    secret = "arn:aws:sts::999988887777:assumed-role/x"
    env.edge.fail_on = {
        "delete": ClientError({"Error": {"Code": "AccessDenied", "Message": secret}}, "DeleteKey")
    }
    with pytest.raises(KeyAdminError) as e:
        keyadmin.abort(env.svc, fid)
    assert "AccessDenied" in str(e.value) and "999988887777" not in str(e.value)


def test_a_stop_after_the_kvs_delete_also_leaves_only_a_stale_id(env: Env, fid: str) -> None:
    kid = stopped_after_put(env, fid)

    def die(*_: Any) -> None:
        raise KeyboardInterrupt

    env.keys.finish_abort = die  # type: ignore[method-assign]
    with pytest.raises(KeyboardInterrupt):
        keyadmin.abort(env.svc, fid)
    assert env.edge.names() == set() and kid in env.item(fid)["liveKeyIds"]
    assert keyadmin.reconcile(env.svc).stale == 1
    keyadmin.reconcile(env.svc, clean_stale=True)
    assert keyadmin.reconcile(env.svc).clean and env.keys.current(fid).legacy is True


# retire-previous ----------------------------------------------------------------------------------


def rotated(env: Env, table: Any, fid: str) -> tuple[str, str]:
    k1 = env.issue(fid)
    k2 = env.issue(fid)
    return k1, k2


def delivered(kid: str, at: int = 100, seen: int = 200) -> dict[str, Any]:
    return {"audioKeyId": kid, "audioKeyAt": at, "lastSeenAt": seen}


def test_retire_previous_refuses_while_a_device_has_not_synced_after_the_key(
    env: Env, table: Any, fid: str
) -> None:
    k1, k2 = rotated(env, table, fid)
    add_device(table, fid, "d1", **delivered(k2))
    add_device(table, fid, "d2", **delivered(k2, at=100, seen=100))  # sent, never seen again
    with pytest.raises(KeyAdminError) as e:
        keyadmin.retire_previous(env.svc, fid)
    assert "d2" in str(e.value) and "d1" not in str(e.value)
    assert env.item(fid)["previousKeyId"] == k1 and kvs_name(k1) in env.edge.names()


def test_retire_previous_ignores_revoked_devices_and_deletes_then_clears(
    env: Env, table: Any, fid: str
) -> None:
    k1, k2 = rotated(env, table, fid)
    add_device(table, fid, "d1", **delivered(k2))
    add_device(table, fid, "gone", revoked=True)
    env.edge.calls.clear()
    keyadmin.retire_previous(env.svc, fid)
    assert env.edge.calls == [("delete", kvs_name(k1))]
    item = env.item(fid)
    assert "previousKeyId" not in item and item["liveKeyIds"] == {k2}
    assert env.edge.names() == {kvs_name(k2)}
    env.issue(fid)  # a new rotation is allowed again


def test_retire_previous_keeps_tracking_when_the_kvs_delete_fails(
    env: Env, table: Any, fid: str
) -> None:
    k1, k2 = rotated(env, table, fid)
    env.edge.fail_on = {"delete": EdgeKeyError("delete key failed: ClientError")}
    with pytest.raises(EdgeKeyError):
        keyadmin.retire_previous(env.svc, fid)
    item = env.item(fid)
    assert item["previousKeyId"] == k1 and k1 in item["liveKeyIds"]


def test_retire_previous_with_none_says_the_legacy_key_is_retired_separately(
    env: Env, fid: str
) -> None:
    env.issue(fid)
    with pytest.raises(KeyAdminError) as e:
        keyadmin.retire_previous(env.svc, fid)
    assert "no previous key" in str(e.value) and "shared key" in str(e.value)


# status -------------------------------------------------------------------------------------------


def test_status_reports_each_device_by_the_key_it_has(env: Env, table: Any, fid: str) -> None:
    k1, k2 = rotated(env, table, fid)
    add_device(table, fid, "cur", **delivered(k2))
    add_device(table, fid, "prev", **delivered(k1))
    add_device(table, fid, "leg", **delivered(key_id(LEGACY)))
    add_device(table, fid, "sent", **delivered(k2, at=100, seen=100))
    add_device(table, fid, "blank")
    add_device(table, fid, "gone", revoked=True)
    report = keyadmin.status(env.svc, fid)
    fam = report.families[0]
    assert fam.state == "keyed" and fam.live_ids == 2
    has = {d.device_id: d.has for d in fam.devices}
    assert has == {
        "cur": "current",
        "prev": "previous",
        "leg": "legacy",
        "sent": "none",
        "blank": "none",
    }
    assert report.ok is False  # four devices lack the family's current key


def test_status_is_clean_when_every_device_has_the_current_key(
    env: Env, table: Any, fid: str
) -> None:
    k1 = env.issue(fid)
    add_device(table, fid, "d1", **delivered(k1))
    report = keyadmin.status(env.svc, fid)
    assert report.ok is True and report.reconcile is not None and report.reconcile.clean


def test_status_does_not_fail_a_legacy_family_for_not_being_migrated_yet(
    env: Env, table: Any, fid: str
) -> None:
    add_device(table, fid, "d1", **delivered(key_id(LEGACY)))
    report = keyadmin.status(env.svc, fid)
    fam = report.families[0]
    assert fam.state == "legacy" and fam.devices[0].has == "legacy"
    assert report.ok is True


@pytest.mark.parametrize(
    ("attrs", "state"),
    [
        ({"keyedAtCreation": True}, "awaiting-key"),
        ({"keyedAtCreation": False, "pendingKeyId": "a" * 64, "liveKeyIds": {"a" * 64}}, "legacy"),
        ({"state": "disabled"}, "disabled"),
    ],
)
def test_status_names_the_family_state(
    env: Env, table: Any, fid: str, attrs: dict[str, Any], state: str
) -> None:
    put_audiokey(table, fid, **attrs)
    fam = keyadmin.status(env.svc, fid).families[0]
    assert fam.state == state
    assert fam.issue_in_progress is ("pendingKeyId" in attrs)


def test_status_without_a_family_lists_all_and_unknown_is_an_error(
    env: Env, table: Any, fid: str
) -> None:
    other = Auth(table).create_family()
    ids = {f.family_id for f in keyadmin.status(env.svc, None).families}
    assert ids == {fid, other}
    with pytest.raises(KeyAdminError):
        keyadmin.status(env.svc, "no-such-family")


def test_status_fails_when_reconcile_finds_an_orphan(env: Env, fid: str) -> None:
    env.issue(fid)
    env.edge.put(kvs_name("e" * 64))
    report = keyadmin.status(env.svc, fid)
    assert report.reconcile is not None and report.reconcile.orphans == 1 and report.ok is False


def test_status_skips_reconcile_when_there_is_no_kvs(env: Env, fid: str) -> None:
    env.edge.reconcilable = False
    assert keyadmin.status(env.svc, fid).reconcile is None


# reconcile ----------------------------------------------------------------------------------------


def test_reconcile_is_clean_after_an_issue(env: Env, fid: str) -> None:
    env.issue(fid)
    r = keyadmin.reconcile(env.svc)
    assert (r.orphans, r.missing_families, r.pending_families) == (0, [], [])
    assert r.clean


def test_reconcile_reads_the_kvs_before_the_consistent_scan(env: Env, fid: str) -> None:
    """An issue that records and puts between the two reads must not look like an orphan."""
    new_key = "n" * 43

    def issue_lands_between_the_reads() -> None:
        kid = env.keys.begin_issue(fid, new_key, env.ms)
        env.edge.put(kvs_name(kid))

    env.edge.after_names = issue_lands_between_the_reads
    r = keyadmin.reconcile(env.svc)
    assert r.orphans == 0
    assert r.pending_families == [fid]


def test_reconcile_reports_an_orphan_and_deletes_it_only_on_request(env: Env, fid: str) -> None:
    env.issue(fid)
    orphan = kvs_name("e" * 64)
    env.edge.put(orphan)
    r = keyadmin.reconcile(env.svc)
    assert r.orphans == 1 and r.deleted == 0 and orphan in env.edge.names()
    r = keyadmin.reconcile(env.svc, delete_orphans=True)
    assert r.deleted == 1 and orphan not in env.edge.names()
    assert keyadmin.reconcile(env.svc).clean


def test_reconcile_reports_a_pending_id_whose_put_failed_as_missing(env: Env, fid: str) -> None:
    env.edge.fail_on = {"put": EdgeKeyError("x")}
    with pytest.raises(EdgeKeyError):
        env.issue(fid)
    r = keyadmin.reconcile(env.svc)
    assert r.missing_families == [fid] and r.pending_families == [fid] and not r.clean


def test_delete_orphans_is_refused_while_any_issue_is_pending(
    env: Env, table: Any, fid: str
) -> None:
    other = Auth(table).create_family()
    env.issue(other)
    env.edge.fail_on = {"put": EdgeKeyError("x")}
    with pytest.raises(EdgeKeyError):
        env.issue(fid)
    env.edge.fail_on = {}
    orphan = kvs_name("e" * 64)
    env.edge.put(orphan)
    with pytest.raises(KeyAdminError) as e:
        keyadmin.reconcile(env.svc, delete_orphans=True)
    assert "pending" in str(e.value) and orphan in env.edge.names()


def test_an_id_recorded_after_the_report_is_skipped_by_the_consistent_recheck(
    env: Env, table: Any, fid: str
) -> None:
    orphan_id = "e" * 64
    env.edge.put(kvs_name(orphan_id))
    stale_report = {kvs_name(orphan_id)}  # it was an orphan when the report was made...
    put_audiokey(table, fid, keyedAtCreation=True, liveKeyIds={orphan_id})  # ...then recorded
    assert keyadmin.delete_orphan_names(env.svc, stale_report) == (0, 0)
    assert kvs_name(orphan_id) in env.edge.names()


def test_reconcile_output_never_contains_key_ids(env: Env, fid: str) -> None:
    kid = env.issue(fid)
    env.edge.put(kvs_name("e" * 64))
    r = keyadmin.reconcile(env.svc)
    assert kid not in repr(r) and "e" * 64 not in repr(r)


# reconcile: foreign names, failed deletes, stale tracked ids ---------------------------------


def test_a_prefixed_name_that_is_not_a_family_hash_is_counted_and_never_deleted(
    env: Env, fid: str
) -> None:
    env.issue(fid)
    env.edge.put_raw("k-not-a-hash")
    env.edge.put_raw("k-" + "G" * 64)
    r = keyadmin.reconcile(env.svc)
    assert r.foreign == 2 and r.orphans == 0 and not r.clean
    r = keyadmin.reconcile(env.svc, delete_orphans=True)  # must not raise mid-loop
    assert r.foreign == 2 and {"k-not-a-hash", "k-" + "G" * 64} <= env.edge.names()


def test_a_failed_orphan_delete_is_counted_and_the_loop_goes_on(env: Env, fid: str) -> None:
    env.issue(fid)
    orphans = [kvs_name(c * 64) for c in "efa"]
    for name in orphans:
        env.edge.put(name)
    real = env.edge.delete

    def flaky(name: str) -> None:
        if name == sorted(orphans)[0]:
            raise EdgeKeyError("delete key failed: ClientError")
        real(name)

    env.edge.delete = flaky  # type: ignore[method-assign]
    r = keyadmin.reconcile(env.svc, delete_orphans=True)
    assert (r.orphans, r.deleted, r.failed) == (3, 2, 1)
    assert env.edge.names() & set(orphans) == {sorted(orphans)[0]}


def test_stale_ids_are_tracked_ids_that_nothing_refers_to(env: Env, table: Any, fid: str) -> None:
    k1 = env.issue(fid)
    k2 = env.issue(fid)
    assert keyadmin.reconcile(env.svc).stale == 0  # current, previous: both referenced
    table.update_item(
        Key={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY"},
        UpdateExpression="ADD liveKeyIds :x",
        ExpressionAttributeValues={":x": {"d" * 64}},
    )
    env.edge.put(kvs_name("d" * 64))
    r = keyadmin.reconcile(env.svc)
    assert (r.stale, r.stale_families, r.orphans, r.missing_families) == (1, [fid], 0, [])
    assert k1 != k2 and "d" * 64 not in repr(r)


def test_a_stale_id_whose_name_is_already_gone_is_stale_not_missing(
    env: Env, table: Any, fid: str
) -> None:
    env.issue(fid)
    table.update_item(
        Key={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY"},
        UpdateExpression="ADD liveKeyIds :x",
        ExpressionAttributeValues={":x": {"d" * 64}},
    )  # tracked, nothing refers to it, and no KVS name
    r = keyadmin.reconcile(env.svc)
    assert (r.stale, r.missing_families) == (1, [])


def test_an_issue_pending_with_its_name_in_place_is_still_not_clean(env: Env, fid: str) -> None:
    stopped_after_put(env, fid)
    r = keyadmin.reconcile(env.svc)
    assert (r.orphans, r.stale, r.missing_families) == (0, 0, [])  # nothing else is wrong
    assert r.pending_families == [fid] and r.clean is False


def test_a_pending_id_is_not_stale(env: Env, fid: str) -> None:
    env.edge.fail_on = {"put": EdgeKeyError("x")}
    with pytest.raises(EdgeKeyError):
        env.issue(fid)
    assert keyadmin.reconcile(env.svc).stale == 0


def stale_family(env: Env, table: Any, fid: str) -> str:
    env.issue(fid)
    stale = "d" * 64
    table.update_item(
        Key={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY"},
        UpdateExpression="ADD liveKeyIds :x",
        ExpressionAttributeValues={":x": {stale}},
    )
    env.edge.put(kvs_name(stale))
    return stale


def test_clean_stale_deletes_the_name_then_forgets_the_id(env: Env, table: Any, fid: str) -> None:
    stale = stale_family(env, table, fid)
    env.edge.calls.clear()
    r = keyadmin.reconcile(env.svc, clean_stale=True)
    assert r.stale_cleaned == 1 and env.edge.calls == [("delete", kvs_name(stale))]
    assert stale not in env.item(fid)["liveKeyIds"]
    assert keyadmin.reconcile(env.svc).clean


def test_clean_stale_keeps_the_id_tracked_when_the_delete_fails(
    env: Env, table: Any, fid: str
) -> None:
    stale = stale_family(env, table, fid)
    env.edge.fail_on = {"delete": EdgeKeyError("delete key failed: ClientError")}
    r = keyadmin.reconcile(env.svc, clean_stale=True)
    assert (r.stale_cleaned, r.failed) == (0, 1)
    assert stale in env.item(fid)["liveKeyIds"]


def test_clean_stale_is_refused_while_any_issue_is_pending(env: Env, table: Any, fid: str) -> None:
    stale = stale_family(env, table, fid)
    other = Auth(table).create_family()
    env.edge.fail_on = {"put": EdgeKeyError("x")}
    with pytest.raises(EdgeKeyError):
        env.issue(other)
    env.edge.fail_on = {}
    with pytest.raises(KeyAdminError) as e:
        keyadmin.reconcile(env.svc, clean_stale=True)
    assert "pending" in str(e.value) and kvs_name(stale) in env.edge.names()


def test_clean_stale_rechecks_each_id_with_a_consistent_read(
    env: Env, table: Any, fid: str
) -> None:
    """An id that has since become the current key is never deleted, whatever the report said."""
    k = env.issue(fid)
    assert keyadmin.clean_stale_ids(env.svc, [(fid, k)]) == (0, 0)
    assert env.edge.names() == {kvs_name(k)}
    assert env.keys.current(fid).key_id == k


# pending issues and odd shapes fail status ----------------------------------------------------


def test_status_and_reconcile_are_not_clean_while_an_issue_is_pending(env: Env, fid: str) -> None:
    env.edge.fail_on = {"put": EdgeKeyError("x")}
    with pytest.raises(EdgeKeyError):
        env.issue(fid)
    env.edge.fail_on = {}
    assert keyadmin.reconcile(env.svc).clean is False
    assert keyadmin.status(env.svc, fid).ok is False


def test_status_not_ok_while_pending_even_without_a_kvs(env: Env, fid: str) -> None:
    env.edge.fail_on = {"put": EdgeKeyError("x")}
    with pytest.raises(EdgeKeyError):
        env.issue(fid)
    env.edge.reconcilable = False
    assert keyadmin.status(env.svc, fid).ok is False


@pytest.mark.parametrize(
    "attrs",
    [
        {"state": "active", "keyId": "a" * 64},  # n2: no audioKey
        {"state": "active", "keyId": "", "audioKey": "k" * 43},
        {"keyId": "a" * 64, "audioKey": "k" * 43},  # no state
        {"state": "weird"},
    ],
)
def test_the_state_label_agrees_with_current_for_odd_shapes(
    env: Env, table: Any, fid: str, attrs: dict[str, Any]
) -> None:
    put_audiokey(table, fid, **attrs)
    report = keyadmin.status(env.svc, fid)
    assert report.families[0].state == "busy" and report.ok is False


def test_a_family_awaiting_its_first_key_without_an_issue_is_not_ok(
    env: Env, table: Any, fid: str
) -> None:
    put_audiokey(table, fid, keyedAtCreation=True)
    report = keyadmin.status(env.svc, fid)
    assert report.families[0].state == "awaiting-key" and report.ok is False


# family creation ---------------------------------------------------------------------------------


def test_create_keyed_family_has_a_key_before_a_code_can_exist(env: Env, table: Any) -> None:
    auth = Auth(table, clock=env.svc.now)
    fid = keyadmin.create_family(env.svc, auth)
    item = env.item(fid)
    assert item["keyedAtCreation"] is True and item["state"] == "active"
    assert env.edge.names() == {kvs_name(item["keyId"])}
    assert env.served(fid) == item["audioKey"] != LEGACY
    assert auth.family_exists(fid)


def test_create_keyed_family_stopped_before_the_promote_never_falls_back_to_the_shared_key(
    env: Env, table: Any
) -> None:
    auth = Auth(table, clock=env.svc.now)
    env.edge.fail_on = {"put": EdgeKeyError("x")}
    with pytest.raises(keyadmin.CreateIncompleteError) as e:
        keyadmin.create_family(env.svc, auth)
    fid = e.value.family_id
    assert "RESUME" in str(e.value)
    from mwp.audiokeys import KeyBusyError

    with pytest.raises(KeyBusyError):
        env.keys.current(fid)  # busy, not the shared key
    env.edge.fail_on = {}
    keyadmin.resume(env.svc, fid, settle=0)
    assert env.served(fid) != LEGACY


def test_create_family_meta_and_audiokey_are_written_in_one_transaction(
    env: Env, table: Any
) -> None:
    auth = Auth(table, clock=env.svc.now)
    calls: list[list[str]] = []
    real = table.meta.client.transact_write_items

    def spy(**kw: Any) -> Any:
        calls.append([next(iter(i)) for i in kw["TransactItems"]])
        return real(**kw)

    table.meta.client.transact_write_items = spy
    keyadmin.create_family(env.svc, auth)
    assert calls == [["Put", "Put"]]


def test_create_family_says_its_id_before_the_key_is_issued(env: Env, table: Any) -> None:
    """L4: if the issue dies, the operator already has the id."""
    auth = Auth(table, clock=env.svc.now)
    said_at_put: list[list[str]] = []
    env.edge.on_put = lambda name: said_at_put.append(list(env.said))
    fid = keyadmin.create_family(env.svc, auth)
    assert said_at_put and any(fid in line for line in said_at_put[0])


# secrets -----------------------------------------------------------------------------------------


def test_no_logging_carries_a_key_or_id(
    env: Env, table: Any, fid: str, caplog: pytest.LogCaptureFixture
) -> None:
    with caplog.at_level(logging.INFO):
        kid = env.issue(fid)
        keyadmin.status(env.svc, fid)
    item = env.item(fid)
    assert item["audioKey"] not in caplog.text and kid not in caplog.text
