import pytest

from mwp import admin
from mwp.localguard import loopback_endpoint_error

LOCAL = {"AWS_ENDPOINT_URL": "http://127.0.0.1:5005"}


def test_loopback_endpoint_passes() -> None:
    for url in ("http://127.0.0.1:5005", "http://localhost:5005", "http://[::1]:5005"):
        assert loopback_endpoint_error({"AWS_ENDPOINT_URL": url}) is None


@pytest.mark.parametrize(
    "env",
    [
        {},
        {"AWS_ENDPOINT_URL": "https://dynamodb.us-east-1.amazonaws.com"},
        {"AWS_ENDPOINT_URL": "http://10.0.0.5:5005"},
        # Service-specific endpoints override the general one in boto3.
        {**LOCAL, "AWS_ENDPOINT_URL_DYNAMODB": "https://dynamodb.us-east-1.amazonaws.com"},
        {**LOCAL, "AWS_ENDPOINT_URL_SSM": "https://ssm.us-east-1.amazonaws.com"},
        # ...and this one makes boto3 ignore every configured endpoint.
        {**LOCAL, "AWS_IGNORE_CONFIGURED_ENDPOINT_URLS": "true"},
    ],
)
def test_anything_that_could_reach_aws_is_refused(env: dict[str, str]) -> None:
    err = loopback_endpoint_error(env)
    assert err is not None and "loopback" in err


def test_loopback_service_override_is_fine() -> None:
    env = {**LOCAL, "AWS_ENDPOINT_URL_DYNAMODB": "http://127.0.0.1:5005"}
    assert loopback_endpoint_error(env) is None


def test_admin_in_local_mode_refuses_non_loopback_endpoint(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setenv("MWP_LOCAL", "1")
    monkeypatch.setenv("MWP_API_URL", "http://127.0.0.1:8787")
    monkeypatch.setenv("AWS_ENDPOINT_URL", "https://dynamodb.us-east-1.amazonaws.com")
    for argv in (["family-create"], ["families"], ["dump", "--family", "f"]):
        assert admin.main(argv) == 2
        assert "refusing" in capsys.readouterr().err
