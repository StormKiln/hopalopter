"""The Terraform DynamoDB table must match `repo.TABLE_SPEC` (which tests create in moto)."""

from __future__ import annotations

import json
import re
from pathlib import Path

from mwp.repo import TABLE_SPEC

MAIN_TF = Path(__file__).resolve().parents[2] / "infra" / "modules" / "sync-api" / "main.tf"


def _block(text: str, header: str) -> str:
    """Return the body of the first `header {...}` block, matching braces."""
    i = text.index("{", text.index(header))
    depth = 0
    for j in range(i, len(text)):
        depth += {"{": 1, "}": -1}.get(text[j], 0)
        if depth == 0:
            return text[i + 1 : j]
    raise AssertionError(f"unbalanced block {header!r}")


def _blocks(text: str, name: str) -> list[str]:
    """Bodies of every `name {...}` nested block in text."""
    return [_block(text[m.start() :], name) for m in re.finditer(rf"^\s*{name}\s*{{", text, re.M)]


def _top_level(body: str) -> str:
    """body with nested blocks removed, so their attributes cannot shadow top-level ones."""
    out, depth = [], 0
    for ch in body:
        depth += ch == "{"
        if depth == 0:
            out.append(ch)
        depth -= ch == "}"
    return "".join(out)


def _attr(body: str, name: str) -> str:
    m = re.search(rf'^\s*{name}\s*=\s*"([^"]*)"', _top_level(body), re.M)
    assert m, f"{name} not found"
    return m.group(1)


def _table() -> str:
    return _block(MAIN_TF.read_text(), 'resource "aws_dynamodb_table" "sync"')


def test_table_name_and_billing() -> None:
    table = _table()
    assert _attr(table, "name") == TABLE_SPEC["TableName"]
    assert _attr(table, "billing_mode") == TABLE_SPEC["BillingMode"]


def test_key_schema() -> None:
    table = _table()
    keys = {k["KeyType"]: k["AttributeName"] for k in TABLE_SPEC["KeySchema"]}
    assert _attr(table, "hash_key") == keys["HASH"]
    assert _attr(table, "range_key") == keys["RANGE"]


def test_attribute_definitions() -> None:
    attrs = {(_attr(b, "name"), _attr(b, "type")) for b in _blocks(_table(), "attribute")}
    defs = TABLE_SPEC["AttributeDefinitions"]
    expected = {(a["AttributeName"], a["AttributeType"]) for a in defs}
    assert attrs == expected


def test_local_secondary_indexes() -> None:
    table = _table()
    assert "global_secondary_index" not in table
    lsis = _blocks(table, "local_secondary_index")
    expected = TABLE_SPEC["LocalSecondaryIndexes"]
    assert len(lsis) == len(expected)
    for body, spec in zip(lsis, expected, strict=True):
        assert _attr(body, "name") == spec["IndexName"]
        ranges = [k["AttributeName"] for k in spec["KeySchema"] if k["KeyType"] == "RANGE"]
        assert _attr(body, "range_key") == ranges[0]
        assert _attr(body, "projection_type") == spec["Projection"]["ProjectionType"]


HANDLER_PY = Path(__file__).resolve().parents[1] / "src" / "mwp" / "handler.py"


def test_lambda_env_vars_match_handler() -> None:
    fn = _block(MAIN_TF.read_text(), 'resource "aws_lambda_function" "sync"')
    env = _block(_block(fn, "environment"), "variables")
    declared = set(re.findall(r"^\s*([A-Z][A-Z0-9_]*)\s*=", env, re.M))
    read = set(
        re.findall(r'os\.environ(?:\.get)?[\[(]\s*"([A-Z][A-Z0-9_]*)"', HANDLER_PY.read_text())
    )
    assert declared == read
    assert {"TABLE_NAME", "AUDIO_KEY_PARAM", "CDN_BASE"} <= declared


def test_http_api_routes_match_handler_route_table() -> None:
    route = _block(MAIN_TF.read_text(), 'resource "aws_apigatewayv2_route" "sync"')
    tf_routes = set(re.findall(r'"(POST [^"]+)"', _attr_raw(route, "for_each")))
    from mwp.handler import _ROUTES

    assert tf_routes == {f"POST {p}" for p in _ROUTES}


def _attr_raw(body: str, name: str) -> str:
    m = re.search(rf"^\s*{name}\s*=\s*(.+)$", body, re.M)
    assert m, f"{name} not found"
    return m.group(1)


