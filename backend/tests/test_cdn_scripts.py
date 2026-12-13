"""scripts/cdn_function_test.py and scripts/cdn_check.py: what they send, and what they print.

No AWS and no network: the clients are fakes. The point of most tests is the output discipline:
neither script may ever print a key, a FunctionOutput, a FunctionSummary, a log or a raw error.
"""

from __future__ import annotations

import io
import json
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

import cdn_check  # noqa: E402
import cdn_function_test as cft  # noqa: E402

FIXTURE = json.loads((ROOT / "docs" / "sync-wire-fixtures" / "audio-key-id.json").read_text())
SECRET_MARKERS = ("arn:aws", "ACCOUNT-ID-MARKER", "SUMMARY-MARKER", "LOG-MARKER", "ERR-MARKER")


class FakeCloudFront:
    """Answers like the candidate would: 204 for OPTIONS, 403 unless k is a dummy fixture key."""

    def __init__(self, *, compute: str = "17", wrong: dict[str, str] | None = None) -> None:
        self.sent: list[dict] = []
        self.compute = compute
        self.wrong = wrong or {}  # label -> forced outcome ("403", "pass", ...)

    def describe_function(self, **kwargs):
        assert kwargs == {"Name": cft.FUNCTION_NAME, "Stage": "LIVE"}
        return {"ETag": "ETAG", "FunctionSummary": {"Arn": "arn:aws:x:ACCOUNT-ID-MARKER"}}

    def test_function(self, **kwargs):
        assert kwargs["Name"] == cft.FUNCTION_NAME and kwargs["Stage"] == "LIVE"
        assert kwargs["IfMatch"] == "ETAG"
        event = json.loads(kwargs["EventObject"])
        self.sent.append(event)
        request = event["request"]
        k = request["querystring"].get("k", {}).get("value")
        if request["method"] == "OPTIONS":
            result = "204"
        elif k in (FIXTURE["key"], FIXTURE["legacyKey"]):
            result = "pass"
        else:
            result = "403"
        result = self.wrong.get(k or request["method"], result)
        if result == "pass":
            output = {"request": request}  # echoes the request, `k` included
        else:
            output = {"response": {"statusCode": int(result), "statusDescription": "x"}}
        return {
            "TestResult": {
                "FunctionSummary": {
                    "FunctionARN": "arn:aws:cloudfront::ACCOUNT-ID-MARKER:SUMMARY-MARKER"
                },
                "ComputeUtilization": self.compute,
                "FunctionExecutionLogs": ["LOG-MARKER " + (k or "")],
                "FunctionErrorMessage": "",
                "FunctionOutput": json.dumps(output),
            }
        }


def run_function_test(client: FakeCloudFront) -> tuple[bool, str]:
    out = io.StringIO()
    return cft.run(client, FIXTURE, out), out.getvalue()


def test_the_six_events_and_their_expected_outcomes() -> None:
    client = FakeCloudFront()
    ok, text = run_function_test(client)
    assert ok, text
    assert [e[3] for e in cft.events(FIXTURE)] == ["204", "403", "403", "403", "pass", "pass"]
    methods = [e["request"]["method"] for e in client.sent]
    assert methods == ["OPTIONS", "GET", "GET", "GET", "GET", "GET"]
    ks = [e["request"]["querystring"].get("k", {}).get("value") for e in client.sent]
    assert ks[0] is None and ks[1] is None
    assert ks[2] == cft.JUNK_KEY and ks[3] == cft.BAD_SHAPE_KEY
    assert ks[4] == FIXTURE["legacyKey"] and ks[5] == FIXTURE["key"]
    assert len(text.splitlines()) == 6 and text.count("ok  ") == 6


def test_only_fixture_keys_are_ever_sent() -> None:
    """No real key can be in a TestFunction event: the script has no way to read one."""
    client = FakeCloudFront()
    run_function_test(client)
    sent = {e["request"]["querystring"].get("k", {}).get("value") for e in client.sent}
    assert sent <= {None, cft.JUNK_KEY, cft.BAD_SHAPE_KEY, FIXTURE["legacyKey"], FIXTURE["key"]}
    source = (ROOT / "scripts" / "cdn_function_test.py").read_text()
    assert "ssm" not in source.lower()
    assert "get_parameter" not in source


