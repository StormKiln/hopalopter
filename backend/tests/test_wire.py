import json
from pathlib import Path

import pytest

from mwp.wire import Op, WireError, dump_op, format_ms, item_key, lww_key, parse_ms, parse_op

A = "a1b2c3d4-e5f6-4789-abcd-0123456789ab"
Z = "00000000-0000-4000-8000-000000000000"
F = "ffffffff-ffff-4fff-8fff-ffffffffffff"

# Swift goldens, verbatim (SyncOpTests.swift). Swift uses deviceId "d1"; the backend requires
# lowercase uuids, so backend versions substitute one. Parity is value-level (JSON-equal).
SWIFT_LISTEN = (
    '{"data":{"completedAt":"2026-12-07T19:00:00.000Z","deviceId":"d1","episodeId":"e1",'
    '"id":"a1b2c3d4-e5f6-4789-abcd-0123456789ab","profileId":"p1"},"type":"listen"}'
)
SWIFT_PROGRESS = (
    '{"data":{"deviceId":"d1","episodeId":"e1","positionSec":12.5,"profileId":"p1",'
    '"updatedAt":"2026-12-07T19:00:00.000Z"},"type":"progress"}'
)


def with_uuid(golden: str) -> str:
    return golden.replace('"deviceId":"d1"', f'"deviceId":"{Z}"')


LISTEN_GOLDEN = with_uuid(SWIFT_LISTEN)
PROGRESS_GOLDEN = with_uuid(SWIFT_PROGRESS)


def canon(op: Op) -> str:
    return json.dumps(dump_op(op), sort_keys=True, separators=(",", ":"))


def prog(ms: int = 1000, dev: str = A, pos: object = 1.0) -> Op:
    return Op(
        "progress",
        {
            "profileId": "p1",
            "episodeId": "e1",
            "positionSec": pos,
            "updatedAt": format_ms(ms),
            "deviceId": dev,
        },
    )


def test_golden_listen_roundtrip():
    out = dump_op(parse_op(json.loads(LISTEN_GOLDEN)))
    assert out == json.loads(LISTEN_GOLDEN)
    assert canon(parse_op(json.loads(LISTEN_GOLDEN))) == LISTEN_GOLDEN


def test_golden_progress_roundtrip():
    assert dump_op(parse_op(json.loads(PROGRESS_GOLDEN))) == json.loads(PROGRESS_GOLDEN)


def test_swift_goldens_differ_only_in_device_id():
    for swift, ours in [(SWIFT_LISTEN, LISTEN_GOLDEN), (SWIFT_PROGRESS, PROGRESS_GOLDEN)]:
        assert json.loads(swift)["data"]["deviceId"] == "d1"
        with pytest.raises(WireError):
            parse_op(json.loads(swift))
        parse_op(json.loads(ours))


def test_whole_number_position_value_preserved():
    for text in ["900", "900.0"]:
        out = dump_op(parse_op(json.loads(PROGRESS_GOLDEN.replace("12.5", text))))
        assert out["data"]["positionSec"] == 900


def test_huge_position_is_wire_error():
    for pos in [10**400, -(10**400), 1e400]:
        with pytest.raises(WireError):
            parse_op({"type": "progress", "data": {**dump_op(prog())["data"], "positionSec": pos}})


def test_parse_ms_exact_every_millisecond():
    for m in range(1000):
        x = f"2026-12-07T19:00:00.{m:03d}Z"
        assert parse_ms(x) % 1000 == m
        assert format_ms(parse_ms(x)) == x


def test_parse_ms_without_fraction():
    assert parse_ms("2026-12-07T19:00:00Z") % 1000 == 0


def test_rejects_offset_dates():
    with pytest.raises(WireError):
        parse_ms("2026-12-07T19:00:00.000+01:00")


def test_parse_ms_rejects_garbage():
    for bad in [
        "",
        "nope",
        "2026-12-07T19:00:00.1234567Z",
        "2026-12-07T19:00:00.1Z",
        "2026-12-07T19:00:00.12Z",
        "2026-12-07T19:00:00Z\n",
        "２０２６-12-07T19:00:00Z",
        "1969-12-31T23:59:59.999Z",
        5,
    ]:
        with pytest.raises(WireError):
            parse_ms(bad)  # type: ignore[arg-type]


