import re
import uuid
from typing import Any

import pytest
from botocore.exceptions import ClientError, EndpointConnectionError

from mwp.audiokeys import DeviceMarkers, FamilyKeys, NoKeyError, key_id
from mwp.auth import Auth, AuthError
from mwp.wire import format_ms

ALPHABET = set("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
TEN_MIN_MS = 10 * 60 * 1000
LEGACY_KEY = "legacy-key-0123456789abcdef"


class Clock:
    def __init__(self, ms: int = 1_700_000_000_000) -> None:
        self.ms = ms

    def __call__(self) -> int:
        return self.ms


@pytest.fixture
def clock() -> Clock:
    return Clock()


@pytest.fixture
def auth(table: Any, clock: Clock) -> Auth:
    return Auth(table, clock=clock, keys=FamilyKeys(table, lambda: LEGACY_KEY))


def test_create_family_creates_meta(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    assert str(uuid.UUID(fid)) == fid
    item = table.get_item(Key={"pk": f"FAMILY#{fid}", "sk": "META"})["Item"]
    assert item["changeSeq"] == 0


def test_code_alphabet_length_and_expiry(auth: Auth, clock: Clock) -> None:
    fid = auth.create_family()
    code, expires = auth.create_pairing_code(fid)
    assert len(code) == 6
    assert set(code) <= ALPHABET
    assert expires == clock.ms + TEN_MIN_MS


def test_redeem_happy_path(auth: Auth) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    p = auth.redeem(code, "  Kid iPad ", "1.2.3.4")
    assert p.family_id == fid
    assert re.fullmatch(
        r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}", p.device_id
    )
    dev = auth.authenticate(p.token)
    assert (dev.family_id, dev.device_id, dev.name) == (fid, p.device_id, "Kid iPad")


def test_second_redeem_fails(auth: Auth) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    auth.redeem(code, "a", "1.2.3.4")
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "b", "1.2.3.4")
    assert e.value.code == "invalid_code"
    assert len(auth.list_devices(fid)) == 1


def test_expired_code_fails(auth: Auth, clock: Clock) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    clock.ms += TEN_MIN_MS + 1
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "invalid_code"


def test_code_valid_until_expiry_boundary(auth: Auth, clock: Clock) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    clock.ms += TEN_MIN_MS - 1
    auth.redeem(code, "a", "1.2.3.4")


def test_unknown_code_fails(auth: Auth) -> None:
    with pytest.raises(AuthError) as e:
        auth.redeem("ABCDEF", "a", "1.2.3.4")
    assert e.value.code == "invalid_code"


def test_lowercase_whitespace_code_accepted(auth: Auth) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    auth.redeem(f"  {code.lower()}\n", "a", "1.2.3.4")


BAD_NAMES = [
    "",
    "   ",
    "x" * 41,
    "a\nb",
    "a\u200bb",
    "a\u202eb",
    "a\x00b",
    "a\ud800b",
    "a\u2028b",
    "a\ue000b",
    "a\u0378b",
]


@pytest.mark.parametrize("name", BAD_NAMES)
def test_bad_device_name_rejected(auth: Auth, name: str) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    with pytest.raises(AuthError) as e:
        auth.redeem(code, name, "1.2.3.4")
    assert e.value.code == "invalid_device_name"
    # the code is not consumed by a rejected name
    auth.redeem(code, "ok", "1.2.3.4")


def test_unknown_token_unauthorized(auth: Auth) -> None:
    with pytest.raises(AuthError) as e:
        auth.authenticate("nope")
    assert e.value.code == "unauthorized"


def test_revoked_device_cannot_authenticate(auth: Auth) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    p = auth.redeem(code, "a", "1.2.3.4")
    auth.revoke(fid, p.device_id)
    with pytest.raises(AuthError) as e:
        auth.authenticate(p.token)
    assert e.value.code == "unauthorized"
    listed = auth.list_devices(fid)
    assert listed[0]["revoked"] is True