def test_function_test_prints_neither_output_summary_logs_nor_any_key() -> None:
    _, text = run_function_test(FakeCloudFront())
    for banned in (*SECRET_MARKERS, FIXTURE["key"], FIXTURE["legacyKey"], cft.JUNK_KEY):
        assert banned not in text
    for banned in ("FunctionOutput", "FunctionSummary", "request", "response"):
        assert banned not in text


def test_a_wrong_outcome_fails_and_says_which_event() -> None:
    ok, text = run_function_test(FakeCloudFront(wrong={FIXTURE["key"]: "403"}))
    assert not ok
    assert "FAIL  dummy family key: expected pass, got 403" in text
    assert text.count("FAIL") == 1


def test_high_compute_utilization_fails_and_is_printed() -> None:
    ok, text = run_function_test(FakeCloudFront(compute="64"))
    assert not ok and "compute 64" in text and "must be under 50" in text
    ok, text = run_function_test(FakeCloudFront(compute="49"))
    assert ok and "compute 49" in text


def test_missing_or_odd_compute_utilization_is_a_failure_not_a_crash() -> None:
    for compute in ("", "abc", "12%", "1e9"):
        ok, text = run_function_test(FakeCloudFront(compute=compute))
        assert not ok and "compute n/a" in text
        assert compute not in text or compute == ""


@pytest.mark.parametrize(
    ("output", "expected"),
    [
        (json.dumps({"response": {"statusCode": 403}}), "403"),
        (json.dumps({"statusCode": 204}), "204"),
        (json.dumps({"request": {"method": "GET"}}), "pass"),
        (json.dumps({"method": "GET", "uri": "/x"}), "pass"),
        (json.dumps({"response": {"statusCode": 99}}), "unreadable"),
        (json.dumps({"response": {"statusCode": True}}), "unreadable"),
        (json.dumps(["x"]), "unreadable"),
        ("not json", "unreadable"),
        (None, "unreadable"),
    ],
)
def test_outcome_reads_only_the_status_or_pass(output, expected) -> None:
    assert cft.outcome(output) == expected


def test_a_function_error_never_prints_its_message() -> None:
    class Erroring(FakeCloudFront):
        def test_function(self, **kwargs):
            result = super().test_function(**kwargs)
            result["TestResult"]["FunctionErrorMessage"] = "ERR-MARKER " + FIXTURE["key"]
            return result

    ok, text = run_function_test(Erroring())
    assert not ok and "got function-error" in text
    assert "ERR-MARKER" not in text and FIXTURE["key"] not in text


def test_main_reports_exceptions_by_class_only(monkeypatch, capsys) -> None:
    class Boom(Exception):
        pass

    class Client:
        def describe_function(self, **kwargs):
            raise Boom("arn:aws:cloudfront::ACCOUNT-ID-MARKER:ERR-MARKER " + FIXTURE["key"])

    fake_boto3 = type("B", (), {"client": staticmethod(lambda name: Client())})
    monkeypatch.setitem(sys.modules, "boto3", fake_boto3)
    monkeypatch.setenv("AWS_PROFILE", "p")
    assert cft.main() == 2
    captured = capsys.readouterr()
    assert captured.err.strip() == "cdn-function-test could not run: Boom"
    assert captured.out == ""


def test_main_needs_a_profile(monkeypatch, capsys) -> None:
    monkeypatch.delenv("AWS_PROFILE", raising=False)
    assert cft.main() == 2 and cdn_check.main() == 2
    assert "AWS_PROFILE is not set" in capsys.readouterr().err


# --- cdn_check -----------------------------------------------------------------------------------

REAL = "realLegacyKey0123456789abcdefghijkl"


def check_keys() -> list[tuple[str, str, int]]:
    return [
        ("real legacy key", REAL, 200),
        ("dummy legacy key", FIXTURE["legacyKey"], 403),
        ("dummy family key", FIXTURE["key"], 403),
        ("junk key", "junk-0123456789abcdef", 403),
    ]


def test_cdn_check_passes_when_only_the_real_key_works() -> None:
    out = io.StringIO()
    ok = cdn_check.run(check_keys(), lambda k: 200 if k == REAL else 403, out)
    assert ok
    assert out.getvalue().splitlines() == [
        "ok    real legacy key: 200 (expected 200)",
        "ok    dummy legacy key: 403 (expected 403)",
        "ok    dummy family key: 403 (expected 403)",
        "ok    junk key: 403 (expected 403)",
    ]