def test_rejects_nan_and_negative_position():
    for pos in ["NaN", -1, float("nan"), float("inf"), True]:
        with pytest.raises(WireError):
            parse_op({"type": "progress", "data": dump_op(prog(pos=pos))["data"]})


def test_rejects_uppercase_uuid_device():
    with pytest.raises(WireError):
        parse_op(dump_op(prog(dev=A.upper())))


def test_rejects_missing_empty_and_bad_types():
    base = dump_op(prog())
    for key in base["data"]:
        d = {"type": "progress", "data": {k: v for k, v in base["data"].items() if k != key}}
        with pytest.raises(WireError):
            parse_op(d)
    with pytest.raises(WireError):
        parse_op({"type": "progress", "data": {**base["data"], "profileId": ""}})
    for bad in [None, [], {"type": "progress"}, {"type": "progress", "data": []}]:
        with pytest.raises(WireError):
            parse_op(bad)


def test_profile_validation_and_keys():
    data = {
        "id": "p1",
        "name": "Ada",
        "avatar": {"symbol": "star", "colorHex": "#FFAA00"},
        "sortOrder": 2,
        "updatedAt": "2026-12-07T19:00:00Z",
        "deviceId": A,
        "deleted": False,
    }
    op = parse_op({"type": "profile", "data": data})
    assert dump_op(op)["data"]["updatedAt"] == "2026-12-07T19:00:00.000Z"
    assert item_key(op) == "PROFILE#p1"
    assert lww_key(op) == f"{parse_ms('2026-12-07T19:00:00Z'):015d}#{A}"
    for bad in [{"sortOrder": 1.5}, {"sortOrder": True}, {"deleted": 0}, {"avatar": {}}]:
        with pytest.raises(WireError):
            parse_op({"type": "profile", "data": {**data, **bad}})


def test_profile_kind_is_kept_as_sent():
    for kind in ["kid", "grownUp"]:
        op = parse_op(prof(kind=kind))
        assert op.data["kind"] == kind
        assert dump_op(op)["data"]["kind"] == kind


def test_profile_without_a_kind_stays_without_one():
    """An older app build sends none; the backend does not invent one (clients read it as a kid)."""
    data = dump_op(parse_op(prof()))["data"]
    assert "kind" not in data
    assert dump_op(parse_op({"type": "profile", "data": data})) == dump_op(parse_op(prof()))


def test_profile_null_kind_is_the_same_as_none():
    assert "kind" not in dump_op(parse_op(prof(kind=None)))["data"]


@pytest.mark.parametrize("kind", ["teen", "KID", "grown-up", "x", "k" * 32, "\U0001f600"])
def test_profile_unknown_kind_is_accepted_and_kept(kind: str):
    """A value from a newer app build is stored as sent: this backend does not judge it."""
    assert dump_op(parse_op(prof(kind=kind)))["data"]["kind"] == kind


@pytest.mark.parametrize("kind", ["", "k" * 33, 7, 1.5, True, False, [], ["kid"], {}, "a\ud800b"])
def test_profile_malformed_kind_is_rejected(kind: object):
    with pytest.raises(WireError):
        parse_op(prof(kind=kind))


def test_profile_kind_does_not_change_keys_or_ordering():
    kid, grown = parse_op(prof(kind="kid")), parse_op(prof(kind="grownUp"))
    assert item_key(kid) == item_key(grown) == "PROFILE#p1"
    assert lww_key(kid) == lww_key(grown) == lww_key(parse_op(prof()))


PROFILE_FIXTURE = Path(__file__).parents[2] / "docs" / "sync-wire-fixtures" / "profile.json"


def test_profile_fixture_roundtrips_identically():
    fixture = json.loads(PROFILE_FIXTURE.read_text())
    assert len(fixture) == 2
    for obj in fixture:
        op = parse_op(obj)
        assert op.type == "profile"
        assert dump_op(op) == obj
        assert canon(op) == json.dumps(obj, sort_keys=True, separators=(",", ":"))
    assert [parse_op(o).data["kind"] for o in fixture] == ["kid", "grownUp"]


