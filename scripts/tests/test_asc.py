"""Tests for scripts/asc.py. Recorded App Store Connect response shapes only: nothing here calls
Apple. Run with `make testflight-test` (the backend's locked environment provides `cryptography`).
"""

import base64
import json
import os
import pathlib
import subprocess
import sys
from unittest import mock

import pytest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

import asc  # noqa: E402

FIXTURES = pathlib.Path(__file__).resolve().parent / "fixtures" / "asc"
BUNDLE = "com.stormkiln.magicwoodsplayer"
NAME = "Magic Woods Player"


def fixture(name: str) -> dict:
    return json.loads((FIXTURES / name).read_text())


def b64decode(part: str) -> bytes:
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


# ---- Token ----


def test_header_and_claims():
    body = asc.signing_input("KEY123", "issuer-uuid", now=1_000_000).decode()
    header, claims = (json.loads(b64decode(p)) for p in body.split("."))
    assert header == {"alg": "ES256", "kid": "KEY123", "typ": "JWT"}
    assert claims == {
        "iss": "issuer-uuid",
        "iat": 1_000_000,
        "exp": 1_000_900,
        "aud": "appstoreconnect-v1",
    }


def test_lifetime_within_apples_twenty_minutes():
    claims = asc.jwt_claims("i", 0)
    assert claims["exp"] - claims["iat"] <= 20 * 60


def test_raw_signature_is_64_bytes_padded():
    raw = asc.der_to_raw(1, 2)
    assert len(raw) == 64
    assert raw[31] == 1
    assert raw[63] == 2


def _pem(curve):
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric import ec

    key = ec.generate_private_key(curve())
    pem = key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    )
    return key, pem


def test_token_verifies_with_the_public_key():
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature

    key, pem = _pem(ec.SECP256R1)
    token = asc.make_token("KEY123", "issuer-uuid", pem, now=1_000_000)
    header, claims, sig = token.split(".")
    raw = b64decode(sig)
    assert len(raw) == 64
    der = encode_dss_signature(int.from_bytes(raw[:32], "big"), int.from_bytes(raw[32:], "big"))
    key.public_key().verify(der, f"{header}.{claims}".encode(), ec.ECDSA(hashes.SHA256()))
    assert json.loads(b64decode(claims))["iss"] == "issuer-uuid"


def test_rejects_a_non_p256_key():
    from cryptography.hazmat.primitives.asymmetric import ec

    _, pem = _pem(ec.SECP384R1)
    with pytest.raises(asc.AscError):
        asc.make_token("K", "I", pem)


def test_garbage_key_is_an_asc_error_not_a_traceback():
    with pytest.raises(asc.AscError, match="PEM"):
        asc.make_token("K", "I", b"not a key")


def test_token_is_never_sent_to_a_url_outside_the_api():
    client = asc.Client("K", "I", b"unused")  # refuses before it would sign anything
    with pytest.raises(asc.AscError, match="Refusing"):
        client.get_url("https://evil.example/v1/builds?cursor=x")
    with pytest.raises(asc.AscError, match="Refusing"):
        client.get_url("https://api.appstoreconnect.apple.com.evil.example/v1/builds")


# ---- Where the upload comes from ----


def fake_git(dirty="", fetch=0, ancestor=0):
    """A stand-in for subprocess.run that answers the three git calls check_source makes."""
    calls = []

    def run(cmd, **kwargs):
        calls.append(cmd)
        if cmd[:2] == ["git", "status"]:
            return subprocess.CompletedProcess(cmd, 0, stdout=dirty)
        if cmd[:2] == ["git", "fetch"]:
            return subprocess.CompletedProcess(cmd, fetch)
        if cmd[:2] == ["git", "merge-base"]:
            return subprocess.CompletedProcess(cmd, ancestor)
        raise AssertionError(cmd)

    run.calls = calls
    return run


def test_clean_tree_on_main_history_passes_after_fetching():
    run = fake_git()
    asc.check_source(False, run)
    assert ["git", "fetch", "--quiet", "origin", "main"] in run.calls


def test_dirty_tree_is_refused():
    with pytest.raises(asc.AscError, match="uncommitted"):
        asc.check_source(False, fake_git(dirty=" M Makefile\n"))


def test_head_off_main_is_refused_with_the_override_named():
    with pytest.raises(asc.AscError, match="ALLOW_BRANCH=1"):
        asc.check_source(False, fake_git(ancestor=1))


