from typing import Any

import pytest
from botocore.exceptions import ClientError

from mwp.repo import FamilyNotFoundError, Repo
from mwp.wire import Op, dump_op

LOW = "00000000-0000-4000-8000-000000000000"
HIGH = "ffffffff-ffff-4fff-8fff-ffffffffffff"
FAM = "fam1"


def prog(ms: int, dev: str = LOW, pos: float = 1.0, ep: str = "e1") -> Op:
    return Op(
        "progress",
        {
            "profileId": "p1",
            "episodeId": ep,
            "positionSec": pos,
            "updatedAt": f"2026-12-07T19:00:{ms // 1000:02d}.{ms % 1000:03d}Z",
            "deviceId": dev,
        },
    )


def listen(i: str = "a1b2c3d4-e5f6-4789-abcd-0123456789ab") -> Op:
    return Op(
        "listen",
        {
            "id": i,
            "profileId": "p1",
            "episodeId": "e1",
            "completedAt": "2026-12-07T19:00:00.000Z",
            "deviceId": LOW,
        },
    )


def stored_pos(repo: Repo, fam: str) -> float:
    ops, _, _ = repo.changes_since(fam, 0)
    return ops[-1].data["positionSec"]


def test_newer_progress_wins_older_ignored(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    assert repo.apply(FAM, prog(2000, pos=20.0)) is True
    assert repo.apply(FAM, prog(1000, pos=10.0)) is False
    assert stored_pos(repo, FAM) == 20.0
    assert repo.apply(FAM, prog(3000, pos=30.0)) is True
    assert stored_pos(repo, FAM) == 30.0


def test_equal_ms_greater_device_wins_any_order(repo: Repo) -> None:
    repo.create_family("a", 0)
    repo.create_family("b", 0)
    low, high = prog(1000, LOW, 1.0), prog(1000, HIGH, 2.0)
    assert repo.apply("a", low) is True
    assert repo.apply("a", high) is True
    assert repo.apply("b", high) is True
    assert repo.apply("b", low) is False
    assert stored_pos(repo, "a") == stored_pos(repo, "b") == 2.0


def test_full_tie_keeps_existing(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    assert repo.apply(FAM, prog(1000, LOW, 1.0)) is True
    assert repo.apply(FAM, prog(1000, LOW, 9.0)) is False
    assert stored_pos(repo, FAM) == 1.0


def test_listen_idempotent(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    ev = listen()
    assert repo.apply(FAM, ev)
    assert not repo.apply(FAM, ev)


def test_changes_since_pages_in_seq_order(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    ops = [prog(1000, ep="e1"), prog(1000, ep="e2"), prog(1000, ep="e3")]
    for op in ops:
        assert repo.apply(FAM, op)
    page1, cur1, more1 = repo.changes_since(FAM, 0, limit=2)
    assert [dump_op(o) for o in page1] == [dump_op(o) for o in ops[:2]]
    assert more1 is True
    page2, cur2, more2 = repo.changes_since(FAM, cur1, limit=2)
    assert [dump_op(o) for o in page2] == [dump_op(ops[2])]
    assert more2 is False
    assert cur2 > cur1 > 0


def test_exact_page_has_more_false(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    repo.apply(FAM, prog(1000, ep="e1"))
    repo.apply(FAM, prog(1000, ep="e2"))
    page, _, more = repo.changes_since(FAM, 0, limit=2)
    assert len(page) == 2
    assert more is False


def test_empty_feed_keeps_cursor(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    assert repo.changes_since(FAM, 7) == ([], 7, False)


def test_noop_replay_adds_no_changes(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    batch = [prog(1000, ep="e1"), listen()]
    for op in batch:
        repo.apply(FAM, op)
    _, cursor, _ = repo.changes_since(FAM, 0)
    for op in batch:
        assert repo.apply(FAM, op) is False
    assert repo.changes_since(FAM, cursor) == ([], cursor, False)


def test_families_isolated(repo: Repo) -> None:
    repo.create_family("A", 0)
    repo.create_family("B", 0)
    repo.apply("A", prog(1000))
    assert repo.changes_since("B", 0) == ([], 0, False)
    assert len(repo.changes_since("A", 0)[0]) == 1


def test_apply_unknown_family_raises(repo: Repo) -> None:
    with pytest.raises(FamilyNotFoundError):
        repo.apply("nope", prog(1000))


def test_updated_item_appears_once_at_new_seq(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    assert repo.apply(FAM, prog(1000, pos=1.0))
    _, cursor, _ = repo.changes_since(FAM, 0)
    assert repo.apply(FAM, prog(2000, pos=2.0))
    ops, _, _ = repo.changes_since(FAM, cursor)
    assert [o.data["positionSec"] for o in ops] == [2.0]
    ops, _, _ = repo.changes_since(FAM, 0)
    assert [o.data["positionSec"] for o in ops] == [2.0]


def fav(ms: int, dev: str = LOW, on: bool = True, ep: str = "e1", profile: str = "p1") -> Op:
    return Op(
        "favourite",
        {
            "profileId": profile,
            "episodeId": ep,
            "isFavourite": on,
            "updatedAt": f"2026-12-07T19:00:{ms // 1000:02d}.{ms % 1000:03d}Z",
            "deviceId": dev,
        },
    )


def stored_fav(repo: Repo, fam: str, ep: str = "e1") -> bool:
    ops, _, _ = repo.changes_since(fam, 0)
    (op,) = [o for o in ops if o.type == "favourite" and o.data["episodeId"] == ep]
    return op.data["isFavourite"]


def test_favourite_later_wins_and_unheart_is_a_write(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    assert repo.apply(FAM, fav(2000, on=True)) is True
    assert repo.apply(FAM, fav(1000, on=False)) is False  # older un-heart loses
    assert stored_fav(repo, FAM) is True
    assert repo.apply(FAM, fav(3000, on=False)) is True  # newer un-heart wins, not a delete
    assert stored_fav(repo, FAM) is False
    assert repo.apply(FAM, fav(4000, on=True)) is True
    assert stored_fav(repo, FAM) is True


def test_favourite_equal_ms_greater_device_wins_any_order(repo: Repo) -> None:
    repo.create_family("a", 0)
    repo.create_family("b", 0)
    low, high = fav(1000, LOW, on=True), fav(1000, HIGH, on=False)
    assert repo.apply("a", low) is True
    assert repo.apply("a", high) is True
    assert repo.apply("b", high) is True
    assert repo.apply("b", low) is False
    assert stored_fav(repo, "a") is stored_fav(repo, "b") is False


def test_favourite_replay_is_noop(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    op = fav(1000)
    assert repo.apply(FAM, op) is True
    _, cursor, _ = repo.changes_since(FAM, 0)
    assert repo.apply(FAM, op) is False
    assert repo.changes_since(FAM, cursor) == ([], cursor, False)


def test_favourite_keyed_per_profile_and_episode(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    for op in [fav(1000), fav(1000, profile="p2"), fav(1000, ep="e2")]:
        assert repo.apply(FAM, op) is True
    assert len(repo.changes_since(FAM, 0)[0]) == 3


def test_favourite_and_progress_do_not_collide(repo: Repo) -> None:
    repo.create_family(FAM, 0)
    assert repo.apply(FAM, prog(1000)) is True
    assert repo.apply(FAM, fav(1000)) is True
    assert {o.type for o in repo.changes_since(FAM, 0)[0]} == {"progress", "favourite"}


def _conflict() -> ClientError:
    return ClientError(
        {"Error": {"Code": "TransactionConflictException", "Message": "x"}}, "UpdateItem"
    )


def test_next_seq_retries_a_transaction_conflict_twice(
    table: Any, repo: Repo, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A redeem's transaction includes META, and DynamoDB rejects a plain write to it meanwhile."""
    repo.create_family(FAM, 1)
    sleeps: list[float] = []
    monkeypatch.setattr("mwp.repo.time.sleep", sleeps.append)
    real = table.update_item
    calls: list[int] = []

    def flaky(**kw: Any) -> Any:
        calls.append(1)
        if len(calls) <= 2:
            raise _conflict()
        return real(**kw)

    table.update_item = flaky
    assert repo.apply(FAM, prog(1000)) is True
    assert len(calls) == 3 and len(sleeps) == 2 and all(0 < s <= 0.2 for s in sleeps)


def test_next_seq_gives_up_after_two_retries(
    table: Any, repo: Repo, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo.create_family(FAM, 1)
    monkeypatch.setattr("mwp.repo.time.sleep", lambda _s: None)
    calls: list[int] = []

    def always(**_: Any) -> Any:
        calls.append(1)
        raise _conflict()

    table.update_item = always
    with pytest.raises(ClientError):
        repo.apply(FAM, prog(1000))
    assert len(calls) == 3


def test_next_seq_does_not_retry_other_errors(
    table: Any, repo: Repo, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo.create_family(FAM, 1)
    monkeypatch.setattr("mwp.repo.time.sleep", lambda _s: None)
    calls: list[int] = []

    def throttled(**_: Any) -> Any:
        calls.append(1)
        raise ClientError({"Error": {"Code": "ThrottlingException", "Message": "x"}}, "UpdateItem")

    table.update_item = throttled
    with pytest.raises(ClientError):
        repo.apply(FAM, prog(1000))
    assert len(calls) == 1