def test_state_and_listen_keys():
    state = parse_op(
        {
            "type": "state",
            "data": {
                "profileId": "p1",
                "lastEpisodeId": "e1",
                "updatedAt": format_ms(5),
                "deviceId": A,
            },
        }
    )
    assert item_key(state) == "STATE#p1"
    listen = parse_op(json.loads(LISTEN_GOLDEN))
    assert item_key(listen) == f"LISTEN#{listen.data['id']}"
    assert lww_key(listen) is None
    assert item_key(prog()) == "PROGRESS#p1#e1"


def test_lww_key_orders_ms_then_device():
    assert lww_key(prog(ms=1000, dev=A)) < lww_key(prog(ms=1001, dev=A))
    assert lww_key(prog(ms=1000, dev=Z)) < lww_key(prog(ms=1000, dev=F))
    assert lww_key(prog(ms=9)) < lww_key(prog(ms=10))  # zero padding, not lexical digits


def test_unknown_type_rejected():
    with pytest.raises(WireError):
        parse_op({"type": "bogus", "data": {}})


def prof(**over: object) -> dict:
    data = {
        "id": "p1",
        "name": "Ada",
        "avatar": {"symbol": "star", "colorHex": "#FFAA00"},
        "sortOrder": 2,
        "updatedAt": "2026-12-07T19:00:00.000Z",
        "deviceId": A,
        "deleted": False,
    }
    return {"type": "profile", "data": {**data, **over}}


def test_hash_in_ids_rejected_and_no_key_collision():
    a = Op("progress", {**prog().data, "profileId": "a#b", "episodeId": "c"})
    b = Op("progress", {**prog().data, "profileId": "a", "episodeId": "b#c"})
    with pytest.raises(WireError):
        parse_op(dump_op_unvalidated(a))
    with pytest.raises(WireError):
        parse_op(dump_op_unvalidated(b))
    with pytest.raises(WireError):
        parse_op(prof(id="a#b"))
    with pytest.raises(WireError):
        parse_op(
            {
                "type": "state",
                "data": {
                    "profileId": "p",
                    "lastEpisodeId": "e#",
                    "updatedAt": format_ms(1),
                    "deviceId": A,
                },
            }
        )


def dump_op_unvalidated(op: Op) -> dict:
    return {"type": op.type, "data": op.data}


def test_length_bounds():
    parse_op(prof(id="x" * 128, name="n" * 60, avatar={"symbol": "s" * 64, "colorHex": "#FFAA00"}))
    for bad in [
        {"id": "x" * 129},
        {"name": "n" * 61},
        {"avatar": {"symbol": "s" * 65, "colorHex": "#FFAA00"}},
    ]:
        with pytest.raises(WireError):
            parse_op(prof(**bad))
    with pytest.raises(WireError):
        parse_op({**LISTEN_OBJ, "data": {**LISTEN_OBJ["data"], "episodeId": "e" * 129}})


LISTEN_OBJ = json.loads(LISTEN_GOLDEN)


def test_color_hex_format():
    for ok in ["#FFAA00", "#ffaa0080"]:
        parse_op(prof(avatar={"symbol": "star", "colorHex": ok}))
    for bad in ["FFAA00", "#FFAA0", "#GGAA00", "#FFAA00\n", "red"]:
        with pytest.raises(WireError):
            parse_op(prof(avatar={"symbol": "star", "colorHex": bad}))


def test_sort_order_bounded_to_int32():
    for ok in [-(2**31), 2**31 - 1]:
        parse_op(prof(sortOrder=ok))
    for bad in [-(2**31) - 1, 2**31, 2**63]:
        with pytest.raises(WireError):
            parse_op(prof(sortOrder=bad))