def test_allow_branch_skips_main_but_still_refuses_a_dirty_tree():
    run = fake_git(ancestor=1)
    asc.check_source(True, run)  # off main, clean: allowed
    assert not any(c[:2] in (["git", "fetch"], ["git", "merge-base"]) for c in run.calls)
    with pytest.raises(asc.AscError, match="uncommitted"):
        asc.check_source(True, fake_git(dirty="?? new.txt\n", ancestor=1))


def test_a_failed_fetch_or_compare_is_an_error_not_a_pass():
    with pytest.raises(asc.AscError, match="fetch"):
        asc.check_source(False, fake_git(fetch=1))
    with pytest.raises(asc.AscError, match="Could not compare"):
        asc.check_source(False, fake_git(ancestor=128))


# ---- Bundle id decisions ----


def test_bundle_id_present_found_by_exact_identifier():
    # The .uitests sibling comes back from the same filter; only the exact one counts.
    assert asc.find_bundle_id(fixture("bundle_ids_present.json"), BUNDLE) == "BID-APP"


def test_bundle_id_missing_when_only_a_lookalike_is_returned():
    assert asc.find_bundle_id(fixture("bundle_ids_missing.json"), BUNDLE) is None


def test_bundle_id_missing_when_nothing_is_returned():
    assert asc.find_bundle_id(fixture("bundle_ids_none.json"), BUNDLE) is None


def test_bundle_id_body_is_an_ios_bundle_id():
    assert asc.bundle_id_body(BUNDLE, NAME) == {
        "data": {
            "type": "bundleIds",
            "attributes": {"identifier": BUNDLE, "name": NAME, "platform": "IOS"},
        }
    }


# ---- App record decisions ----


def test_app_present():
    assert asc.find_app(fixture("apps_present.json"), BUNDLE) == "6700000001"


def test_app_missing_stops_with_instructions():
    with pytest.raises(asc.AscError) as err:
        asc.find_app(fixture("apps_missing.json"), BUNDLE)
    text = str(err.value)
    assert BUNDLE in text
    assert "New App" in text
    assert "docs/release.md" in text


def test_two_apps_with_one_bundle_id_is_an_error():
    payload = fixture("apps_present.json")
    payload["data"] = payload["data"] * 2
    with pytest.raises(asc.AscError):
        asc.find_app(payload, BUNDLE)


# ---- Build numbers ----


def test_highest_across_pages_is_numeric_not_lexicographic():
    pages = [fixture("builds_page1.json"), fixture("builds_page2.json")]
    assert asc.builds_in(pages) == ["41", "9", "100"]
    assert asc.highest_build(asc.builds_in(pages)) == "100"


def test_no_builds_yet_accepts_any_build():
    assert asc.highest_build(asc.builds_in([fixture("builds_empty.json")])) is None
    asc.check_build_number("1", None, "1.0")


def test_dotted_build_numbers_compare_by_part():
    assert asc.highest_build(["1.9", "1.10", "junk"]) == "1.10"


def test_greater_build_passes():
    asc.check_build_number("101", "100", "1.0")


@pytest.mark.parametrize("build", ["100", "99"])
def test_equal_or_lower_build_refuses_with_a_hint(build):
    with pytest.raises(asc.AscError) as err:
        asc.check_build_number(build, "100", "1.0")
    assert "BUILD_NUMBER=" in str(err.value)
    assert "1.0" in str(err.value)


# ---- Preflight orchestration against a fake API ----


class FakeApi:
    """Serves recorded fixtures by path and remembers writes."""

    def __init__(self, bundle_ids, apps, builds):
        self.responses = {"bundleIds": bundle_ids, "apps": apps}
        self.builds = builds
        self.posts: list[tuple[str, dict]] = []
        self.gets: list[tuple[str, dict]] = []

    def get(self, path, params):
        self.gets.append((path, params))
        return fixture(self.responses[path])

    def pages(self, path, params):
        self.gets.append((path, params))
        return [fixture(name) for name in self.builds]

    def post(self, path, body):
        self.posts.append((path, body))
        return fixture("bundle_id_created.json")


def preflight(api, build="101"):
    logs: list[str] = []
    asc.run_preflight(api, BUNDLE, NAME, "1.0", build, logs.append)
    return logs


