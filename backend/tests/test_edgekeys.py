from typing import Any

import pytest
from botocore.exceptions import ClientError

from mwp.audiokeys import key_id, kvs_name
from mwp.edgekeys import EdgeKeyError, FakeEdgeKeys, KvsEdgeKeys, LocalEdgeKeys

ARN = "store-arn-placeholder-with-account-marker-ACCT"  # stands in for the real ARN
NAME_A = kvs_name(key_id("a" * 43))
NAME_B = kvs_name(key_id("b" * 43))


def err(code: str, op: str = "Op", message: str | None = None) -> ClientError:
    return ClientError({"Error": {"Code": code, "Message": message or f"boom {ARN}"}}, op)


class StubCloudFront:
    def __init__(self, fail: Exception | None = None) -> None:
        self.names: list[str] = []
        self.fail = fail

    def describe_key_value_store(self, Name: str) -> dict[str, Any]:  # noqa: N803
        self.names.append(Name)
        if self.fail:
            raise self.fail
        return {"KeyValueStore": {"ARN": ARN, "Name": Name}}


class StubKvs:
    """The key-value-store data plane: an ETag that moves on every write, like the real one."""

    def __init__(self) -> None:
        self.items: dict[str, str] = {"audio-key": "legacy"}
        self.etag = 1
        self.calls: list[tuple[str, Any]] = []
        self.describe_error: Exception | None = None
        self.conflicts = 0  # raise ConflictException on this many writes
        self.page = 2

    def describe_key_value_store(self, KvsARN: str) -> dict[str, Any]:  # noqa: N803
        self.calls.append(("describe", KvsARN))
        if self.describe_error:
            raise self.describe_error
        return {"ETag": f"e{self.etag}"}

    def _write(self, op: str, kwargs: dict[str, Any]) -> None:
        self.calls.append((op, kwargs["Key"]))
        assert kwargs["KvsARN"] == ARN
        if self.conflicts:
            self.conflicts -= 1
            raise err("ConflictException", op)
        assert kwargs["IfMatch"] == f"e{self.etag}"  # a stale ETag would be a conflict
        self.etag += 1

    def put_key(self, **kw: Any) -> None:
        self._write("put", kw)
        assert kw["Value"] == "1"
        self.items[kw["Key"]] = kw["Value"]

    def delete_key(self, **kw: Any) -> None:
        self._write("delete", kw)
        if kw["Key"] not in self.items:
            raise err("ResourceNotFoundException", "DeleteKey")
        del self.items[kw["Key"]]

    def list_keys(self, **kw: Any) -> dict[str, Any]:
        keys = sorted(self.items)
        start = int(kw.get("NextToken", 0))
        out: dict[str, Any] = {
            "Items": [{"Key": k, "Value": "1"} for k in keys[start:][: self.page]]
        }
        if start + self.page < len(keys):
            out["NextToken"] = str(start + self.page)
        return out


@pytest.fixture
def kvs() -> StubKvs:
    return StubKvs()


@pytest.fixture
def edge(kvs: StubKvs, monkeypatch: pytest.MonkeyPatch) -> KvsEdgeKeys:
    monkeypatch.setattr("mwp.edgekeys.time.sleep", lambda _s: None)
    return KvsEdgeKeys(kvs, StubCloudFront())


def test_put_writes_the_hashed_name_with_value_1_using_the_current_etag(
    edge: KvsEdgeKeys, kvs: StubKvs
) -> None:
    edge.put(NAME_A)
    assert kvs.items[NAME_A] == "1"
    assert [c[0] for c in kvs.calls] == ["describe", "put"]


def test_the_store_arn_is_found_by_name_once(kvs: StubKvs) -> None:
    cf = StubCloudFront()
    edge = KvsEdgeKeys(kvs, cf)
    edge.put(NAME_A)
    edge.put(NAME_B)
    assert cf.names == ["mwp-audio-keys"]


@pytest.mark.parametrize("name", ["audio-key", "k-abc", "k-" + "G" * 64, "k-" + "a" * 63, ""])
def test_only_hashed_family_names_can_be_written_or_deleted(
    edge: KvsEdgeKeys, kvs: StubKvs, name: str
) -> None:
    """The legacy `audio-key` entry is Terraform's: this CLI must never touch it."""
    with pytest.raises(ValueError):
        edge.put(name)
    with pytest.raises(ValueError):
        edge.delete(name)
    assert kvs.items == {"audio-key": "legacy"} and kvs.calls == []


def test_put_retries_a_conflict_with_a_fresh_etag_up_to_five_times(
    edge: KvsEdgeKeys, kvs: StubKvs
) -> None:
    kvs.conflicts = 5
    edge.put(NAME_A)
    assert [c[0] for c in kvs.calls].count("describe") == 6  # a fresh ETag for every attempt
    assert NAME_A in kvs.items


