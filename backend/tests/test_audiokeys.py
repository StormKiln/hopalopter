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