def test_list_devices_shape_no_hash(auth: Auth, clock: Clock) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    p = auth.redeem(code, "a", "1.2.3.4")
    assert auth.list_devices(fid) == [
        {
            "deviceId": p.device_id,
            "name": "a",
            "createdAt": format_ms(clock.ms),
            "revoked": False,
        }
    ]
    assert auth.list_devices("other") == []


def test_token_stored_only_as_hash(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    p = auth.redeem(code, "a", "1.2.3.4")
    assert len(p.token) >= 43
    blob = repr(table.scan()["Items"])
    assert p.token not in blob


def test_pair_item_has_seconds_ttl_and_no_seq(auth: Auth, table: Any, clock: Clock) -> None:
    fid = auth.create_family()
    code, expires = auth.create_pairing_code(fid)
    item = table.get_item(Key={"pk": f"PAIR#{code}", "sk": "PAIR"})["Item"]
    assert item["ttl"] >= expires // 1000
    assert item["expiresAtMs"] == expires
    assert "seq" not in item


def test_code_collision_retries(table: Any, clock: Clock) -> None:
    class Rng:
        def __init__(self, chars: str) -> None:
            self.chars = iter(chars)

        def choice(self, alphabet: str) -> str:
            return next(self.chars)

    fid = Auth(table, clock=clock).create_family()
    first = Auth(table, clock=clock, rng=Rng("AAAAAA"))
    assert first.create_pairing_code(fid)[0] == "AAAAAA"
    second = Auth(table, clock=clock, rng=Rng("AAAAAABBBBBB"))
    assert second.create_pairing_code(fid)[0] == "BBBBBB"


@pytest.mark.parametrize(
    "bad",
    [
        "A" * 3000,
        "ABCDE",
        "ABCDEFG",
        "ABCD0E",
        "ABCDOE",
        "ABCD1E",
        "ABCDIE",
        "ABCDLE",
        "ABCDEß",
        "ÀBCDEF",
        "ABCDE\u0663",
        "AB CDE",
        "",
    ],
)
def test_malformed_code_rejected_without_lookup(auth: Auth, table: Any, bad: str) -> None:
    with pytest.raises(AuthError) as e:
        auth.redeem(bad, "a", "1.2.3.4")
    assert e.value.code == "invalid_code"


@pytest.mark.parametrize("bad", ["x", "A" * 42, "A" * 44, "A" * 42 + "\ud800", "A" * 42 + "=", ""])
def test_malformed_token_unauthorized(auth: Auth, bad: str) -> None:
    with pytest.raises(AuthError) as e:
        auth.authenticate(bad)
    assert e.value.code == "unauthorized"


def test_name_nfc_normalised(auth: Auth) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    p = auth.redeem(code, "Cafe\u0301", "1.2.3.4")
    assert auth.authenticate(p.token).name == "Caf\u00e9"


def test_transaction_bound_to_pair_family(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    table.update_item(
        Key={"pk": f"PAIR#{code}", "sk": "PAIR"},
        UpdateExpression="SET familyId = :o",
        ExpressionAttributeValues={":o": "other"},
    )
    # simulate the family changing between pre-read and transaction by racing the pre-read
    real_get = table.get_item
    calls = {"n": 0}

    def racy_get(**kw: Any) -> Any:
        resp = real_get(**kw)
        if kw["Key"]["pk"].startswith("PAIR#") and calls["n"] == 0:
            calls["n"] += 1
            table.update_item(
                Key=kw["Key"],
                UpdateExpression="SET familyId = :o",
                ExpressionAttributeValues={":o": "changed"},
            )
        return resp

    table.get_item = racy_get
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "invalid_code"


def _cancel(*codes: str, error: str = "TransactionCanceledException") -> ClientError:
    return ClientError(
        {
            "Error": {"Code": error, "Message": "x"},
            "CancellationReasons": [{"Code": c} for c in codes],
        },
        "TransactWriteItems",
    )


def test_non_condition_cancellation_reraised(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)

    def boom(**kw: Any) -> Any:
        raise _cancel("None", "ThrottlingError", "None", "None", "None")

    table.meta.client.transact_write_items = boom
    with pytest.raises(ClientError):
        auth.redeem(code, "a", "1.2.3.4")


def _fails(table: Any, pk: str) -> int:
    item = table.get_item(Key={"pk": pk, "sk": "RATE"}).get("Item")
    return int(item["fails"]) if item else 0


def test_per_ip_limit_blocks_one_ip_only(auth: Auth, table: Any, clock: Clock) -> None:
    clock.ms = 1_700_000_000_000 // 600_000 * 600_000
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    for _ in range(10):
        with pytest.raises(AuthError) as e:
            auth.redeem("ZZZZZZ", "a", "9.9.9.9")
        assert e.value.code == "invalid_code"
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "9.9.9.9")
    assert e.value.code == "rate_limited"
    auth.redeem(code, "a", "8.8.8.8")
    window = clock.ms // 600_000
    item = table.get_item(Key={"pk": f"RATE#redeem-ip#9.9.9.9#{window}", "sk": "RATE"})["Item"]
    assert item["fails"] == 10
    assert "seq" not in item
    assert item["ttl"] == (window + 1) * 600 + 3600
    # the blocked attempt never reached the global tier (per-IP is checked first)
    assert _fails(table, f"RATE#redeem#{window}") == 10
    clock.ms += 600_000
    fresh, _ = auth.create_pairing_code(fid)
    auth.redeem(fresh, "a", "9.9.9.9")


def test_global_limit_across_ips(auth: Auth, table: Any, clock: Clock) -> None:
    clock.ms = 1_700_000_000_000 // 600_000 * 600_000
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    for n in range(50):
        with pytest.raises(AuthError) as e:
            auth.redeem("ZZZZZZ", "a", f"10.0.0.{n + 1}")
        assert e.value.code == "invalid_code"
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "7.7.7.7")
    assert e.value.code == "rate_limited"
    # the refused request refunded its per-IP slot
    assert _fails(table, f"RATE#redeem-ip#7.7.7.7#{clock.ms // 600_000}") == 0