# --- The audio CDN's test store ---------------------------------------------------------------
# The committed dummy fixture fills a test-only KeyValueStore for the candidate function. If one
# of those dummy keys ever landed in the serving store, a published dummy would open the CDN.
# These checks read audio-cdn/main.tf as text (no Terraform run) and fail on any such wiring.

CDN_TF = Path(__file__).resolve().parents[2] / "infra" / "modules" / "audio-cdn" / "main.tf"
INFRA_DIR = Path(__file__).resolve().parents[2] / "infra"
KEY_RESOURCE = "aws_cloudfrontkeyvaluestore_key"
TEST_STORE_ARN = "aws_cloudfront_key_value_store.test.arn"
SERVING_STORE_ARN = "aws_cloudfront_key_value_store.audio.arn"
# What marks a key resource as fed from the fixture: the local that decodes it, or the file itself.
FIXTURE_TOKENS = ("local.fixture", "audio-key-id.json")


def _code(text: str) -> str:
    """text without whole-line comments, so prose cannot satisfy or trip a check."""
    return re.sub(r"^\s*#.*$", "", text, flags=re.M)


def _key_resources(code: str) -> dict[str, str]:
    """Body of every `aws_cloudfrontkeyvaluestore_key` resource, by its Terraform name."""
    names = re.findall(rf'^resource "{KEY_RESOURCE}" "([^"]+)"', code, re.M)
    return {n: _block(code, f'resource "{KEY_RESOURCE}" "{n}"') for n in names}


def fixture_wiring_problems(text: str) -> list[str]:
    """Every way the fixture's dummy keys could reach somewhere other than the test store."""
    code = _code(text)
    keys = _key_resources(code)
    problems: list[str] = []
    fed = {n: b for n, b in keys.items() if any(t in b for t in FIXTURE_TOKENS)}
    if len(fed) < 2:
        problems.append(f"expected at least 2 fixture-fed keys, found {sorted(fed)}")
    for name, body in fed.items():
        arn = re.search(r"^\s*key_value_store_arn\s*=\s*(.+?)\s*$", body, re.M)
        if arn is None or arn.group(1) != TEST_STORE_ARN:
            problems.append(
                f"{KEY_RESOURCE}.{name} reads the fixture but its key_value_store_arn is "
                f"{arn.group(1) if arn else 'missing'}, not {TEST_STORE_ARN}"
            )
    # The fixture may be read only by those key resources: another local, function or store
    # that consumed it would be a way round the check above.
    outside = code
    for name in keys:
        outside = outside.replace(_block(outside, f'resource "{KEY_RESOURCE}" "{name}"'), "")
    leaks = [
        line.strip()
        for line in outside.splitlines()
        if "local.fixture" in line or (("audio-key-id.json" in line) and "fixture =" not in line)
    ]
    problems += [f"the fixture is used outside a key resource: {line}" for line in leaks]
    # And the serving store may hold no key that reads it (already implied; stated for clarity).
    for name, body in keys.items():
        if SERVING_STORE_ARN in body and name in fed:
            problems.append(f"{KEY_RESOURCE}.{name} puts fixture values in the serving store")
    return problems


FIXTURE_JSON = INFRA_DIR.parent / "docs" / "sync-wire-fixtures" / "audio-key-id.json"


def fixture_leak_problems(files: dict[str, str], values: list[str]) -> list[str]:
    """Every .tf file other than audio-cdn/main.tf must not name the fixture or hold its values.

    `files` maps a path (relative to infra/) to its text; `values` are the fixture's literals.
    The values must not appear even in audio-cdn/main.tf: it reads them from the file.
    """
    problems = []
    for path, text in files.items():
        code = _code(text)
        if path != "modules/audio-cdn/main.tf":
            problems += [f"{path} names {t}" for t in FIXTURE_TOKENS if t in code]
        problems += [f"{path} contains a fixture value" for v in values if v in text]
    return problems


def _all_tf() -> dict[str, str]:
    return {str(p.relative_to(INFRA_DIR)): p.read_text() for p in INFRA_DIR.rglob("*.tf")}


def test_fixture_fed_keys_use_only_the_test_store() -> None:
    assert fixture_wiring_problems(CDN_TF.read_text()) == []


def test_no_other_terraform_reads_or_repeats_the_fixture() -> None:
    values = list(json.loads(FIXTURE_JSON.read_text()).values())
    assert len(values) == 4 and all(len(v) > 16 for v in values)
    files = _all_tf()
    assert "modules/audio-cdn/main.tf" in files and len(files) > 3
    assert fixture_leak_problems(files, values) == []