def test_preflight_passes_without_registering_when_everything_exists():
    api = FakeApi("bundle_ids_present.json", "apps_present.json", ["builds_page1.json"])
    logs = preflight(api, build="42")
    assert api.posts == []
    assert logs[-1] == "App Store Connect preflight passed."
    # The builds query is for this app record and this marketing version.
    path, params = api.gets[-1]
    assert path == "builds"
    assert params["filter[app]"] == "6700000001"
    assert params["filter[preReleaseVersion.version]"] == "1.0"


def test_preflight_registers_a_missing_bundle_id_once():
    api = FakeApi("bundle_ids_missing.json", "apps_present.json", ["builds_empty.json"])
    logs = preflight(api, build="1")
    assert api.posts == [("bundleIds", asc.bundle_id_body(BUNDLE, NAME))]
    assert any("Registered bundle id" in line for line in logs)


def test_preflight_stops_at_a_missing_app_record_before_querying_builds():
    api = FakeApi("bundle_ids_present.json", "apps_missing.json", ["builds_empty.json"])
    with pytest.raises(asc.AscError, match="New App"):
        preflight(api)
    assert all(path != "builds" for path, _ in api.gets)


def test_preflight_registers_the_bundle_id_even_when_the_app_record_is_missing():
    # The instructions tell the user to pick a bundle id that must already exist.
    api = FakeApi("bundle_ids_none.json", "apps_missing.json", [])
    with pytest.raises(asc.AscError):
        preflight(api)
    assert len(api.posts) == 1


def test_preflight_refuses_a_build_number_asc_already_has():
    api = FakeApi(
        "bundle_ids_present.json",
        "apps_present.json",
        ["builds_page1.json", "builds_page2.json"],
    )
    with pytest.raises(asc.AscError, match="not greater than build 100"):
        preflight(api, build="100")


def test_preflight_accepts_a_build_above_the_highest_across_pages():
    api = FakeApi(
        "bundle_ids_present.json",
        "apps_present.json",
        ["builds_page1.json", "builds_page2.json"],
    )
    assert preflight(api, build="101")[-1] == "App Store Connect preflight passed."


# ---- Processing status ----


def test_processing_states():
    assert asc.processing_state(fixture("status_processing.json"), "1.0", "120") == "PROCESSING"
    assert asc.processing_state(fixture("status_valid.json"), "1.0", "120") == "VALID"
    assert asc.processing_state(fixture("builds_empty.json"), "1.0", "120") == "NOT_VISIBLE_YET"


def test_processing_identity_mismatch_is_an_error():
    with pytest.raises(asc.AscError):
        asc.processing_state(fixture("status_valid.json"), "2.0", "120")
    with pytest.raises(asc.AscError):
        asc.processing_state(fixture("status_valid.json"), "1.0", "121")


def _poll(responses, attempts=10):
    it = iter(responses)
    sleeps, logs = [], []
    result = asc.poll(
        lambda: fixture(next(it)),
        "1.0",
        "120",
        attempts=attempts,
        sleep=sleeps.append,
        log=logs.append,
    )
    return result, sleeps, logs


def test_poll_until_valid_logs_each_change_once():
    result, sleeps, logs = _poll(
        [
            "builds_empty.json",
            "status_processing.json",
            "status_processing.json",
            "status_valid.json",
        ]
    )
    assert result == "VALID"
    assert len(sleeps) == 3
    assert logs == [
        "Build processing: NOT_VISIBLE_YET",
        "Build processing: PROCESSING",
        "Build processing: VALID",
    ]


def test_poll_invalid_fails():
    with pytest.raises(asc.AscError, match="INVALID"):
        _poll(["status_processing.json", "status_invalid.json"])


def test_poll_timeout_is_pending_not_success():
    result, sleeps, _ = _poll(["status_processing.json"] * 3, attempts=3)
    assert result is None
    assert len(sleeps) == 2


# ---- Inputs ----


def test_validate():
    asc.validate(BUNDLE, "1.0", "120")
    for bad in (("nobundle", "1.0", "1"), ("a.b", "v1", "1"), ("a.b", "1.0", "1a")):
        with pytest.raises(asc.AscError):
            asc.validate(*bad)


def test_missing_credentials_are_named():
    with mock.patch.dict(os.environ, {"ASC_KEY_ID": "K"}, clear=True):
        with pytest.raises(asc.AscError) as err:
            asc.credentials()
    assert "ASC_ISSUER_ID" in str(err.value)
    assert "ASC_KEY_PATH" in str(err.value)
    assert "ASC_KEY_ID," not in str(err.value)


