"""The Terraform DynamoDB table must match `repo.TABLE_SPEC` (which tests create in moto)."""

from __future__ import annotations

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