def test_put_gives_up_after_five_retries(edge: KvsEdgeKeys, kvs: StubKvs) -> None:
    kvs.conflicts = 6
    with pytest.raises(EdgeKeyError):
        edge.put(NAME_A)
    assert NAME_A not in kvs.items


def test_a_412_precondition_failure_is_retried_like_a_conflict(
    edge: KvsEdgeKeys, kvs: StubKvs
) -> None:
    real = kvs.put_key
    n = [0]

    def once(**kw: Any) -> None:
        n[0] += 1
        if n[0] == 1:
            raise ClientError(
                {
                    "Error": {"Code": "412", "Message": "x"},
                    "ResponseMetadata": {"HTTPStatusCode": 412},
                },
                "PutKey",
            )
        real(**kw)

    kvs.put_key = once  # type: ignore[method-assign]
    edge.put(NAME_A)
    assert NAME_A in kvs.items


def test_delete_removes_the_name(edge: KvsEdgeKeys, kvs: StubKvs) -> None:
    edge.put(NAME_A)
    edge.delete(NAME_A)
    assert NAME_A not in kvs.items and "audio-key" in kvs.items


def test_delete_of_a_missing_key_is_success_once_the_store_is_proved(
    edge: KvsEdgeKeys, kvs: StubKvs
) -> None:
    edge.delete(NAME_A)  # ResourceNotFound for the key; the store described fine
    assert [c[0] for c in kvs.calls] == ["describe", "delete"]


def test_delete_against_a_missing_store_fails(edge: KvsEdgeKeys, kvs: StubKvs) -> None:
    kvs.describe_error = err("ResourceNotFoundException", "DescribeKeyValueStore")
    with pytest.raises(EdgeKeyError):
        edge.delete(NAME_A)
    assert [c[0] for c in kvs.calls] == ["describe"]  # never reached the delete


def test_a_missing_store_by_name_fails_for_every_operation(kvs: StubKvs) -> None:
    edge = KvsEdgeKeys(kvs, StubCloudFront(fail=err("ResourceNotFoundException")))
    for op in (lambda: edge.put(NAME_A), lambda: edge.delete(NAME_A), edge.names):
        with pytest.raises(EdgeKeyError):
            op()


def test_names_pages_and_returns_only_family_names(edge: KvsEdgeKeys, kvs: StubKvs) -> None:
    for name in (NAME_A, NAME_B, kvs_name(key_id("c" * 43))):
        edge.put(name)
    kvs.items["k-not-hashed-but-prefixed"] = "1"
    assert edge.names() == {NAME_A, NAME_B, kvs_name(key_id("c" * 43)), "k-not-hashed-but-prefixed"}
    assert "audio-key" not in edge.names()


def test_errors_carry_only_the_class_name_never_the_arn(edge: KvsEdgeKeys, kvs: StubKvs) -> None:
    kvs.describe_error = err("AccessDeniedException", "DescribeKeyValueStore")

    def denied(**_: Any) -> Any:
        raise err("AccessDeniedException", "ListKeys")

    kvs.list_keys = denied  # type: ignore[method-assign]
    for op in (lambda: edge.put(NAME_A), lambda: edge.delete(NAME_A), edge.names):
        with pytest.raises(EdgeKeyError) as e:
            op()
        text = f"{e.value} {e.value!r}"
        assert "ClientError" in text and "AccessDeniedException" in text
        assert ARN not in text and "ACCT" not in text
        assert e.value.__cause__ is None and e.value.__suppress_context__  # no chained message


def test_fake_records_calls_and_holds_names() -> None:
    fake = FakeEdgeKeys()
    fake.put(NAME_A)
    fake.put(NAME_B)
    fake.delete(NAME_A)
    fake.delete(NAME_A)  # a missing name is fine
    assert fake.names() == {NAME_B}
    assert fake.calls == [("put", NAME_A), ("put", NAME_B), ("delete", NAME_A), ("delete", NAME_A)]


def test_fake_names_can_run_a_hook_after_the_snapshot() -> None:
    fake = FakeEdgeKeys()
    fake.after_names = lambda: fake.put(NAME_B)
    assert fake.names() == set()
    assert fake.names() == {NAME_B}


def test_fake_can_fail_a_put() -> None:
    fake = FakeEdgeKeys()
    fake.fail_on = {"put": EdgeKeyError("put failed: ClientError")}
    with pytest.raises(EdgeKeyError):
        fake.put(NAME_A)
    assert fake.names() == set()


def test_local_edge_keys_is_a_no_op() -> None:
    local = LocalEdgeKeys()
    local.put(NAME_A)
    local.delete(NAME_A)
    assert local.names() == set() and local.reconcilable is False