@pytest.mark.parametrize("bad", ["a\ud800b", "\udfff", "x\udc00"])
def test_surrogates_rejected_in_every_string_field(bad: str):
    for fields in [
        {"id": bad},
        {"name": bad},
        {"avatar": {"symbol": bad, "colorHex": "#FFAA00"}},
    ]:
        with pytest.raises(WireError):
            parse_op(prof(**fields))
    for key in ["id", "profileId", "episodeId"]:
        with pytest.raises(WireError):
            parse_op({**LISTEN_OBJ, "data": {**LISTEN_OBJ["data"], key: bad}})
    with pytest.raises(WireError):
        parse_op(
            {
                "type": "state",
                "data": {
                    "profileId": "p",
                    "lastEpisodeId": bad,
                    "updatedAt": "2026-12-07T19:00:00Z",
                    "deviceId": A,
                },
            }
        )
    parse_op(prof(name="emoji \U0001f600 ok"))  # a real astral char is not a surrogate


# Shared with the Swift client (SyncOpTests): both decode and re-encode these ops identically.
FAVOURITE_FIXTURE = Path(__file__).parents[2] / "docs" / "sync-wire-fixtures" / "favourite.json"


def fav(
    ms: int = 1000, dev: str = A, on: object = True, profile: str = "p1", episode: str = "e1"
) -> Op:
    return Op(
        "favourite",
        {
            "profileId": profile,
            "episodeId": episode,
            "isFavourite": on,
            "updatedAt": format_ms(ms),
            "deviceId": dev,
        },
    )


def test_favourite_fixture_roundtrips_identically():
    fixture = json.loads(FAVOURITE_FIXTURE.read_text())
    assert len(fixture) == 2
    for obj in fixture:
        op = parse_op(obj)
        assert op.type == "favourite"
        assert dump_op(op) == obj
        assert canon(op) == json.dumps(obj, sort_keys=True, separators=(",", ":"))
    assert [parse_op(o).data["isFavourite"] for o in fixture] == [True, False]


def test_favourite_keys_and_lww():
    op = parse_op(dump_op(fav()))
    assert item_key(op) == "FAVOURITE#p1#e1"
    assert lww_key(op) == f"{1000:015d}#{A}"
    assert lww_key(fav(ms=1000, dev=Z)) < lww_key(fav(ms=1000, dev=F))
    assert lww_key(fav(ms=9)) < lww_key(fav(ms=10))
    # The heart state is not part of the ordering: an un-heart is an ordinary write.
    assert lww_key(fav(on=True)) == lww_key(fav(on=False))


def test_favourite_unheart_is_valid_and_preserved():
    assert dump_op(parse_op(dump_op(fav(on=False))))["data"]["isFavourite"] is False


@pytest.mark.parametrize("bad", [None, "true", 1, 0, "", [], {}])
def test_favourite_is_favourite_must_be_bool(bad: object):
    with pytest.raises(WireError):
        parse_op(dump_op_unvalidated(fav(on=bad)))


def test_favourite_missing_is_favourite_rejected():
    data = {k: v for k, v in fav().data.items() if k != "isFavourite"}
    with pytest.raises(WireError):
        parse_op({"type": "favourite", "data": data})


def test_favourite_missing_or_bad_other_fields_rejected():
    base = fav().data
    for key in base:
        with pytest.raises(WireError):
            parse_op({"type": "favourite", "data": {k: v for k, v in base.items() if k != key}})
    for bad in [{"deviceId": A.upper()}, {"updatedAt": "nope"}, {"profileId": ""}]:
        with pytest.raises(WireError):
            parse_op({"type": "favourite", "data": {**base, **bad}})


@pytest.mark.parametrize("field", ["profileId", "episodeId"])
def test_favourite_ids_reject_hash_and_overlong(field: str):
    def with_id(value: str) -> dict:
        return {"type": "favourite", "data": {**fav().data, field: value}}

    for bad in ["a#b", "x" * 129, "a\ud800b"]:
        with pytest.raises(WireError):
            parse_op(with_id(bad))
    parse_op(with_id("x" * 128))


def test_favourite_key_cannot_collide_across_profile_and_episode():
    a = fav(profile="a", episode="b")
    b = fav(profile="a", episode="c")
    assert item_key(a) != item_key(b)