def test_the_fixture_leak_check_fails_on_a_leak() -> None:
    values = list(json.loads(FIXTURE_JSON.read_text()).values())
    files = _all_tf()
    named = {
        **files,
        "envs/prod/main.tf": files["envs/prod/main.tf"] + "\n# x\nv = local.fixture.key\n",
    }
    assert any(
        "envs/prod/main.tf names local.fixture" in p for p in fixture_leak_problems(named, values)
    )
    path = {
        **files,
        "modules/sync-api/x.tf": 'f = file("../../docs/sync-wire-fixtures/audio-key-id.json")',
    }
    assert any(
        "sync-api/x.tf names audio-key-id.json" in p for p in fixture_leak_problems(path, values)
    )
    literal = {**files, "envs/prod/x.tf": f'key = "{values[0]}"'}
    assert any(
        "envs/prod/x.tf contains a fixture value" in p
        for p in fixture_leak_problems(literal, values)
    )
    in_cdn = {
        **files,
        "modules/audio-cdn/main.tf": files["modules/audio-cdn/main.tf"] + f"\n# {values[3]}\n",
    }
    assert fixture_leak_problems(in_cdn, values), "values must not be written into main.tf either"


def test_the_parity_check_fails_when_a_fixture_key_is_miswired() -> None:
    text = CDN_TF.read_text()
    body = _block(text, f'resource "{KEY_RESOURCE}" "test_family"')  # raw text: comments kept
    assert TEST_STORE_ARN in body
    assert fixture_wiring_problems(text) == []

    # 1. A fixture-fed key pointed at the serving store.
    miswired = text.replace(body, body.replace(TEST_STORE_ARN, SERVING_STORE_ARN))
    assert miswired != text
    problems = fixture_wiring_problems(miswired)
    assert any("test_family" in p and "serving store" in p for p in problems), problems

    # 2. A new key on the serving store that reads the fixture.
    extra = (
        f'\nresource "{KEY_RESOURCE}" "oops" {{\n'
        f"  key_value_store_arn = {SERVING_STORE_ARN}\n"
        "  key                 = local.fixture.kvsName\n"
        '  value               = "1"\n'
        "}\n"
    )
    problems = fixture_wiring_problems(text + extra)
    assert any("oops" in p and "serving store" in p for p in problems), problems

    # 3. A fixture-fed key whose store reference is missing altogether.
    no_arn = text.replace(body, re.sub(r"^\s*key_value_store_arn.*$", "", body, flags=re.M))
    assert no_arn != text
    assert any("missing" in p for p in fixture_wiring_problems(no_arn))

    # 4. The fixture reaching a key through another local.
    sneaky = text.replace("locals {", "locals {\n  sneaky = local.fixture.legacyKey", 1)
    assert sneaky != text
    assert any("outside a key resource" in p for p in fixture_wiring_problems(sneaky))

    # 5. The serving store's own (non-fixture) key is not a false positive.
    assert "audio_key" in _key_resources(_code(text))
    assert "audio_key" not in " ".join(fixture_wiring_problems(text))


def test_candidate_is_wired_to_the_test_store_and_attached_nowhere() -> None:
    code = _code(CDN_TF.read_text())
    candidate = _block(code, 'resource "aws_cloudfront_function" "candidate"')
    live = _block(code, 'resource "aws_cloudfront_function" "auth"')
    assert f"key_value_store_associations = [{TEST_STORE_ARN}]" in candidate
    assert "aws_cloudfront_key_value_store.audio" not in candidate
    assert f"key_value_store_associations = [{SERVING_STORE_ARN}]" in live
    assert "aws_cloudfront_key_value_store.test" not in live
    # The distribution (and everything else) never names the candidate.
    rest = code.replace(_block(code, 'resource "aws_cloudfront_function" "candidate"'), "")
    assert "aws_cloudfront_function.candidate" not in rest
    assert rest.count("function_arn") == 2
    assert rest.count("function_arn = aws_cloudfront_function.auth.arn") == 2


def test_keys_exclusive_is_never_used() -> None:
    """It would delete every per-family entry the admin CLI writes to the serving store."""
    for tf in INFRA_DIR.rglob("*.tf"):
        assert "aws_cloudfrontkeyvaluestore_keys_exclusive" not in _code(tf.read_text()), tf