def test_success_refunds_both_tiers(auth: Auth, table: Any, clock: Clock) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    window = clock.ms // 600_000
    with pytest.raises(AuthError):
        auth.redeem("ZZZZZZ", "a", "1.2.3.4")
    auth.redeem(code, "a", "1.2.3.4")
    assert _fails(table, f"RATE#redeem-ip#1.2.3.4#{window}") == 1
    assert _fails(table, f"RATE#redeem#{window}") == 1


def test_invalid_ip_buckets_as_unknown(auth: Auth, table: Any, clock: Clock) -> None:
    with pytest.raises(AuthError):
        auth.redeem("ZZZZZZ", "a", "not-an-ip")
    assert _fails(table, f"RATE#redeem-ip#unknown#{clock.ms // 600_000}") == 1


def test_limiter_error_fails_closed(auth: Auth, table: Any) -> None:
    def boom(**kw: Any) -> Any:
        raise ClientError({"Error": {"Code": "ProvisionedThroughputExceededException"}}, "x")

    table.update_item = boom
    with pytest.raises(AuthError) as e:
        auth.redeem("ABCDEF", "a", "1.2.3.4")
    assert e.value.code == "rate_limited"


def _spy_gets(table: Any) -> list[str]:
    seen: list[str] = []
    real = table.get_item

    def spy(**kw: Any) -> Any:
        seen.append(kw["Key"]["pk"])
        return real(**kw)

    table.get_item = spy
    return seen


@pytest.mark.parametrize("bad", ["A" * 3000, "ABCDE", "ABCD0E", "ABCDEß"])
def test_malformed_code_does_not_read_pair(auth: Auth, table: Any, bad: str) -> None:
    seen = _spy_gets(table)
    with pytest.raises(AuthError):
        auth.redeem(bad, "a", "1.2.3.4")
    assert seen == []


@pytest.mark.parametrize("bad", ["x", "A" * 44, "A" * 42 + "\ud800"])
def test_malformed_token_does_not_read_table(auth: Auth, table: Any, bad: str) -> None:
    seen = _spy_gets(table)
    with pytest.raises(AuthError):
        auth.authenticate(bad)
    assert seen == []


