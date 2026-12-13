import json
import logging
from pathlib import Path
from typing import Any

import pytest
from botocore.exceptions import ClientError

from mwp.audiokeys import (
    DeviceMarkers,
    FamilyKey,
    FamilyKeys,
    KeyBusyError,
    KeyDisabledError,
    NoKeyError,
    has_key,
    key_id,
    kvs_name,
)

FIXTURE = Path(__file__).parents[2] / "docs" / "sync-wire-fixtures" / "audio-key-id.json"
LEGACY = "legacy-key-0123456789abcdef"
FAMILY_KEY = "family-key-0123456789abcdefABCDEF"
FID = "fam-1"


def put_audiokey(table: Any, fid: str = FID, **attrs: Any) -> None:
    table.put_item(Item={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY", **attrs})


def active(key: str = FAMILY_KEY, **extra: Any) -> dict[str, Any]:
    return {"state": "active", "audioKey": key, "keyId": key_id(key), **extra}


@pytest.fixture
def keys(table: Any) -> FamilyKeys:
    return FamilyKeys(table, lambda: LEGACY)


def test_key_id_and_kvs_name_match_the_shared_fixture() -> None:
    fixture = json.loads(FIXTURE.read_text())
    assert key_id(fixture["key"]) == fixture["keyId"]
    assert kvs_name(fixture["keyId"]) == fixture["kvsName"]
    assert fixture["kvsName"] == "k-" + fixture["keyId"]


def test_current_active_family_key(table: Any, keys: FamilyKeys) -> None:
    put_audiokey(table, **active())
    assert keys.current(FID) == FamilyKey(FAMILY_KEY, key_id(FAMILY_KEY), legacy=False)


def test_current_ignores_pending_fields_of_a_rotation(table: Any, keys: FamilyKeys) -> None:
    put_audiokey(
        table, **active(pendingKey="p" * 43, pendingKeyId="a" * 64, previousKeyId="b" * 64)
    )
    assert keys.current(FID).key == FAMILY_KEY


def test_current_no_item_is_the_legacy_key(keys: FamilyKeys) -> None:
    assert keys.current(FID) == FamilyKey(LEGACY, key_id(LEGACY), legacy=True)


def test_current_pending_fields_only_is_the_legacy_key(table: Any, keys: FamilyKeys) -> None:
    """A first issue stopped after step 1 (or step 2): the family keeps its shared key."""
    put_audiokey(
        table,
        keyedAtCreation=False,
        pendingKey="p" * 43,
        pendingKeyId="a" * 64,
        liveKeyIds={"a" * 64},
    )
    assert keys.current(FID).legacy is True


def test_current_after_abort_keyed_flag_false_is_the_legacy_key(
    table: Any, keys: FamilyKeys
) -> None:
    put_audiokey(table, keyedAtCreation=False)
    assert keys.current(FID).key == LEGACY


def test_current_keyed_at_creation_without_a_key_is_busy(table: Any, keys: FamilyKeys) -> None:
    put_audiokey(table, keyedAtCreation=True)
    with pytest.raises(KeyBusyError):
        keys.current(FID)


def test_current_keyed_at_creation_with_only_pending_fields_is_busy(
    table: Any, keys: FamilyKeys
) -> None:
    put_audiokey(table, keyedAtCreation=True, pendingKey="p" * 43, pendingKeyId="a" * 64)
    with pytest.raises(KeyBusyError):
        keys.current(FID)


def test_current_keyed_at_creation_with_a_key_is_that_key(table: Any, keys: FamilyKeys) -> None:
    put_audiokey(table, keyedAtCreation=True, **active())
    assert keys.current(FID).key == FAMILY_KEY


def test_current_disabled_raises_even_with_a_key(table: Any, keys: FamilyKeys) -> None:
    put_audiokey(table, **{**active(), "state": "disabled"})
    with pytest.raises(KeyDisabledError):
        keys.current(FID)


def test_current_disabled_never_reads_the_legacy_key(table: Any) -> None:
    def boom() -> str:
        raise AssertionError("legacy key read for a disabled family")

    put_audiokey(table, state="disabled")
    with pytest.raises(KeyDisabledError):
        FamilyKeys(table, boom).current(FID)


@pytest.mark.parametrize(
    "attrs",
    [None, {"keyedAtCreation": False}, {"keyedAtCreation": False, "pendingKeyId": "a" * 64}],
)
def test_current_after_retirement_raises(table: Any, attrs: dict[str, Any] | None) -> None:
    if attrs is not None:
        put_audiokey(table, **attrs)
    with pytest.raises(NoKeyError):
        FamilyKeys(table, None).current(FID)


def test_current_after_retirement_still_serves_a_family_key(table: Any) -> None:
    put_audiokey(table, **active())
    assert FamilyKeys(table, None).current(FID).key == FAMILY_KEY


def test_current_after_retirement_keyed_at_creation_is_busy_not_an_error(table: Any) -> None:
    put_audiokey(table, keyedAtCreation=True)
    with pytest.raises(KeyBusyError):
        FamilyKeys(table, None).current(FID)


def test_current_reads_audiokey_with_consistent_read(table: Any, keys: FamilyKeys) -> None:
    calls: list[dict[str, Any]] = []
    real = table.get_item

    def spy(**kw: Any) -> Any:
        calls.append(kw)
        return real(**kw)

    table.get_item = spy
    keys.current(FID)
    assert calls == [{"Key": {"pk": f"FAMILY#{FID}", "sk": "AUDIOKEY"}, "ConsistentRead": True}]


def test_current_reads_the_legacy_key_only_when_it_serves_it(table: Any) -> None:
    reads: list[int] = []

    def legacy() -> str:
        reads.append(1)
        return LEGACY

    keys = FamilyKeys(table, legacy)
    put_audiokey(table, **active())
    keys.current(FID)
    assert reads == []
    keys.current("other-family")
    assert reads == [1]


def test_has_key_needs_a_later_sync() -> None:
    kid = key_id(FAMILY_KEY)
    assert not has_key(DeviceMarkers(), kid)
    assert not has_key(DeviceMarkers(kid, 100, 100), kid)  # sent, not seen again
    assert not has_key(DeviceMarkers(kid, 100, 99), kid)
    assert has_key(DeviceMarkers(kid, 100, 101), kid)  # a later sync
    assert not has_key(DeviceMarkers(key_id(LEGACY), 100, 500), kid)  # another key
    assert not has_key(DeviceMarkers(kid, None, 500), kid)


# mark_delivered ------------------------------------------------------------------------------

DEV = "dev-1"
HOUR = 3600 * 1000


def put_device(table: Any, **attrs: Any) -> None:
    table.put_item(Item={"pk": f"FAMILY#{FID}", "sk": f"DEVICE#{DEV}", "name": "x", **attrs})


def device(table: Any) -> dict[str, Any]:
    return table.get_item(Key={"pk": f"FAMILY#{FID}", "sk": f"DEVICE#{DEV}"})["Item"]


def markers(table: Any) -> DeviceMarkers:
    d = device(table)
    return DeviceMarkers(
        d.get("audioKeyId"),
        int(d["audioKeyAt"]) if "audioKeyAt" in d else None,
        int(d["lastSeenAt"]) if "lastSeenAt" in d else None,
    )


def sync_at(table: Any, keys: FamilyKeys, key: FamilyKey, now: int) -> None:
    keys.mark_delivered(FID, DEV, markers(table), key, now)


def count_updates(table: Any) -> list[str]:
    real = table.update_item
    seen: list[str] = []

    def spy(**kw: Any) -> Any:
        seen.append(kw["UpdateExpression"])
        return real(**kw)

    table.update_item = spy
    return seen


def test_marker_first_sync_of_an_older_device_sets_all_three(table: Any, keys: FamilyKeys) -> None:
    put_device(table)  # paired before markers existed
    key = FamilyKey(LEGACY, key_id(LEGACY), legacy=True)
    sync_at(table, keys, key, 1000)
    d = device(table)
    assert (d["audioKeyId"], d["audioKeyAt"], d["lastSeenAt"]) == (key.key_id, 1000, 1000)


def test_marker_writes_at_most_twice_per_key_change_and_once_per_hour(
    table: Any, keys: FamilyKeys
) -> None:
    put_device(table)
    writes = count_updates(table)
    k1 = FamilyKey(LEGACY, key_id(LEGACY), legacy=True)
    k2 = FamilyKey(FAMILY_KEY, key_id(FAMILY_KEY), legacy=False)

    sync_at(table, keys, k1, 1000)  # new key: all three
    sync_at(table, keys, k1, 2000)  # first sync after: lastSeenAt
    assert len(writes) == 2 and markers(table) == DeviceMarkers(k1.key_id, 1000, 2000)
    sync_at(table, keys, k1, 3000)
    sync_at(table, keys, k1, 2000 + HOUR)  # exactly an hour: not yet
    assert len(writes) == 2
    sync_at(table, keys, k1, 2001 + HOUR)  # past an hour
    assert len(writes) == 3 and markers(table).last_seen_at == 2001 + HOUR

    sync_at(table, keys, k2, 5000 + HOUR)  # key change: all three
    sync_at(table, keys, k2, 6000 + HOUR)  # first sync after
    sync_at(table, keys, k2, 7000 + HOUR)
    assert len(writes) == 5
    assert has_key(markers(table), k2.key_id)
    assert writes.count("SET lastSeenAt = :now") == 3


def test_marker_write_failure_is_ignored_and_logs_no_ids(
    table: Any, keys: FamilyKeys, caplog: pytest.LogCaptureFixture
) -> None:
    put_device(table)
    key = FamilyKey(LEGACY, key_id(LEGACY), legacy=True)

    def boom(**_: Any) -> None:
        raise ClientError({"Error": {"Code": "ThrottlingException", "Message": "x"}}, "UpdateItem")

    table.update_item = boom
    with caplog.at_level(logging.WARNING):
        keys.mark_delivered(FID, DEV, DeviceMarkers(), key, 1000)
    assert "ClientError" in caplog.text
    for secret in (LEGACY, key.key_id, FID, DEV):
        assert secret not in caplog.text


def test_marker_does_not_recreate_a_deleted_device(table: Any, keys: FamilyKeys) -> None:
    key = FamilyKey(LEGACY, key_id(LEGACY), legacy=True)
    keys.mark_delivered(FID, DEV, DeviceMarkers(), key, 1000)
    assert "Item" not in table.get_item(Key={"pk": f"FAMILY#{FID}", "sk": f"DEVICE#{DEV}"})


# One predicate: current() and the redeem ConditionChecks agree on every shape ----------------

P = {"pendingKey": "p" * 43, "pendingKeyId": "a" * 64}
KID = key_id(FAMILY_KEY)
# (item attributes or None for no item, what current() must do)
SHAPES: dict[str, tuple[dict[str, Any] | None, str]] = {
    "no-item": (None, "legacy"),
    "pending-only-flag-false": ({"keyedAtCreation": False, **P}, "legacy"),
    "pending-only-flag-absent": (dict(P), "legacy"),
    "flag-false-only": ({"keyedAtCreation": False}, "legacy"),
    "flag-true-only": ({"keyedAtCreation": True}, "busy"),
    "flag-true-pending-only": ({"keyedAtCreation": True, **P}, "busy"),
    "active": (active(), "family"),
    "active-with-pending-and-previous": (active(previousKeyId="b" * 64, **P), "family"),
    "active-flag-true": (active(keyedAtCreation=True), "family"),
    "disabled": ({**active(), "state": "disabled"}, "disabled"),
    "disabled-no-key": ({"state": "disabled"}, "disabled"),
    "state-active-no-keyid": ({"state": "active", "audioKey": FAMILY_KEY}, "busy"),
    "keyid-no-state": ({"audioKey": FAMILY_KEY, "keyId": KID}, "busy"),
    "state-pending": ({"state": "pending", **P}, "busy"),
    "state-pending-with-key": ({**active(), "state": "pending"}, "busy"),
    "state-unknown-no-key": ({"state": "weird"}, "busy"),
    # n1: presence of keyId decides, not its truthiness, so an empty or NULL keyId agrees with the
    # `attribute_not_exists(keyId)` condition instead of being served the legacy key
    "keyid-empty-no-state": ({"keyId": ""}, "busy"),
    "keyid-null-no-state": ({"keyId": None}, "busy"),
    "keyid-empty-flag-false": ({"keyId": "", "keyedAtCreation": False}, "busy"),
    "active-keyid-empty": ({"state": "active", "audioKey": FAMILY_KEY, "keyId": ""}, "busy"),
    # n2: active with a keyId but no audioKey is busy, never a KeyError
    "active-no-audiokey": ({"state": "active", "keyId": KID}, "busy"),
}


def outcome(keys: FamilyKeys, fid: str) -> str:
    try:
        return "legacy" if keys.current(fid).legacy else "family"
    except KeyBusyError:
        return "busy"
    except KeyDisabledError:
        return "disabled"


def condition_passes(table: Any, keys: FamilyKeys, key: FamilyKey) -> bool:
    """Run the redeem's AUDIOKEY ConditionCheck for `key` on its own."""
    try:
        table.meta.client.transact_write_items(
            TransactItems=[
                {
                    "ConditionCheck": {
                        "TableName": table.name,
                        "Key": {"pk": f"FAMILY#{FID}", "sk": "AUDIOKEY"},
                        **keys.audiokey_condition(key),
                    }
                }
            ]
        )
    except ClientError as e:
        assert e.response["Error"]["Code"] == "TransactionCanceledException"
        return False
    return True


@pytest.mark.parametrize("name", SHAPES)
def test_current_and_the_redeem_condition_agree_on_every_shape(
    table: Any, keys: FamilyKeys, name: str
) -> None:
    attrs, expected = SHAPES[name]
    if attrs is not None:
        put_audiokey(table, **attrs)
    assert outcome(keys, FID) == expected
    legacy_key = FamilyKey(LEGACY, key_id(LEGACY), legacy=True)
    family_key = FamilyKey(FAMILY_KEY, KID, legacy=False)
    # the legacy condition holds exactly when current() serves the legacy key, the family
    # condition exactly when it serves this family key
    assert condition_passes(table, keys, legacy_key) == (expected == "legacy")
    assert condition_passes(table, keys, family_key) == (expected == "family")


def test_family_condition_is_bound_to_the_key_id(table: Any, keys: FamilyKeys) -> None:
    put_audiokey(table, **active())
    other = FamilyKey("x" * 40, key_id("x" * 40), legacy=False)
    assert condition_passes(table, keys, other) is False


def test_repr_hides_the_key() -> None:
    assert FAMILY_KEY not in repr(FamilyKey(FAMILY_KEY, KID, legacy=False))


# The write side: issue, promote, abort, forget, retire ---------------------------------------

NEW_KEY = "new-key-0123456789abcdefABCDEFGHIJ"
NEW_ID = key_id(NEW_KEY)
OLD_ID = key_id(FAMILY_KEY)
NOW = 5000


def audiokey(table: Any, fid: str = FID) -> dict[str, Any]:
    return table.get_item(Key={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY"}, ConsistentRead=True).get(
        "Item", {}
    )


def conflict() -> ClientError:
    return ClientError(
        {"Error": {"Code": "TransactionConflictException", "Message": "x"}}, "UpdateItem"
    )


def conflict_n_times(table: Any, n: int, monkeypatch: pytest.MonkeyPatch) -> list[int]:
    """Make the next `n` update_item/delete_item calls raise TransactionConflictException."""
    monkeypatch.setattr("mwp.repo.time.sleep", lambda _s: None)
    calls: list[int] = []
    for name in ("update_item", "delete_item"):
        real = getattr(table, name)

        def flaky(real: Any = real, **kw: Any) -> Any:
            calls.append(1)
            if len(calls) <= n:
                raise conflict()
            return real(**kw)

        setattr(table, name, flaky)
    return calls


def test_new_key_is_43_url_safe_characters_and_random() -> None:
    import re

    from mwp.audiokeys import new_key

    keys = {new_key() for _ in range(20)}
    assert len(keys) == 20
    assert all(re.fullmatch(r"[A-Za-z0-9_-]{43}", k) for k in keys)  # the app's isValidAudioKey


def test_begin_issue_for_the_legacy_family_creates_a_pending_only_item(
    table: Any, keys: FamilyKeys
) -> None:
    assert keys.begin_issue(FID, NEW_KEY, NOW) == NEW_ID
    item = audiokey(table)
    assert item["pendingKey"] == NEW_KEY and item["pendingKeyId"] == NEW_ID
    assert item["liveKeyIds"] == {NEW_ID}
    assert item["keyedAtCreation"] is False
    assert (item["createdAt"], item["updatedAt"]) == (NOW, NOW)
    assert "state" not in item and "keyId" not in item
    assert keys.current(FID).legacy is True  # an issue in progress changes nothing served


def test_begin_issue_never_touches_what_an_active_family_is_served(
    table: Any, keys: FamilyKeys
) -> None:
    put_audiokey(table, **active(), liveKeyIds={OLD_ID}, createdAt=1, updatedAt=1)
    keys.begin_issue(FID, NEW_KEY, NOW)
    item = audiokey(table)
    assert (item["state"], item["keyId"], item["audioKey"]) == ("active", OLD_ID, FAMILY_KEY)
    assert item["liveKeyIds"] == {OLD_ID, NEW_ID} and item["createdAt"] == 1
    assert keys.current(FID).key == FAMILY_KEY


def test_begin_issue_keeps_the_keyed_at_creation_flag(table: Any, keys: FamilyKeys) -> None:
    put_audiokey(table, keyedAtCreation=True, createdAt=1, updatedAt=1)
    keys.begin_issue(FID, NEW_KEY, NOW)
    assert audiokey(table)["keyedAtCreation"] is True


@pytest.mark.parametrize(
    ("attrs", "reason"),
    [
        ({"pendingKeyId": "a" * 64, "pendingKey": "p" * 43}, "pending"),
        ({**active(), "previousKeyId": "b" * 64}, "previous"),
        ({**active(), "state": "disabled"}, "disabled"),
        ({"state": "disabled"}, "disabled"),
    ],
)
def test_begin_issue_is_refused_while_pending_previous_or_disabled(
    table: Any, keys: FamilyKeys, attrs: dict[str, Any], reason: str
) -> None:
    from mwp.audiokeys import IssueRefusedError

    put_audiokey(table, **attrs)
    before = audiokey(table)
    with pytest.raises(IssueRefusedError) as e:
        keys.begin_issue(FID, NEW_KEY, NOW)
    assert e.value.reason == reason
    assert audiokey(table) == before and NEW_KEY not in str(e.value)


def test_first_promote_makes_the_family_active_with_no_previous_key(
    table: Any, keys: FamilyKeys
) -> None:
    keys.begin_issue(FID, NEW_KEY, NOW)
    keys.promote(FID, NEW_ID, NOW + 1)
    item = audiokey(table)
    assert (item["state"], item["keyId"], item["audioKey"]) == ("active", NEW_ID, NEW_KEY)
    assert "pendingKey" not in item and "pendingKeyId" not in item
    assert "previousKeyId" not in item  # the legacy key is never recorded as a previous key
    assert item["liveKeyIds"] == {NEW_ID} and item["updatedAt"] == NOW + 1
    assert keys.current(FID) == FamilyKey(NEW_KEY, NEW_ID, legacy=False)


def test_rotation_promote_records_the_old_family_key_as_previous(
    table: Any, keys: FamilyKeys
) -> None:
    put_audiokey(table, **active(), liveKeyIds={OLD_ID})
    keys.begin_issue(FID, NEW_KEY, NOW)
    keys.promote(FID, NEW_ID, NOW + 1)
    item = audiokey(table)
    assert (item["keyId"], item["audioKey"], item["previousKeyId"]) == (NEW_ID, NEW_KEY, OLD_ID)
    assert item["liveKeyIds"] == {OLD_ID, NEW_ID}


def test_a_second_rotation_is_refused_until_the_previous_key_is_retired(
    table: Any, keys: FamilyKeys
) -> None:
    from mwp.audiokeys import IssueRefusedError

    put_audiokey(table, **active(), liveKeyIds={OLD_ID})
    keys.begin_issue(FID, NEW_KEY, NOW)
    keys.promote(FID, NEW_ID, NOW)
    with pytest.raises(IssueRefusedError) as e:
        keys.begin_issue(FID, "x" * 43, NOW)
    assert e.value.reason == "previous"
    keys.retire_previous(FID, OLD_ID, NOW)
    keys.begin_issue(FID, "x" * 43, NOW)  # now allowed


@pytest.mark.parametrize(
    "attrs",
    [
        {"state": "disabled", "pendingKeyId": NEW_ID, "pendingKey": NEW_KEY},
        {"pendingKeyId": "c" * 64, "pendingKey": "p" * 43},  # another issue's id
        {},  # no pending at all (aborted meanwhile)
    ],
)
def test_promote_fails_unless_our_id_is_pending_on_an_enabled_family(
    table: Any, keys: FamilyKeys, attrs: dict[str, Any]
) -> None:
    from mwp.audiokeys import KeyStateChangedError

    put_audiokey(table, keyedAtCreation=False, **attrs)
    before = audiokey(table)
    with pytest.raises(KeyStateChangedError):
        keys.promote(FID, NEW_ID, NOW)
    assert audiokey(table) == before


def test_promote_is_bound_to_the_key_it_read(table: Any, keys: FamilyKeys) -> None:
    """If the current key changed between the read and the write, the promote does not apply."""
    from mwp.audiokeys import KeyStateChangedError

    put_audiokey(table, **active(), liveKeyIds={OLD_ID})
    keys.begin_issue(FID, NEW_KEY, NOW)
    real = table.get_item

    def read_then_change(**kw: Any) -> Any:
        resp = real(**kw)
        table.update_item(
            Key={"pk": f"FAMILY#{FID}", "sk": "AUDIOKEY"},
            UpdateExpression="SET keyId = :k",
            ExpressionAttributeValues={":k": "d" * 64},
        )
        return resp

    table.get_item = read_then_change
    with pytest.raises(KeyStateChangedError):
        keys.promote(FID, NEW_ID, NOW)
    table.get_item = real
    assert audiokey(table)["pendingKeyId"] == NEW_ID


def abort(keys: FamilyKeys, kid: str = NEW_ID) -> None:
    """The two DynamoDB halves of ABORT, with the KVS delete between them left to the caller."""
    keys.claim_pending(FID, kid)
    keys.finish_abort(FID, kid)


def test_claim_removes_only_the_pending_fields_and_keeps_the_id_tracked(
    table: Any, keys: FamilyKeys
) -> None:
    put_audiokey(table, **active(), liveKeyIds={OLD_ID})
    keys.begin_issue(FID, NEW_KEY, NOW)
    keys.claim_pending(FID, NEW_ID)
    item = audiokey(table)
    assert "pendingKey" not in item and "pendingKeyId" not in item
    assert item["liveKeyIds"] == {OLD_ID, NEW_ID}  # tracked until its name is deleted


def test_a_promote_attempted_after_the_claim_fails(table: Any, keys: FamilyKeys) -> None:
    """M1: once ABORT has claimed the pending key, a racing issue cannot promote its id."""
    from mwp.audiokeys import KeyStateChangedError

    keys.begin_issue(FID, NEW_KEY, NOW)
    keys.claim_pending(FID, NEW_ID)
    with pytest.raises(KeyStateChangedError):
        keys.promote(FID, NEW_ID, NOW)
    assert "keyId" not in audiokey(table) and keys.current(FID).legacy is True


def test_a_second_claim_fails(table: Any, keys: FamilyKeys) -> None:
    from mwp.audiokeys import KeyStateChangedError

    keys.begin_issue(FID, NEW_KEY, NOW)
    keys.claim_pending(FID, NEW_ID)
    with pytest.raises(KeyStateChangedError):
        keys.claim_pending(FID, NEW_ID)


def test_a_stop_after_the_claim_leaves_a_tracked_id_and_a_usable_family(
    table: Any, keys: FamilyKeys
) -> None:
    keys.begin_issue(FID, NEW_KEY, NOW)
    keys.claim_pending(FID, NEW_ID)  # the process dies here
    item = audiokey(table)
    assert item["liveKeyIds"] == {NEW_ID} and keys.current(FID).legacy is True
    keys.begin_issue(FID, "z" * 43, NOW)  # a new issue is not blocked by the dead id


def test_a_stop_between_forget_and_the_item_delete_leaves_a_harmless_legacy_item(
    table: Any, keys: FamilyKeys, monkeypatch: pytest.MonkeyPatch
) -> None:
    keys.begin_issue(FID, NEW_KEY, NOW)
    keys.claim_pending(FID, NEW_ID)

    def die(**_: Any) -> None:
        raise KeyboardInterrupt

    monkeypatch.setattr(table, "delete_item", die)
    with pytest.raises(KeyboardInterrupt):
        keys.finish_abort(FID, NEW_ID)
    item = audiokey(table)
    assert "liveKeyIds" not in item and item["keyedAtCreation"] is False
    assert keys.current(FID).legacy is True


def test_abort_removes_the_item_step_one_created(table: Any, keys: FamilyKeys) -> None:
    keys.begin_issue(FID, NEW_KEY, NOW)
    abort(keys)
    assert audiokey(table) == {}  # the legacy family is back to having no AUDIOKEY item


def test_abort_keeps_a_keyed_at_creation_item(table: Any, keys: FamilyKeys) -> None:
    put_audiokey(table, keyedAtCreation=True, createdAt=1, updatedAt=1)
    keys.begin_issue(FID, NEW_KEY, NOW)
    abort(keys)
    item = audiokey(table)
    assert item["keyedAtCreation"] is True and "pendingKeyId" not in item
    assert "liveKeyIds" not in item


def test_abort_leaves_an_active_family_on_its_current_key(table: Any, keys: FamilyKeys) -> None:
    put_audiokey(table, **active(), liveKeyIds={OLD_ID})
    keys.begin_issue(FID, NEW_KEY, NOW)
    abort(keys)
    item = audiokey(table)
    assert (item["state"], item["keyId"]) == ("active", OLD_ID)
    assert item["liveKeyIds"] == {OLD_ID} and "pendingKey" not in item


def test_abort_keeps_a_legacy_item_that_has_other_live_ids(table: Any, keys: FamilyKeys) -> None:
    """Only the exact step-one shape is deleted: another tracked id keeps the item."""
    put_audiokey(table, keyedAtCreation=False, liveKeyIds={"e" * 64})
    keys.begin_issue(FID, NEW_KEY, NOW)
    abort(keys)
    assert audiokey(table)["liveKeyIds"] == {"e" * 64}


def test_abort_refuses_when_our_id_is_not_pending(table: Any, keys: FamilyKeys) -> None:
    from mwp.audiokeys import KeyStateChangedError

    put_audiokey(table, **active(), liveKeyIds={OLD_ID})
    with pytest.raises(KeyStateChangedError):
        keys.claim_pending(FID, NEW_ID)
    assert audiokey(table)["liveKeyIds"] == {OLD_ID}


def test_forget_drops_one_id_and_never_creates_the_item(table: Any, keys: FamilyKeys) -> None:
    put_audiokey(table, **active(), liveKeyIds={OLD_ID, NEW_ID})
    keys.forget(FID, NEW_ID)
    assert audiokey(table)["liveKeyIds"] == {OLD_ID}
    keys.forget("no-such-family", NEW_ID)
    assert audiokey(table, "no-such-family") == {}


def test_retire_previous_clears_the_previous_id_and_its_tracking(
    table: Any, keys: FamilyKeys
) -> None:
    put_audiokey(table, **active(NEW_KEY), previousKeyId=OLD_ID, liveKeyIds={OLD_ID, NEW_ID})
    keys.retire_previous(FID, OLD_ID, NOW)
    item = audiokey(table)
    assert "previousKeyId" not in item and item["liveKeyIds"] == {NEW_ID}
    assert item["keyId"] == NEW_ID


def test_retire_previous_refuses_a_different_previous_id(table: Any, keys: FamilyKeys) -> None:
    from mwp.audiokeys import KeyStateChangedError

    put_audiokey(table, **active(NEW_KEY), previousKeyId=OLD_ID, liveKeyIds={OLD_ID, NEW_ID})
    with pytest.raises(KeyStateChangedError):
        keys.retire_previous(FID, "f" * 64, NOW)
    assert audiokey(table)["previousKeyId"] == OLD_ID


# Every plain write to AUDIOKEY retries TransactionConflictException ---------------------------

WRITES: dict[str, tuple[dict[str, Any], Any]] = {
    "begin_issue": ({}, lambda k: k.begin_issue(FID, NEW_KEY, NOW)),
    "promote": (
        {"keyedAtCreation": False, "pendingKey": NEW_KEY, "pendingKeyId": NEW_ID},
        lambda k: k.promote(FID, NEW_ID, NOW),
    ),
    "claim_pending": (
        {"keyedAtCreation": True, "pendingKey": NEW_KEY, "pendingKeyId": NEW_ID},
        lambda k: k.claim_pending(FID, NEW_ID),
    ),
    "finish_abort": (
        {"keyedAtCreation": True, "liveKeyIds": {NEW_ID}},
        lambda k: k.finish_abort(FID, NEW_ID),
    ),
    "forget": ({"keyedAtCreation": True, "liveKeyIds": {NEW_ID}}, lambda k: k.forget(FID, NEW_ID)),
    "retire_previous": (
        {**active(NEW_KEY), "previousKeyId": OLD_ID, "liveKeyIds": {OLD_ID, NEW_ID}},
        lambda k: k.retire_previous(FID, OLD_ID, NOW),
    ),
}


@pytest.mark.parametrize("name", WRITES)
def test_every_plain_write_retries_a_transaction_conflict_twice(
    table: Any, keys: FamilyKeys, monkeypatch: pytest.MonkeyPatch, name: str
) -> None:
    seed, run = WRITES[name]
    if seed:
        put_audiokey(table, **seed)
    calls = conflict_n_times(table, 2, monkeypatch)
    run(keys)
    assert len(calls) >= 3  # two conflicts, then the write that went through


@pytest.mark.parametrize("name", WRITES)
def test_every_plain_write_gives_up_after_the_bounded_retries(
    table: Any, keys: FamilyKeys, monkeypatch: pytest.MonkeyPatch, name: str
) -> None:
    seed, run = WRITES[name]
    if seed:
        put_audiokey(table, **seed)
    calls = conflict_n_times(table, 99, monkeypatch)
    with pytest.raises(ClientError):
        run(keys)
    assert len(calls) == 3


def test_abort_retries_a_conflict_on_its_final_delete_too(
    table: Any, keys: FamilyKeys, monkeypatch: pytest.MonkeyPatch
) -> None:
    keys.begin_issue(FID, NEW_KEY, NOW)
    monkeypatch.setattr("mwp.repo.time.sleep", lambda _s: None)
    real = table.delete_item
    calls: list[int] = []

    def flaky(**kw: Any) -> Any:
        calls.append(1)
        if len(calls) <= 2:
            raise conflict()
        return real(**kw)

    table.delete_item = flaky
    abort(keys)
    assert len(calls) == 3 and audiokey(table) == {}
