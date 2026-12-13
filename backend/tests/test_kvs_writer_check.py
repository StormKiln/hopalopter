"""scripts/kvs_writer_check.py: the sequence it runs, the one store it may touch, what it prints.

No AWS: the clients are stateful fakes (an ETag that moves on every write, like the real store).
The point of most tests is the guard (test store only), the cleanup and the output discipline: no
ARN, account id, ETag or key name ever reaches the output, even inside an AWS error message.
"""

from __future__ import annotations

import io
import re
import sys
from pathlib import Path
from typing import Any

import pytest
from botocore.exceptions import ClientError

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

import kvs_writer_check as kwc  # noqa: E402

ACCOUNT = "999988887777"
ARN = f"arn:aws:cloudfront::{ACCOUNT}:key-value-store/STORE-ID-MARKER"
LEAKS = (ACCOUNT, "arn:", "STORE-ID-MARKER", "ETAG-MARKER")


def err(code: str, status: int, op: str = "Op") -> ClientError:
    return ClientError(
        {
            "Error": {"Code": code, "Message": f"boom {ARN} {ACCOUNT}"},
            "ResponseMetadata": {"HTTPStatusCode": status},
        },
        op,
    )


class FakeCloudFront:
    def __init__(self) -> None:
        self.described: list[str] = []

    def describe_key_value_store(self, Name: str) -> dict[str, Any]:  # noqa: N803
        self.described.append(Name)
        return {"KeyValueStore": {"ARN": ARN, "Name": Name}}


class FakeKvs:
    def __init__(self) -> None:
        self.items: dict[str, str] = {"audio-key": "legacy"}
        self.etag = 1
        self.calls: list[tuple[str, str]] = []
        self.missing_delete: Exception | None = err("ResourceNotFoundException", 404)
        self.stale_put_error: Exception | None = err("ConflictException", 409)
        self.fail: dict[str, Exception] = {}
        self.arns: set[str] = set()

    def _check(self, op: str, kw: dict[str, Any]) -> None:
        self.arns.add(kw["KvsARN"])
        self.calls.append((op, kw["Key"]))
        if op in self.fail:
            raise self.fail[op]

    def describe_key_value_store(self, KvsARN: str) -> dict[str, Any]:  # noqa: N803
        self.arns.add(KvsARN)
        return {"ETag": f"ETAG-MARKER-{self.etag}"}

    def _stale(self, kw: dict[str, Any]) -> bool:
        return kw["IfMatch"] != f"ETAG-MARKER-{self.etag}"

    def put_key(self, **kw: Any) -> None:
        self._check("put", kw)
        if self._stale(kw):
            if self.stale_put_error is None:  # the service accepts it
                self.items[kw["Key"]] = kw["Value"]
                self.etag += 1
                return
            raise self.stale_put_error
        self.items[kw["Key"]] = kw["Value"]
        self.etag += 1

    def delete_key(self, **kw: Any) -> None:
        self._check("delete", kw)
        if self._stale(kw):
            raise err("ConflictException", 409)
        if kw["Key"] not in self.items:
            if self.missing_delete is not None:
                raise self.missing_delete
            return
        del self.items[kw["Key"]]
        self.etag += 1

    def list_keys(self, **kw: Any) -> dict[str, Any]:
        self._check("list", {"KvsARN": kw["KvsARN"], "Key": ""})
        return {"Items": [{"Key": k, "Value": v} for k, v in self.items.items()]}


def run(
    kvs: FakeKvs, cf: FakeCloudFront | None = None, store: str = kwc.TEST_STORE
) -> tuple[bool, str]:
    out = io.StringIO()
    ok = kwc.run(kvs, cf or FakeCloudFront(), store, out)
    return ok, out.getvalue()


def lines(text: str) -> dict[str, str]:
    return {
        m[1]: m[2]
        for line in text.splitlines()
        if (m := re.match(r"(?:ok|FAIL) (\w)\b[^:]*: (.*)", line))
    }


def test_the_whole_sequence_passes_and_leaves_the_store_as_it_was() -> None:
    kvs = FakeKvs()
    ok, text = run(kvs)
    assert ok, text
    assert kvs.items == {"audio-key": "legacy"}
    got = lines(text)
    assert set(got) == set("abcdefg")
    assert (
        "ResourceNotFoundException" in got["d"]
        and "HTTP 404" in got["d"]
        and "writer.delete ok" in got["d"]
    )
    assert "ConflictException" in got["f"] and "HTTP 409" in got["f"]
    assert all(line.startswith(("ok ", "FAIL ")) for line in text.splitlines())


def test_the_name_written_is_random_hashed_shaped_and_new_each_run() -> None:
    first, second = FakeKvs(), FakeKvs()
    run(first)
    run(second)
    names = {k for c in (first, second) for _, k in c.calls if k.startswith("k-")}
    assert len(names) == 4  # two fresh names per run
    assert all(re.fullmatch(r"k-[0-9a-f]{64}", n) for n in names)


def test_the_legacy_entry_is_never_written_or_deleted() -> None:
    kvs = FakeKvs()
    run(kvs)
    assert not [c for c in kvs.calls if c[1] == "audio-key"]