def test_refund_failure_after_success_still_returns_pairing(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code, _ = auth.create_pairing_code(fid)
    real = table.update_item

    def flaky(**kw: Any) -> Any:
        if kw["UpdateExpression"] == "ADD fails :m":
            raise EndpointConnectionError(endpoint_url="http://x")
        return real(**kw)

    table.update_item = flaky
    p = auth.redeem(code, "a", "1.2.3.4")
    assert auth.authenticate(p.token).device_id == p.device_id


def test_refund_on_missing_item_creates_nothing(auth: Auth, table: Any) -> None:
    auth._refund({"pk": "RATE#redeem#1", "sk": "RATE"})
    assert table.get_item(Key={"pk": "RATE#redeem#1", "sk": "RATE"}).get("Item") is None


def test_global_reserve_error_refunds_ip_slot(auth: Auth, table: Any, clock: Clock) -> None:
    real = table.update_item

    def fail_global(**kw: Any) -> Any:
        if (
            kw["Key"]["pk"].startswith("RATE#redeem#")
            and "ADD fails :one" in kw["UpdateExpression"]
        ):
            raise EndpointConnectionError(endpoint_url="http://x")
        return real(**kw)

    table.update_item = fail_global
    with pytest.raises(AuthError) as e:
        auth.redeem("ABCDEF", "a", "1.2.3.4")
    assert e.value.code == "rate_limited"
    assert _fails(table, f"RATE#redeem-ip#1.2.3.4#{clock.ms // 600_000}") == 0


def test_ip_normalisation(auth: Auth, table: Any, clock: Clock) -> None:
    w = clock.ms // 600_000
    for ip in ["9.9.9.9", "::ffff:9.9.9.9"]:
        with pytest.raises(AuthError):
            auth.redeem("ZZZZZZ", "a", ip)
    assert _fails(table, f"RATE#redeem-ip#9.9.9.9#{w}") == 2
    for ip in ["2001:db8:1:2::1", "2001:db8:1:2:ffff::9"]:
        with pytest.raises(AuthError):
            auth.redeem("ZZZZZZ", "a", ip)
    assert _fails(table, f"RATE#redeem-ip#2001:db8:1:2::/64#{w}") == 2
    with pytest.raises(AuthError):
        auth.redeem("ZZZZZZ", "a", "fe80::1%eth0")
    assert _fails(table, f"RATE#redeem-ip#fe80::/64#{w}") == 1
    with pytest.raises(AuthError):
        auth.redeem("ZZZZZZ", "a", "2002:0909:0909::1")  # 6to4 of 9.9.9.9
    assert _fails(table, f"RATE#redeem-ip#9.9.9.9#{w}") == 3


@pytest.mark.parametrize("name", ["\U0001f468‍\U0001f469‍\U0001f467 iPad", "❤️ Mum"])
def test_zwj_and_vs16_allowed_in_device_names(auth: Auth, name: str) -> None:
    code, _ = auth.create_pairing_code(auth.create_family())
    p = auth.redeem(code, name, "1.2.3.4")
    assert auth.authenticate(p.token).name == name


# Per-family keys on redeem ---------------------------------------------------------------------

FAMILY_KEY = "family-key-0123456789abcdefABCDEF"


def _audiokey(table: Any, fid: str, **attrs: Any) -> None:
    table.put_item(Item={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY", **attrs})


def _active(key: str = FAMILY_KEY, **extra: Any) -> dict[str, Any]:
    return {"state": "active", "audioKey": key, "keyId": key_id(key), **extra}


def _device(table: Any, fid: str, device_id: str) -> dict[str, Any]:
    return table.get_item(Key={"pk": f"FAMILY#{fid}", "sk": f"DEVICE#{device_id}"})["Item"]


def _code(auth: Auth, fid: str) -> str:
    return auth.create_pairing_code(fid)[0]


def _race(table: Any, *mutations: Any) -> list[int]:
    """Run one mutation just before each of the first transactions, as a concurrent writer would."""
    client = table.meta.client
    real = client.transact_write_items
    calls: list[int] = []

    def racing(**kw: Any) -> Any:
        if len(calls) < len(mutations):
            mutations[len(calls)]()
        calls.append(1)
        return real(**kw)

    client.transact_write_items = racing
    return calls


def test_redeem_returns_the_legacy_key_for_a_family_with_no_audiokey_item(
    auth: Auth, table: Any, clock: Clock
) -> None:
    fid = auth.create_family()
    p = auth.redeem(_code(auth, fid), "a", "1.2.3.4")
    assert p.audio_key == LEGACY_KEY
    dev = _device(table, fid, p.device_id)
    assert (dev["audioKeyId"], dev["audioKeyAt"], dev["lastSeenAt"]) == (
        key_id(LEGACY_KEY),
        clock.ms,
        clock.ms,
    )
    assert auth.authenticate(p.token).markers == DeviceMarkers(
        key_id(LEGACY_KEY), clock.ms, clock.ms
    )


def test_redeem_returns_the_family_key_and_records_its_id(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    _audiokey(table, fid, **_active())
    p = auth.redeem(_code(auth, fid), "a", "1.2.3.4")
    assert p.audio_key == FAMILY_KEY
    assert _device(table, fid, p.device_id)["audioKeyId"] == key_id(FAMILY_KEY)


def test_redeem_ignores_pending_fields_of_a_rotation(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    _audiokey(table, fid, **_active(pendingKey="p" * 43, pendingKeyId="a" * 64))
    assert auth.redeem(_code(auth, fid), "a", "1.2.3.4").audio_key == FAMILY_KEY


@pytest.mark.parametrize(
    "attrs",
    [
        {"keyedAtCreation": False, "pendingKey": "p" * 43, "pendingKeyId": "a" * 64},  # step 1
        {"keyedAtCreation": False},  # after ABORT of a first issue
    ],
)
def test_legacy_family_redeems_with_the_legacy_key_during_a_first_issue_and_after_abort(
    auth: Auth, table: Any, attrs: dict[str, Any]
) -> None:
    fid = auth.create_family()
    _audiokey(table, fid, **attrs)
    assert auth.redeem(_code(auth, fid), "a", "1.2.3.4").audio_key == LEGACY_KEY


def test_redeem_racing_the_first_promote_retries_once_and_gets_the_family_key(
    auth: Auth, table: Any
) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    calls = _race(table, lambda: _audiokey(table, fid, **_active()))
    p = auth.redeem(code, "a", "1.2.3.4")
    assert p.audio_key == FAMILY_KEY and len(calls) == 2
    assert _device(table, fid, p.device_id)["audioKeyId"] == key_id(FAMILY_KEY)


def test_redeem_racing_a_rotation_retries_once_with_the_new_key(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    _audiokey(table, fid, **_active())
    code = _code(auth, fid)
    new = "second-key-0123456789abcdefABCDEF"
    calls = _race(table, lambda: _audiokey(table, fid, **_active(new, previousKeyId="x" * 64)))
    assert auth.redeem(code, "a", "1.2.3.4").audio_key == new and len(calls) == 2


def test_redeem_stale_twice_is_busy_burns_no_code_and_refunds_the_slot(
    auth: Auth, table: Any
) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    k2, k3 = "key-two-0123456789abcdefABCDEF", "key-three-0123456789abcdefABCDEF"
    calls = _race(
        table,
        lambda: _audiokey(table, fid, **_active(k2)),
        lambda: _audiokey(table, fid, **_active(k3)),
    )
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "busy" and len(calls) == 2
    assert _fails(table, f"RATE#redeem#{auth._clock() // TEN_MIN_MS}") == 0
    assert table.get_item(Key={"pk": f"PAIR#{code}", "sk": "PAIR"})["Item"]["used"] is False
    assert auth.redeem(code, "a", "1.2.3.4").audio_key == k3  # nothing was consumed


def _pending_only_cancel() -> ClientError:
    err = _cancel("None", "None", "ConditionalCheckFailed", "None", "None")
    err.response["CancellationReasons"][2]["Item"] = {
        "pk": {"S": "FAMILY#x"},
        "sk": {"S": "AUDIOKEY"},
        "pendingKey": {"S": "p" * 43},
        "pendingKeyId": {"S": "a" * 64},
    }
    return err


def test_pending_only_all_old_item_retries_once_and_succeeds_with_the_legacy_key(
    auth: Auth, table: Any
) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    client = table.meta.client
    real = client.transact_write_items
    calls: list[int] = []

    def first_fails(**kw: Any) -> Any:
        calls.append(1)
        if len(calls) == 1:
            raise _pending_only_cancel()
        return real(**kw)

    client.transact_write_items = first_fails
    assert auth.redeem(code, "a", "1.2.3.4").audio_key == LEGACY_KEY and len(calls) == 2


def test_pending_only_all_old_item_failing_twice_is_busy(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)

    def always(**_: Any) -> Any:
        raise _pending_only_cancel()

    table.meta.client.transact_write_items = always
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "busy"


def test_audiokey_condition_passes_while_a_first_issue_has_only_pending_fields(
    auth: Auth, table: Any
) -> None:
    """The real condition, not a simulated cancellation: step 1 lands between read and write."""
    fid = auth.create_family()
    code = _code(auth, fid)
    pending = {"keyedAtCreation": False, "pendingKey": "p" * 43, "pendingKeyId": "a" * 64}
    calls = _race(table, lambda: _audiokey(table, fid, **pending))
    assert auth.redeem(code, "a", "1.2.3.4").audio_key == LEGACY_KEY and len(calls) == 1


def test_audiokey_condition_for_the_legacy_key_fails_after_a_promote(
    auth: Auth, table: Any
) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    _race(table, lambda: _audiokey(table, fid, **_active()))
    client = table.meta.client
    seen: list[ClientError] = []
    real = client.transact_write_items

    def capture(**kw: Any) -> Any:
        try:
            return real(**kw)
        except ClientError as e:
            seen.append(e)
            raise

    client.transact_write_items = capture
    auth.redeem(code, "a", "1.2.3.4")
    reasons = seen[0].response["CancellationReasons"]
    assert [r["Code"] for r in reasons] == [
        "None",
        "None",
        "ConditionalCheckFailed",
        "None",
        "None",
    ]
    assert reasons[2]["Item"]["state"] == {"S": "active"}  # ALL_OLD came back


@pytest.mark.parametrize("make", ["disabled_meta", "disabled_audiokey"])
def test_redeem_against_a_disabled_family_is_invalid_code(
    auth: Auth, table: Any, make: str
) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    if make == "disabled_meta":  # META only, as family-disable step 1 leaves it
        table.update_item(
            Key={"pk": f"FAMILY#{fid}", "sk": "META"},
            UpdateExpression="SET disabledAt = :t",
            ExpressionAttributeValues={":t": 1},
        )
    else:
        _audiokey(table, fid, **{**_active(), "state": "disabled"})
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "invalid_code"
    assert table.get_item(Key={"pk": f"PAIR#{code}", "sk": "PAIR"})["Item"]["used"] is False


def test_disabled_by_a_concurrent_disable_between_read_and_write_is_invalid_code(
    auth: Auth, table: Any
) -> None:
    fid = auth.create_family()
    _audiokey(table, fid, **_active())
    code = _code(auth, fid)
    calls = _race(table, lambda: _audiokey(table, fid, **{**_active(), "state": "disabled"}))
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "invalid_code" and len(calls) == 1  # classified, not retried


def test_transaction_conflict_retries_once_then_succeeds(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    client = table.meta.client
    real = client.transact_write_items
    calls: list[int] = []

    def conflict_once(**kw: Any) -> Any:
        calls.append(1)
        if len(calls) == 1:
            raise _cancel("None", "None", "None", "TransactionConflict", "None")
        return real(**kw)

    client.transact_write_items = conflict_once
    assert auth.redeem(code, "a", "1.2.3.4").audio_key == LEGACY_KEY and len(calls) == 2


def test_transaction_conflict_twice_is_busy_never_invalid_code(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)

    def conflict(**_: Any) -> Any:
        raise _cancel("None", "None", "None", "TransactionConflict", "None")

    table.meta.client.transact_write_items = conflict
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "busy"
    assert _fails(table, f"RATE#redeem#{auth._clock() // TEN_MIN_MS}") == 0  # refunded


def test_used_code_is_invalid_code_even_when_the_key_also_changed(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    auth.redeem(code, "a", "1.2.3.4")
    _audiokey(table, fid, **_active())
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "b", "1.2.3.4")
    assert e.value.code == "invalid_code"


def test_keyed_at_creation_family_without_a_key_is_busy_and_refunds(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    _audiokey(table, fid, keyedAtCreation=True)
    code = _code(auth, fid)
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "busy"
    assert _fails(table, f"RATE#redeem#{auth._clock() // TEN_MIN_MS}") == 0
    assert table.get_item(Key={"pk": f"PAIR#{code}", "sk": "PAIR"})["Item"]["used"] is False


def test_key_read_failure_burns_no_code(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)

    def boom() -> str:
        raise RuntimeError("ssm down")

    broken = Auth(table, clock=auth._clock, keys=FamilyKeys(table, boom))
    with pytest.raises(RuntimeError):
        broken.redeem(code, "a", "1.2.3.4")
    assert auth.redeem(code, "a", "1.2.3.4").audio_key == LEGACY_KEY


def test_redeem_without_any_key_source_raises(table: Any, clock: Clock) -> None:
    plain = Auth(table, clock=clock)  # no legacy key: retired
    fid = plain.create_family()
    code = _code(plain, fid)
    with pytest.raises(NoKeyError):
        plain.redeem(code, "a", "1.2.3.4")
    assert table.get_item(Key={"pk": f"PAIR#{code}", "sk": "PAIR"})["Item"]["used"] is False


def test_pending_fields_without_a_keyed_flag_redeem_with_the_legacy_key(
    auth: Auth, table: Any
) -> None:
    """current() treats an absent flag as legacy, so the redeem condition must too."""
    fid = auth.create_family()
    _audiokey(table, fid, pendingKey="p" * 43, pendingKeyId="a" * 64, liveKeyIds={"a" * 64})
    p = auth.redeem(_code(auth, fid), "a", "1.2.3.4")
    assert p.audio_key == LEGACY_KEY


def test_key_read_failure_refunds_the_rate_slot(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)

    def boom() -> str:
        raise RuntimeError("ssm down")

    broken = Auth(table, clock=auth._clock, keys=FamilyKeys(table, boom))
    for _ in range(12):  # more than the per-IP limit of 10
        with pytest.raises(RuntimeError):
            broken.redeem(code, "a", "1.2.3.4")
    window = auth._clock() // TEN_MIN_MS
    assert _fails(table, f"RATE#redeem#{window}") == 0
    assert _fails(table, f"RATE#redeem-ip#1.2.3.4#{window}") == 0
    assert auth.redeem(code, "a", "1.2.3.4").audio_key == LEGACY_KEY


def test_disabled_family_keeps_its_rate_slot(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    _audiokey(table, fid, **{**_active(), "state": "disabled"})
    with pytest.raises(AuthError):
        auth.redeem(code, "a", "1.2.3.4")
    assert _fails(table, f"RATE#redeem#{auth._clock() // TEN_MIN_MS}") == 1


# Conditions that pin the one predicate; rate slots; spent codes --------------------------------

P = {"pendingKey": "p" * 43, "pendingKeyId": "a" * 64}


def _seed_fails(table: Any, auth: Auth, ip: str = "1.2.3.4", n: int = 3) -> list[str]:
    window = auth._clock() // TEN_MIN_MS
    pks = [f"RATE#redeem-ip#{ip}#{window}", f"RATE#redeem#{window}"]
    for pk in pks:
        table.put_item(Item={"pk": pk, "sk": "RATE", "fails": n, "ttl": 2_000_000_000})
    return pks


def test_legacy_read_then_state_without_keyid_appears_is_busy_not_legacy(
    auth: Auth, table: Any
) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    calls = _race(table, lambda: _audiokey(table, fid, state="active", audioKey=FAMILY_KEY))
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "busy" and len(calls) == 1
    assert table.get_item(Key={"pk": f"PAIR#{code}", "sk": "PAIR"})["Item"]["used"] is False


def test_family_key_read_then_keyid_without_state_appears_is_busy(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    _audiokey(table, fid, **_active())
    code = _code(auth, fid)
    calls = _race(
        table,
        lambda: table.put_item(
            Item={
                "pk": f"FAMILY#{fid}",
                "sk": "AUDIOKEY",
                "audioKey": FAMILY_KEY,
                "keyId": key_id(FAMILY_KEY),
            }
        ),
    )
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "busy" and len(calls) == 1


def test_legacy_read_then_pending_state_appears_is_busy(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    _race(table, lambda: _audiokey(table, fid, state="pending", **P))
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "busy"


def test_keyed_at_creation_with_only_pending_fields_is_busy_on_redeem(
    auth: Auth, table: Any
) -> None:
    fid = auth.create_family()
    _audiokey(table, fid, keyedAtCreation=True, **P)
    code = _code(auth, fid)
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "busy"


def test_legacy_read_then_keyed_flag_true_appears_is_busy(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    _race(table, lambda: _audiokey(table, fid, keyedAtCreation=True, **P))
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "busy"


def test_busy_redeem_refunds_exactly_once(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    _audiokey(table, fid, keyedAtCreation=True)
    code = _code(auth, fid)
    pks = _seed_fails(table, auth)
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "busy"
    assert [_fails(table, pk) for pk in pks] == [3, 3]


def test_key_read_failure_refunds_exactly_once(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    pks = _seed_fails(table, auth)

    def boom() -> str:
        raise RuntimeError("ssm down")

    broken = Auth(table, clock=auth._clock, keys=FamilyKeys(table, boom))
    with pytest.raises(RuntimeError):
        broken.redeem(code, "a", "1.2.3.4")
    assert [_fails(table, pk) for pk in pks] == [3, 3]


def test_stale_twice_busy_refunds_exactly_once(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    pks = _seed_fails(table, auth)
    k2, k3 = "key-two-0123456789abcdefABCDEF", "key-three-0123456789abcdefABCDEF"
    _race(
        table,
        lambda: _audiokey(table, fid, **_active(k2)),
        lambda: _audiokey(table, fid, **_active(k3)),
    )
    with pytest.raises(AuthError):
        auth.redeem(code, "a", "1.2.3.4")
    assert [_fails(table, pk) for pk in pks] == [3, 3]


def test_a_used_code_for_a_busy_family_is_invalid_code_not_busy(auth: Auth, table: Any) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    auth.redeem(code, "a", "1.2.3.4")
    _audiokey(table, fid, keyedAtCreation=True)  # the family is now busy
    pks = _seed_fails(table, auth)
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "b", "1.2.3.4")
    assert e.value.code == "invalid_code"
    assert [_fails(table, pk) for pk in pks] == [4, 4]  # a failed attempt keeps its slot


def test_an_expired_code_for_a_busy_family_is_invalid_code_not_busy(
    auth: Auth, table: Any, clock: Clock
) -> None:
    fid = auth.create_family()
    code = _code(auth, fid)
    _audiokey(table, fid, keyedAtCreation=True)
    clock.ms += TEN_MIN_MS
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "invalid_code"


def test_pairing_repr_hides_the_token_and_key(auth: Auth) -> None:
    fid = auth.create_family()
    p = auth.redeem(_code(auth, fid), "a", "1.2.3.4")
    assert p.token not in repr(p) and LEGACY_KEY not in repr(p)


def test_a_code_that_expires_during_two_conflicts_is_invalid_code_not_busy(
    auth: Auth, table: Any, clock: Clock
) -> None:
    """n3: the spent-code check runs before the final `busy`, so a dead code is never retryable."""
    fid = auth.create_family()
    code = _code(auth, fid)

    def conflict(**_: Any) -> Any:
        clock.ms += TEN_MIN_MS  # the code runs out while we keep losing the race
        raise _cancel("None", "None", "None", "TransactionConflict", "None")

    table.meta.client.transact_write_items = conflict
    with pytest.raises(AuthError) as e:
        auth.redeem(code, "a", "1.2.3.4")
    assert e.value.code == "invalid_code"
