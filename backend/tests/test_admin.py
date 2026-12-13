import json
import re
import urllib.parse
from typing import Any

import pytest

from mwp import admin
from mwp.audiokeys import FamilyKeys
from mwp.auth import Auth, AuthError

CODE_RE = re.compile(r"mwp://pair\?code=([A-Z2-9]{6})&api=(\S+)")
API = "https://abc123.execute-api.us-east-1.amazonaws.com/"
UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}")


def _redeemer(table: Any) -> Auth:
    """An Auth that can redeem for the existing, un-keyed family (it is served the legacy key)."""
    return Auth(table, keys=FamilyKeys(table, lambda: "legacy-key-0123456789abcdef"))


@pytest.fixture(autouse=True)
def api_url(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("MWP_API_URL", API)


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
