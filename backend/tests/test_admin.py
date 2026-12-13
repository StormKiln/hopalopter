import json
import logging
import re
import urllib.parse
from typing import Any

import pytest

from mwp import admin, edgeprobe
from mwp.audiokeys import FamilyKeys, kvs_name
from mwp.auth import Auth, AuthError
from mwp.edgekeys import EdgeKeyError, FakeEdgeKeys, LocalEdgeKeys

CODE_RE = re.compile(r"mwp://pair\?code=([A-Z2-9]{6})&api=(\S+)")
# before the fixtures replace them
REAL_EDGE_KEYS, REAL_PROBE = admin._edge_keys, admin._probe
REAL_MAKE_PROBE = edgeprobe.make_probe
API = "https://abc123.execute-api.us-east-1.amazonaws.com/"
UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}")


def _redeemer(table: Any) -> Auth:
    """An Auth that can redeem for the existing, un-keyed family (it is served the legacy key)."""
    return Auth(table, keys=FamilyKeys(table, lambda: "legacy-key-0123456789abcdef"))


@pytest.fixture(autouse=True)
def api_url(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("MWP_API_URL", API)


class Edge:
    """The admin CLI's KVS and CDN, faked: statuses the probe returns, and the keys it was asked."""

    def __init__(self) -> None:
        self.keys = FakeEdgeKeys()
        self.probed: list[str] = []
        self.status = 200

    def probe(self, key: str) -> int:
        self.probed.append(key)
        return self.status


@pytest.fixture(autouse=True)
def edge(monkeypatch: pytest.MonkeyPatch) -> Edge:
    e = Edge()
    monkeypatch.setattr(admin, "_edge_keys", lambda: e.keys)
    monkeypatch.setattr(admin, "_probe", lambda: e.probe)
    monkeypatch.setattr(admin.time, "sleep", lambda _s: None)
    return e


def _create(capsys: pytest.CaptureFixture[str]) -> tuple[str, str, str]:
    assert admin.main(["family-create"]) == 0
    out = capsys.readouterr().out
    m = CODE_RE.search(out)
    assert m, out
    fid = UUID_RE.search(out)
    assert fid, out
    return fid.group(0), m.group(1), out


def test_family_create_prints_redeemable_code(table: Any, capsys: pytest.CaptureFixture[str]):
    fid, code, out = _create(capsys)
    assert re.search(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z", out)
    pairing = _redeemer(table).redeem(code, "Kid iPad", "127.0.0.1")
    assert pairing.family_id == fid


def test_pair_code_for_existing_family(table: Any, capsys: pytest.CaptureFixture[str]):
    fid = Auth(table).create_family()
    assert admin.main(["pair-code", "--family", fid]) == 0
    m = CODE_RE.search(capsys.readouterr().out)
    assert m
    assert _redeemer(table).redeem(m.group(1), "X", "127.0.0.1").family_id == fid


def test_devices_lists_redeemed_device(table: Any, capsys: pytest.CaptureFixture[str]):
    fid, code, _ = _create(capsys)
    p = _redeemer(table).redeem(code, "Kid iPad", "127.0.0.1")
    assert admin.main(["devices", "--family", fid]) == 0
    out = capsys.readouterr().out
    assert "deviceId" in out and p.device_id in out and "Kid iPad" in out


def test_revoke_then_authenticate_fails(table: Any, capsys: pytest.CaptureFixture[str]):
    fid, code, _ = _create(capsys)
    p = _redeemer(table).redeem(code, "Kid iPad", "127.0.0.1")
    assert admin.main(["revoke", "--family", fid, "--device", p.device_id]) == 0
    with pytest.raises(AuthError):
        Auth(table).authenticate(p.token)


def test_revoke_unknown_device_errors(table: Any, capsys: pytest.CaptureFixture[str]):
    fid = Auth(table).create_family()
    assert admin.main(["revoke", "--family", fid, "--device", "nope"]) == 1
    assert "nope" in capsys.readouterr().err


def test_devices_empty_family(table: Any, capsys: pytest.CaptureFixture[str]):
    fid = Auth(table).create_family()
    assert admin.main(["devices", "--family", fid]) == 0
    assert "no devices" in capsys.readouterr().out


def test_devices_unknown_family(table: Any, capsys: pytest.CaptureFixture[str]):
    assert admin.main(["devices", "--family", "missing"]) == 1
    assert "missing" in capsys.readouterr().err


def test_pair_code_unknown_family(table: Any, capsys: pytest.CaptureFixture[str]):
    assert admin.main(["pair-code", "--family", "missing"]) == 1
    captured = capsys.readouterr()
    assert "missing" in captured.err
    assert not CODE_RE.search(captured.out)


def test_family_create_prints_qr(table: Any, capsys: pytest.CaptureFixture[str]):
    _, _, out = _create(capsys)
    assert len(out.splitlines()) > 10
    assert any(ch in out for ch in "▀▄█")


def test_run_propagates_exit_code(
    table: Any, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
):
    fid = Auth(table).create_family()
    monkeypatch.setattr("sys.argv", ["mwp-admin", "revoke", "--family", fid, "--device", "nope"])
    with pytest.raises(SystemExit) as exc:
        admin.run()
    assert exc.value.code == 1


def test_pairing_url_carries_urlencoded_api(table: Any, capsys: pytest.CaptureFixture[str]):
    _, _, out = _create(capsys)
    m = CODE_RE.search(out)
    assert m and urllib.parse.unquote(m.group(2)) == API
    assert "https%3A%2F%2Fabc123" in m.group(2)
    assert "Save the Family ID" in out


@pytest.mark.parametrize("argv", [["family-create"], ["pair-code", "--family", "f"]])
def test_pairing_commands_require_api_url(
    table: Any, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch, argv: list[str]
):
    monkeypatch.delenv("MWP_API_URL")
    assert admin.main(argv) == 2
    captured = capsys.readouterr()
    assert "MWP_API_URL" in captured.err and "Pairing code" not in captured.out


def test_missing_api_url_does_not_create_family(
    table: Any, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
):
    monkeypatch.delenv("MWP_API_URL")
    admin.main(["family-create"])
    assert table.scan()["Items"] == []


def test_families_lists_ids_created_and_device_counts(
    table: Any, capsys: pytest.CaptureFixture[str]
):
    f1, code, _ = _create(capsys)
    _redeemer(table).redeem(code, "A", "127.0.0.1")
    f2 = Auth(table).create_family()
    assert admin.main(["families"]) == 0
    out = capsys.readouterr().out
    assert out.splitlines()[0].split() == ["familyId", "createdAt", "devices"]
    rows = {line.split()[0]: line.split() for line in out.splitlines()[1:]}
    assert rows[f1][-1] == "1" and rows[f2][-1] == "0"
    assert re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z", rows[f1][1])


def test_families_empty(table: Any, capsys: pytest.CaptureFixture[str]):
    assert admin.main(["families"]) == 0
    assert "no families" in capsys.readouterr().out


def test_family_create_json_is_machine_readable(table: Any, capsys: pytest.CaptureFixture[str]):
    assert admin.main(["family-create", "--json"]) == 0
    out = capsys.readouterr().out
    data = json.loads(out)  # nothing but the JSON object on stdout (no QR, no prose)
    assert set(data) == {"familyId", "code", "expiresAt", "url"}
    assert data["url"].startswith(f"mwp://pair?code={data['code']}&api=")
    assert _redeemer(table).redeem(data["code"], "X", "127.0.0.1").family_id == data["familyId"]


def test_pair_code_json(table: Any, capsys: pytest.CaptureFixture[str]):
    fid = Auth(table).create_family()
    assert admin.main(["pair-code", "--family", fid, "--json"]) == 0
    data = json.loads(capsys.readouterr().out)
    assert data["familyId"] == fid
    assert _redeemer(table).redeem(data["code"], "X", "127.0.0.1").family_id == fid


def test_warns_when_api_host_is_not_allowlisted(
    table: Any, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
):
    monkeypatch.setenv("MWP_ALLOWED_API_HOSTS", "other.example.com  127.0.0.1")
    assert admin.main(["family-create"]) == 0
    captured = capsys.readouterr()
    assert "abc123.execute-api.us-east-1.amazonaws.com" in captured.err
    assert "MWP_ALLOWED_API_HOSTS" in captured.err
    assert CODE_RE.search(captured.out)  # still prints the code


def test_no_warning_when_api_host_is_allowlisted_or_no_list(
    table: Any, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
):
    assert admin.main(["family-create"]) == 0
    assert "MWP_ALLOWED_API_HOSTS" not in capsys.readouterr().err
    monkeypatch.setenv("MWP_ALLOWED_API_HOSTS", "abc123.execute-api.us-east-1.amazonaws.com")
    assert admin.main(["family-create"]) == 0
    assert "MWP_ALLOWED_API_HOSTS" not in capsys.readouterr().err


# per-family audio keys ----------------------------------------------------------------------------


def _run(argv: list[str], capsys: pytest.CaptureFixture[str]) -> tuple[int, str, str]:
    code = admin.main(argv)
    out = capsys.readouterr()
    return code, out.out, out.err


def _audiokey(table: Any, fid: str) -> dict[str, Any]:
    resp = table.get_item(Key={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY"}, ConsistentRead=True)
    return dict(resp.get("Item") or {})


def test_family_create_issues_a_key_before_it_hands_out_a_code(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    fid, code, out = _create(capsys)
    item = _audiokey(table, fid)
    assert item["keyedAtCreation"] is True and item["state"] == "active"
    assert edge.keys.names() == {kvs_name(item["keyId"])}
    assert edge.probed == [item["audioKey"]]  # the edge was polled with the new key
    pairing = _redeemer(table).redeem(code, "Kid iPad", "127.0.0.1")
    assert pairing.audio_key == item["audioKey"]  # family B never holds the shared key
    assert item["audioKey"] not in out and item["keyId"] not in out


def test_family_create_json_stays_pure_json_with_progress_on_stderr(
    table: Any, capsys: pytest.CaptureFixture[str]
) -> None:
    code, out, err = _run(["family-create", "--json"], capsys)
    assert code == 0 and set(json.loads(out)) == {"familyId", "code", "expiresAt", "url"}
    assert "key issued" in err


def test_family_create_with_a_failing_kvs_hands_out_no_code(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    edge.keys.fail_on = {"put": EdgeKeyError("put key failed: ClientError")}
    code, out, err = _run(["family-create"], capsys)
    assert code == 1 and not CODE_RE.search(out) and "Pairing code" not in out
    assert "RESUME=1" in err and "put key failed: ClientError" in err
    assert not [i for i in table.scan()["Items"] if i["pk"].startswith("PAIR#")]


def test_audio_key_issues_for_the_existing_family(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    fid = Auth(table).create_family()
    code, out, err = _run(["audio-key", "--family", fid], capsys)
    assert code == 0
    item = _audiokey(table, fid)
    assert item["state"] == "active" and "previousKeyId" not in item
    for secret in (item["audioKey"], item["keyId"], kvs_name(item["keyId"])):
        assert secret not in out and secret not in err


def test_audio_key_resume_and_abort(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    fid = Auth(table).create_family()
    edge.keys.fail_on = {"put": EdgeKeyError("put key failed: ClientError")}
    assert _run(["audio-key", "--family", fid], capsys)[0] == 1
    pending = _audiokey(table, fid)["pendingKey"]
    edge.keys.fail_on = {}
    assert _run(["audio-key", "--family", fid, "--resume"], capsys)[0] == 0
    assert _audiokey(table, fid)["audioKey"] == pending
    # a rotation, stopped, then aborted
    edge.keys.fail_on = {"put": EdgeKeyError("x")}
    assert _run(["audio-key", "--family", fid], capsys)[0] == 1
    edge.keys.fail_on = {}
    assert _run(["audio-key", "--family", fid, "--abort"], capsys)[0] == 0
    assert "pendingKeyId" not in _audiokey(table, fid)


def test_audio_key_rejects_resume_with_abort(capsys: pytest.CaptureFixture[str]) -> None:
    with pytest.raises(SystemExit) as e:
        admin.main(["audio-key", "--family", "f", "--resume", "--abort"])
    assert e.value.code == 2


def test_audio_key_unknown_family_and_refusal_exit_1_with_a_message(
    table: Any, capsys: pytest.CaptureFixture[str]
) -> None:
    code, _, err = _run(["audio-key", "--family", "missing"], capsys)
    assert code == 1 and "missing" in err and "Traceback" not in err
    fid = Auth(table).create_family()
    assert _run(["audio-key", "--family", fid], capsys)[0] == 0
    assert _run(["audio-key", "--family", fid], capsys)[0] == 0  # first rotation is allowed
    code, _, err = _run(["audio-key", "--family", fid], capsys)
    assert code == 1 and "retire-previous" in err


def test_audio_status_exit_codes_and_output(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    fid, code, _ = _create(capsys)
    p = _redeemer(table).redeem(code, "Kid iPad", "127.0.0.1")
    status, out, _ = _run(["audio-status", "--family", fid], capsys)
    assert status == 1  # sent the key, not seen again
    assert fid in out and p.device_id in out and "none" in out
    table.update_item(  # the device syncs again
        Key={"pk": f"FAMILY#{fid}", "sk": f"DEVICE#{p.device_id}"},
        UpdateExpression="SET lastSeenAt = lastSeenAt + :one",
        ExpressionAttributeValues={":one": 1},
    )
    status, out, _ = _run(["audio-status", "--family", fid], capsys)
    assert status == 0 and "current" in out
    for secret in (p.audio_key, p.token):
        assert secret not in out
    edge.keys.put(kvs_name("e" * 64))  # an orphan in the KVS
    status, out, _ = _run(["audio-status"], capsys)
    assert status == 1 and "orphans" in out and "e" * 64 not in out


def test_audio_reconcile_deletes_orphans_only_on_request(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    _create(capsys)
    orphan = kvs_name("e" * 64)
    edge.keys.put(orphan)
    assert _run(["audio-reconcile"], capsys)[0] == 1
    assert orphan in edge.keys.names()
    code, out, _ = _run(["audio-reconcile", "--delete-orphans"], capsys)
    assert code == 0 and orphan not in edge.keys.names() and "deleted 1" in out
    assert "e" * 64 not in out


def test_audio_reconcile_delete_orphans_is_refused_while_an_issue_is_pending(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    fid = Auth(table).create_family()
    edge.keys.fail_on = {"put": EdgeKeyError("x")}
    _run(["audio-key", "--family", fid], capsys)
    edge.keys.fail_on = {}
    code, _, err = _run(["audio-reconcile", "--delete-orphans"], capsys)
    assert code == 1 and "pending" in err


def test_audio_retire_previous(table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]) -> None:
    fid, code, _ = _create(capsys)
    p = _redeemer(table).redeem(code, "Kid iPad", "127.0.0.1")
    assert _run(["audio-key", "--family", fid], capsys)[0] == 0
    code, _, err = _run(["audio-retire-previous", "--family", fid], capsys)
    assert code == 1 and p.device_id in err  # the device has not synced since the rotation
    table.update_item(
        Key={"pk": f"FAMILY#{fid}", "sk": f"DEVICE#{p.device_id}"},
        UpdateExpression="SET audioKeyId = :k, audioKeyAt = :a, lastSeenAt = :s",
        ExpressionAttributeValues={":k": _audiokey(table, fid)["keyId"], ":a": 1, ":s": 2},
    )
    assert _run(["audio-retire-previous", "--family", fid], capsys)[0] == 0
    assert len(edge.keys.names()) == 1 and "previousKeyId" not in _audiokey(table, fid)


def test_a_kvs_failure_is_reported_by_class_and_never_a_traceback(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    fid = Auth(table).create_family()
    edge.keys.fail_on = {"put": EdgeKeyError("put key failed: ClientError (AccessDeniedException)")}
    code, _, err = _run(["audio-key", "--family", fid], capsys)
    assert code == 1 and "AccessDeniedException" in err and "Traceback" not in err


def test_dump_redacts_the_audio_keys(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    fid = Auth(table).create_family()
    edge.keys.fail_on = {"put": EdgeKeyError("x")}
    _run(["audio-key", "--family", fid], capsys)  # leaves pendingKey in the item
    edge.keys.fail_on = {}
    _run(["audio-key", "--family", fid, "--resume"], capsys)
    item = _audiokey(table, fid)
    assert admin.main(["dump", "--family", fid]) == 0
    out = capsys.readouterr().out
    assert item["audioKey"] not in out
    dumped = {i["sk"]: i for i in json.loads(out)}
    assert "audioKey" not in dumped["AUDIOKEY"] and "pendingKey" not in dumped["AUDIOKEY"]
    assert dumped["AUDIOKEY"]["state"] == "active"
    # a pending key is redacted too
    edge.keys.fail_on = {"put": EdgeKeyError("x")}
    _run(["audio-key", "--family", fid], capsys)
    pending = _audiokey(table, fid)["pendingKey"]
    assert admin.main(["dump", "--family", fid]) == 0
    assert pending not in capsys.readouterr().out


def test_local_harness_has_no_kvs_and_no_edge_to_wait_for(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("MWP_LOCAL", "1")
    monkeypatch.setattr("mwp.edgeprobe.make_probe", REAL_MAKE_PROBE)
    assert isinstance(REAL_EDGE_KEYS(), LocalEdgeKeys)
    assert REAL_PROBE() is None


def test_real_factories_build_the_kvs_writer_and_probe(monkeypatch: pytest.MonkeyPatch) -> None:
    sentinel_keys, sentinel_probe = object(), object()
    monkeypatch.delenv("MWP_LOCAL", raising=False)
    monkeypatch.setattr("mwp.edgekeys.KvsEdgeKeys.connect", lambda: sentinel_keys)
    monkeypatch.setattr("mwp.edgeprobe.make_probe", lambda: sentinel_probe)
    assert REAL_EDGE_KEYS() is sentinel_keys
    assert REAL_PROBE() is sentinel_probe


def test_nothing_secret_is_logged(
    table: Any, caplog: pytest.LogCaptureFixture, capsys: pytest.CaptureFixture[str]
) -> None:
    with caplog.at_level(logging.INFO):
        fid, _, _ = _create(capsys)
        _run(["audio-status", "--family", fid], capsys)
    item = _audiokey(table, fid)
    assert item["audioKey"] not in caplog.text and item["keyId"] not in caplog.text


# review follow-ups ----------------------------------------------------------------------------

ACCOUNT = "999988887777"  # stands in for an account id inside an AWS error message


def _denied() -> Exception:
    from botocore.exceptions import ClientError

    msg = f"User: arn:aws:sts::{ACCOUNT}:assumed-role/some-role/me is not authorized"
    return ClientError({"Error": {"Code": "AccessDenied", "Message": msg}}, "PutKey")


@pytest.mark.parametrize(
    ("argv", "issued"),
    [
        (["audio-key", "--family", "FID"], 0),
        (["audio-status"], 1),
        (["audio-reconcile"], 1),
        (["audio-retire-previous", "--family", "FID"], 2),  # needs a previous key
        (["devices", "--family", "FID"], 0),
    ],
)
def test_aws_errors_print_the_class_and_code_never_the_message(
    table: Any,
    edge: Edge,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    argv: list[str],
    issued: int,
) -> None:
    fid = Auth(table).create_family()
    for _ in range(issued):
        assert _run(["audio-key", "--family", fid], capsys)[0] == 0
    argv = [fid if a == "FID" else a for a in argv]

    def boom(*_: Any, **__: Any) -> Any:
        raise _denied()

    monkeypatch.setattr(edge.keys, "put", boom)
    monkeypatch.setattr(edge.keys, "names", boom)
    monkeypatch.setattr(edge.keys, "delete", boom)
    monkeypatch.setattr(admin.Auth, "list_devices", boom)
    code, out, err = _run(argv, capsys)
    assert code == 1
    assert "AccessDenied" in err and ACCOUNT not in out + err and "arn:" not in out + err
    assert "Traceback" not in err


@pytest.mark.parametrize(
    "exc", [ValueError("account 999988887777"), LookupError("account 999988887777")]
)
def test_value_and_lookup_errors_print_only_the_class(
    table: Any,
    edge: Edge,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    exc: Exception,
) -> None:
    fid = Auth(table).create_family()

    def boom(*_: Any, **__: Any) -> Any:
        raise exc

    monkeypatch.setattr(edge.keys, "put", boom)
    code, out, err = _run(["audio-key", "--family", fid], capsys)
    assert code == 1 and type(exc).__name__ in err and ACCOUNT not in out + err


@pytest.mark.parametrize(
    "exc", [RuntimeError("account 999988887777"), KeyError("arn:aws:x:999988887777")]
)
def test_any_other_exception_prints_only_the_class_and_exits_non_zero(
    table: Any,
    edge: Edge,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    exc: Exception,
) -> None:
    fid = Auth(table).create_family()

    def boom(*_: Any, **__: Any) -> Any:
        raise exc

    monkeypatch.setattr(edge.keys, "put", boom)
    code, out, err = _run(["audio-key", "--family", fid], capsys)
    assert code == 1 and type(exc).__name__ in err and ACCOUNT not in out + err
    assert "Traceback" not in err


def test_an_interrupt_is_not_swallowed(
    table: Any, edge: Edge, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    fid = Auth(table).create_family()

    def boom(*_: Any, **__: Any) -> Any:
        raise KeyboardInterrupt

    monkeypatch.setattr(edge.keys, "put", boom)
    with pytest.raises(KeyboardInterrupt):
        _run(["audio-key", "--family", fid], capsys)


def test_reconcile_clean_stale_and_foreign_names(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    fid, _, _ = _create(capsys)
    stale = "d" * 64
    table.update_item(
        Key={"pk": f"FAMILY#{fid}", "sk": "AUDIOKEY"},
        UpdateExpression="ADD liveKeyIds :x",
        ExpressionAttributeValues={":x": {stale}},
    )
    edge.keys.put(kvs_name(stale))
    code, out, _ = _run(["audio-reconcile"], capsys)
    assert code == 1 and "stale 1" in out and stale not in out
    code, out, _ = _run(["audio-reconcile", "--clean-stale"], capsys)
    assert code == 0 and "cleaned 1" in out and kvs_name(stale) not in edge.keys.names()
    edge.keys.put_raw("k-not-a-hash")
    code, out, _ = _run(["audio-reconcile", "--delete-orphans"], capsys)
    assert code == 1 and "foreign 1" in out and "k-not-a-hash" in edge.keys.names()
    assert "k-not-a-hash" not in out


def test_status_exits_non_zero_while_an_issue_is_pending(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    fid = Auth(table).create_family()
    edge.keys.fail_on = {"put": EdgeKeyError("x")}
    _run(["audio-key", "--family", fid], capsys)
    edge.keys.fail_on = {}
    assert _run(["audio-status", "--family", fid], capsys)[0] == 1
    assert _run(["audio-reconcile"], capsys)[0] == 1


@pytest.mark.parametrize("value", ["-1", "-0.5", "nan", "soon"])
def test_settle_must_be_a_non_negative_number(
    value: str, capsys: pytest.CaptureFixture[str]
) -> None:
    with pytest.raises(SystemExit) as e:
        admin.main(["audio-key", "--family", "f", "--settle", value])
    assert e.value.code == 2


def test_settle_zero_is_allowed(table: Any, capsys: pytest.CaptureFixture[str]) -> None:
    fid = Auth(table).create_family()
    assert _run(["audio-key", "--family", fid, "--settle", "0"], capsys)[0] == 0


def test_pair_code_refuses_a_family_with_no_live_key_yet(
    table: Any, capsys: pytest.CaptureFixture[str]
) -> None:
    fid = Auth(table).create_family(keyed=True)  # created keyed, key never issued
    code, out, err = _run(["pair-code", "--family", fid], capsys)
    assert code == 1 and "no live key" in err and "RESUME=1" in err
    assert not CODE_RE.search(out)
    assert not [i for i in table.scan()["Items"] if i["pk"].startswith("PAIR#")]


def test_pair_code_refuses_a_disabled_family_and_allows_the_others(
    table: Any, capsys: pytest.CaptureFixture[str]
) -> None:
    legacy = Auth(table).create_family()
    assert _run(["pair-code", "--family", legacy], capsys)[0] == 0  # the shared-key family
    keyed, _, _ = _create(capsys)
    assert _run(["pair-code", "--family", keyed], capsys)[0] == 0  # a keyed family with a key
    table.update_item(
        Key={"pk": f"FAMILY#{keyed}", "sk": "AUDIOKEY"},
        UpdateExpression="SET #s = :d",
        ExpressionAttributeNames={"#s": "state"},
        ExpressionAttributeValues={":d": "disabled"},
    )
    code, _, err = _run(["pair-code", "--family", keyed], capsys)
    assert code == 1 and "disabled" in err


def test_family_create_reports_the_family_id_on_stderr_when_the_key_fails(
    table: Any, edge: Edge, capsys: pytest.CaptureFixture[str]
) -> None:
    edge.keys.fail_on = {"put": EdgeKeyError("put key failed: ClientError")}
    code, out, err = _run(["family-create"], capsys)
    fid = UUID_RE.search(err)
    assert code == 1 and fid and "created family" in err and fid.group(0) not in out