@pytest.mark.parametrize("store", ["mwp-audio-keys", "other", "", "mwp-audio-keys-test2"])
def test_any_store_but_the_test_store_is_refused_before_any_aws_call(store: str) -> None:
    kvs, cf = FakeKvs(), FakeCloudFront()
    with pytest.raises(kwc.RefusedError):
        run(kvs, cf, store)
    assert kvs.calls == [] and cf.described == []


def test_the_test_store_is_the_one_looked_up() -> None:
    cf = FakeCloudFront()
    run(FakeKvs(), cf)
    assert set(cf.described) == {"mwp-audio-keys-test"}


def test_a_service_that_answers_success_for_a_missing_delete_is_reported() -> None:
    kvs = FakeKvs()
    kvs.missing_delete = None
    ok, text = run(kvs)
    assert ok and "service answered success" in lines(text)["d"]


def test_a_412_for_the_stale_etag_is_reported_as_such() -> None:
    kvs = FakeKvs()
    kvs.stale_put_error = err("PreconditionFailed", 412)
    ok, text = run(kvs)
    assert ok and "PreconditionFailed" in lines(text)["f"] and "HTTP 412" in lines(text)["f"]


def test_a_stale_etag_the_service_accepts_is_reported_and_the_name_removed() -> None:
    kvs = FakeKvs()
    kvs.stale_put_error = None
    ok, text = run(kvs)
    assert ok and "success" in lines(text)["f"]
    assert kvs.items == {"audio-key": "legacy"}


def test_a_failed_put_stops_the_sequence_but_still_cleans_up() -> None:
    kvs = FakeKvs()
    kvs.fail = {"put": err("AccessDeniedException", 403)}
    ok, text = run(kvs)
    assert not ok
    got = lines(text)
    assert "AccessDeniedException" in got["a"] and "g" in got and set(got) <= set("agb")
    assert [c for c in kvs.calls if c[0] == "delete"], "cleanup still deleted both names"


def test_cleanup_runs_when_a_step_raises_something_unexpected() -> None:
    kvs = FakeKvs()
    real = kvs.list_keys
    calls = {"n": 0}

    def boom(**kw: Any) -> dict[str, Any]:
        calls["n"] += 1
        if calls["n"] == 1:
            raise KeyboardInterrupt
        return real(**kw)

    kvs.list_keys = boom  # type: ignore[method-assign]
    with pytest.raises(KeyboardInterrupt):
        run(kvs)
    assert kvs.items == {"audio-key": "legacy"}, "the put name was deleted in the finally"


def test_a_failing_cleanup_is_a_failure() -> None:
    kvs = FakeKvs()

    def only_after_put(**kw: Any) -> None:
        # the sequence's own deletes work; the final cleanup's do not
        if sum(1 for c in kvs.calls if c[0] == "delete") >= 3:
            raise err("AccessDeniedException", 403)
        FakeKvs.delete_key(kvs, **kw)

    kvs.delete_key = only_after_put  # type: ignore[method-assign]
    kvs.missing_delete = err("ResourceNotFoundException", 404)
    ok, text = run(kvs)
    assert not ok and text.splitlines()[-1].startswith("FAIL g")


def test_a_name_that_survives_cleanup_is_a_failure() -> None:
    kvs = FakeKvs()
    real_delete = kvs.delete_key
    kvs.stale_put_error = None  # the second name is written ...

    def swallow_second(**kw: Any) -> None:
        if kw["Key"] != "audio-key" and sum(1 for c in kvs.calls if c[0] == "delete") >= 3:
            return  # ... and a delete that does nothing leaves it
        real_delete(**kw)

    kvs.delete_key = swallow_second  # type: ignore[method-assign]
    ok, text = run(kvs)
    assert not ok and "still in the store" in text


def test_an_unfound_store_is_a_failure_with_the_code_only() -> None:
    class NoStore(FakeCloudFront):
        def describe_key_value_store(self, Name: str) -> dict[str, Any]:  # noqa: N803
            raise err("EntityNotFound", 404)

    kvs = FakeKvs()
    ok, text = run(kvs, NoStore())
    assert not ok and "EntityNotFound" in text and kvs.items == {"audio-key": "legacy"}


@pytest.mark.parametrize(
    "fail_op", [None, "put", "delete", "list"], ids=["none", "put", "delete", "list"]
)
def test_no_arn_account_etag_or_name_reaches_the_output(fail_op: str | None) -> None:
    kvs = FakeKvs()
    kvs.missing_delete = err("SomeError", 500)
    kvs.stale_put_error = err("OtherError", 500)
    if fail_op:
        kvs.fail = {fail_op: err("AccessDeniedException", 403)}
    _, text = run(kvs)
    for leak in LEAKS:
        assert leak not in text
    assert not re.search(r"k-[0-9a-f]{64}|\d{12}", text)


def test_main_needs_aws_profile(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.delenv("AWS_PROFILE", raising=False)
    assert kwc.main() == 2
    assert "AWS_PROFILE" in capsys.readouterr().err


def test_the_script_uses_the_real_writer_not_a_copy() -> None:
    from mwp.edgekeys import KvsEdgeKeys

    assert kwc.KvsEdgeKeys is KvsEdgeKeys
    assert kwc.TEST_STORE == "mwp-audio-keys-test"
