from collections.abc import Iterator
from typing import Any

import boto3
import pytest
from moto import mock_aws

from mwp.repo import TABLE_SPEC, Repo


@pytest.fixture(autouse=True)
def aws_env(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("AWS_DEFAULT_REGION", "us-east-1")
    monkeypatch.setenv("AWS_ACCESS_KEY_ID", "testing")
    monkeypatch.setenv("AWS_SECRET_ACCESS_KEY", "testing")
    monkeypatch.setenv("AWS_SESSION_TOKEN", "testing")


@pytest.fixture
def table() -> Iterator[Any]:
    with mock_aws():
        ddb = boto3.resource("dynamodb")
        yield ddb.create_table(**TABLE_SPEC)


@pytest.fixture
def repo(table: Any) -> Repo:
    return Repo(table)


@pytest.fixture(autouse=True)
def no_real_edge(monkeypatch: pytest.MonkeyPatch) -> None:
    """No test may reach the real key-value store or CDN: tests inject fakes where needed."""

    def refuse(*_: Any, **__: Any) -> Any:
        raise AssertionError("a test tried to reach the real KVS or CDN")

    monkeypatch.setattr("mwp.edgekeys.KvsEdgeKeys.connect", refuse)
    monkeypatch.setattr("mwp.edgeprobe.make_probe", refuse)