# ---- Internal testers ----


class FakeTeam:
    """users / userInvitations / betaGroups / betaTesters, recording posts."""

    def __init__(self, users=(), invitations=(), groups=(), testers=()):
        self.users, self.invitations = list(users), list(invitations)
        self.groups, self.testers = list(groups), list(testers)
        self.posts: list[tuple[str, dict]] = []
        self.deletes: list[str] = []

    def get(self, path, params):
        if path == "users":
            return {"data": [{"id": "u"} for u in self.users if u == params["filter[username]"]]}
        if path == "userInvitations":
            return {"data": [{"id": "i"} for e in self.invitations if e == params["filter[email]"]]}
        if path == "betaGroups":
            return {
                "data": [
                    g for g in self.groups if g["attributes"]["name"] == params["filter[name]"]
                ]
            }
        if path == "betaTesters":
            return {"data": [{"id": "t"} for e in self.testers if e == params["filter[email]"]]}
        raise AssertionError(path)

    def pages(self, path, params):
        yield self.get(path, params)

    def post(self, path, body):
        self.posts.append((path, body))
        return {"data": {"id": "new-" + path}}

    def delete(self, path):
        self.deletes.append(path)


EMAIL = "someone@example.com"


def test_group_is_created_internal_with_every_build():
    team = FakeTeam()
    assert asc.ensure_group(team, "app1", "Second family", lambda _: None) == "new-betaGroups"
    path, body = team.posts[0]
    assert path == "betaGroups"
    assert body["data"]["attributes"] == {
        "name": "Second family",
        "isInternalGroup": True,
        "hasAccessToAllBuilds": True,
    }
    assert body["data"]["relationships"]["app"]["data"]["id"] == "app1"


def test_existing_group_is_reused_and_an_external_one_refused():
    internal = {"id": "g1", "attributes": {"name": "Second family", "isInternalGroup": True}}
    team = FakeTeam(groups=[internal])
    assert asc.ensure_group(team, "app1", "Second family", lambda _: None) == "g1"
    assert team.posts == []
    external = {"id": "g2", "attributes": {"name": "Second family", "isInternalGroup": False}}
    with pytest.raises(asc.AscError, match="external"):
        asc.ensure_group(FakeTeam(groups=[external]), "app1", "Second family", lambda _: None)


def test_a_new_person_is_invited_to_this_app_only_with_the_least_role():
    team, logs = FakeTeam(), []
    assert asc.add_tester(team, "app1", "g1", EMAIL, "A", "B", logs.append) == "invited"
    path, body = team.posts[0]
    assert path == "userInvitations"
    a = body["data"]["attributes"]
    assert a["roles"] == ["CUSTOMER_SUPPORT"]
    assert a["allAppsVisible"] is False and a["provisioningAllowed"] is False
    assert body["data"]["relationships"]["visibleApps"]["data"] == [{"type": "apps", "id": "app1"}]
    assert all(EMAIL not in line for line in logs)


def test_a_pending_invitation_is_not_sent_twice():
    team = FakeTeam(invitations=[EMAIL])
    assert asc.add_tester(team, "app1", "g1", EMAIL, "A", "B", lambda _: None) == "pending"
    assert team.posts == []


def test_a_team_member_is_added_to_the_group_once():
    team = FakeTeam(users=[EMAIL])
    assert asc.add_tester(team, "app1", "g1", EMAIL, "A", "B", lambda _: None) == "added"
    path, body = team.posts[0]
    assert path == "betaTesters"
    assert body["data"]["relationships"]["betaGroups"]["data"][0]["id"] == "g1"
    again = FakeTeam(users=[EMAIL], testers=[EMAIL])
    assert asc.add_tester(again, "app1", "g1", EMAIL, "A", "B", lambda _: None) == "added"
    assert again.posts == []


def test_mask_email_hides_the_address():
    assert asc.mask_email("someone@example.com") == "s***@example.com"


def test_cancel_withdraws_a_pending_invitation_only():
    team, logs = FakeTeam(invitations=[EMAIL]), []
    assert asc.cancel_invitation(team, EMAIL, logs.append) is True
    assert team.deletes == ["userInvitations/i"]
    assert all(EMAIL not in line for line in logs)
    none = FakeTeam()
    assert asc.cancel_invitation(none, EMAIL, lambda _: None) is False
    assert none.deletes == []