@pytest.mark.parametrize("leaky", [FIXTURE["legacyKey"], FIXTURE["key"], "junk-0123456789abcdef"])
def test_cdn_check_fails_if_a_dummy_or_junk_key_is_served(leaky) -> None:
    out = io.StringIO()
    ok = cdn_check.run(check_keys(), lambda k: 200 if k in (REAL, leaky) else 403, out)
    assert not ok
    assert out.getvalue().count("FAIL") == 1


def test_cdn_check_fails_if_the_real_legacy_key_is_refused() -> None:
    out = io.StringIO()
    assert not cdn_check.run(check_keys(), lambda k: 403, out)
    assert "FAIL  real legacy key: 403 (expected 200)" in out.getvalue()


def test_cdn_check_prints_statuses_and_no_key() -> None:
    out = io.StringIO()
    cdn_check.run(check_keys(), lambda k: 200 if k == REAL else 403, out)
    for banned in (REAL, FIXTURE["key"], FIXTURE["legacyKey"], "junk-0123456789abcdef", "https"):
        assert banned not in out.getvalue()


def test_cdn_check_finds_exactly_one_distribution() -> None:
    class Paginator:
        def __init__(self, pages):
            self.pages = pages

        def paginate(self):
            return iter(self.pages)

    class CF:
        def __init__(self, pages):
            self.pages = pages

        def get_paginator(self, name):
            assert name == "list_distributions"
            return Paginator(self.pages)

    item = {"Comment": cdn_check.DISTRIBUTION_COMMENT, "DomainName": "d.example.invalid"}
    other = {"Comment": "something else", "DomainName": "o.example.invalid"}
    assert (
        cdn_check.domain_of(CF([{"DistributionList": {"Items": [other, item]}}]))
        == item["DomainName"]
    )
    for pages in ([{}], [{"DistributionList": {"Items": [item, item]}}]):
        with pytest.raises(LookupError):
            cdn_check.domain_of(CF(pages))


def test_cdn_check_main_reports_exceptions_by_class_only(monkeypatch, capsys) -> None:
    class CF:
        def get_paginator(self, name):
            raise KeyError("arn:aws:cloudfront::ACCOUNT-ID-MARKER:ERR-MARKER")

    fake_boto3 = type("B", (), {"client": staticmethod(lambda name: CF())})
    monkeypatch.setitem(sys.modules, "boto3", fake_boto3)
    monkeypatch.setenv("AWS_PROFILE", "p")
    assert cdn_check.main() == 2
    captured = capsys.readouterr()
    assert captured.err.strip() == "cdn-check could not run: KeyError"
    assert captured.out == ""


def test_head_status_returns_the_http_error_code_without_reading_it(monkeypatch) -> None:
    import urllib.error

    seen = []

    def refuse(request, timeout):
        seen.append(request)
        assert request.get_method() == "HEAD"
        raise urllib.error.HTTPError(request.full_url, 403, "ERR-MARKER", {}, None)

    monkeypatch.setattr(cdn_check._OPENER, "open", refuse)
    assert cdn_check.head_status("d.example.invalid", "k" * 20) == 403
    assert seen[0].full_url.startswith("https://")


def test_the_opener_ignores_proxies_and_does_not_follow_redirects(monkeypatch) -> None:
    """The real key is in the URL: it must not go through a proxy or to a redirect target."""
    import http.server
    import threading
    import urllib.error

    hits: list[str] = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_HEAD(self):  # noqa: N802
            hits.append(self.path)
            if self.path.startswith("/redirect"):
                self.send_response(302)
                self.send_header("Location", "/followed")
            else:
                self.send_response(200)
            self.end_headers()

        def log_message(self, *args):
            pass

    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        # A proxy in the environment that would swallow the request if it were used.
        monkeypatch.setenv("http_proxy", "http://127.0.0.1:9")
        monkeypatch.setenv("HTTP_PROXY", "http://127.0.0.1:9")
        monkeypatch.delenv("no_proxy", raising=False)
        monkeypatch.delenv("NO_PROXY", raising=False)
        request = cdn_check.urllib.request.Request(
            f"http://127.0.0.1:{server.server_port}/redirect?k=x", method="HEAD"
        )
        with pytest.raises(urllib.error.HTTPError) as err:
            cdn_check._OPENER.open(request, timeout=5)
        assert err.value.code == 302
        assert hits == ["/redirect?k=x"], "the redirect target was not requested"
    finally:
        server.shutdown()
