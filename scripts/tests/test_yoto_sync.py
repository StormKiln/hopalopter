"""Tests for scripts/yoto-sync.py, offline: a fake Yoto API and tiny fixture audio."""

import base64
import importlib.util
import io
import json
import shutil
import socket
import stat
import sys
import time
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

import pytest
from PIL import Image

SPEC = importlib.util.spec_from_file_location(
    "yoto_sync", Path(__file__).resolve().parents[1] / "yoto-sync.py"
)
ys = importlib.util.module_from_spec(SPEC)
sys.modules["yoto_sync"] = ys
SPEC.loader.exec_module(ys)

AUDIO = Path(__file__).resolve().parents[2] / "backend/tests/fixtures/content/legends/season-01"
MP3 = next(AUDIO.glob("*.mp3"))
META = """
collections:
  - id: legends
    title: Legends
    artwork: art/c.jpg
    seasons:
      - number: 1
        episodes: {3: {after: 1}}
      - number: 2
        title: Bonus Stories
"""


def jwt(exp: float) -> str:
    payload = base64.urlsafe_b64encode(json.dumps({"exp": exp}).encode()).rstrip(b"=").decode()
    return f"h.{payload}.s"


class FakeYoto:
    """The parts of the API the script uses. `has` holds the SHA-256s already uploaded."""

    def __init__(self) -> None:
        self.calls: list[tuple[str, str, dict, object]] = []
        self.has: set[str] = set()
        self.cards: dict[str, dict] = {}
        self.polls_needed = 1
        self.polls: dict[str, int] = {}

    def __call__(self, method, url, headers, body):
        self.calls.append((method, url, headers, body))
        u = urlsplit(url)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        if u.hostname == "signed.invalid":
            self.has.add(u.path[1:])
            return 200, b""
        if u.path == "/oauth/token":
            fresh = {"access_token": jwt(time.time() + 3600), "refresh_token": "refresh-2"}
            return 200, json.dumps(fresh).encode()
        assert headers["Authorization"].startswith("Bearer h.")
        if u.path.endswith("/uploadUrl"):
            sha = q["sha256"]
            url = None if sha in self.has else f"https://signed.invalid/{sha}"
            return 200, json.dumps({"upload": {"uploadId": sha, "uploadUrl": url}}).encode()
        if u.path.endswith("/transcoded"):
            sha = u.path.split("/")[3]
            self.polls[sha] = self.polls.get(sha, 0) + 1
            if self.polls[sha] <= self.polls_needed:
                return 202, b"{}"
            info = {"duration": 1, "fileSize": 10, "channels": "stereo", "format": "opus"}
            got = {"transcodedSha256": f"T{sha[:42]}", "transcodedInfo": info}
            return 200, json.dumps({"transcode": got}).encode()
        if u.path.endswith("/coverImage/user/me/upload"):
            return 200, b'{"coverImage": {"mediaUrl": "https://img.invalid/c"}}'
        if u.path == "/content" and method == "POST":
            card = json.loads(body)
            card.setdefault("cardId", f"card{len(self.cards) + 1}")
            self.cards[card["cardId"]] = card
            return 200, json.dumps({"card": card}).encode()
        if u.path.startswith("/content/"):
            card = self.cards.get(u.path.split("/")[2])
            return (200, json.dumps({"card": card}).encode()) if card else (404, b"{}")
        raise AssertionError(f"unexpected {method} {url}")

    def count(self, method: str, part: str) -> int:
        return sum(m == method and part in u for m, u, _, _ in self.calls)


@pytest.fixture
def content(tmp_path: Path) -> Path:
    root = tmp_path / "content"
    (root / "art").mkdir(parents=True)
    Image.new("RGB", (100, 100), (200, 0, 0)).save(root / "art/c.jpg")
    (root / "metadata.yaml").write_text(META)
    for name in ("season-01/1 One", "season-01/2 Two", "season-01/3 Three", "season-02/1 Bonus"):
        dest = root / "legends" / f"{name}.mp3"
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(MP3, dest)
        with dest.open("ab") as f:  # distinct SHA-256s
            f.write(name.encode())
    return root


@pytest.fixture
def config(tmp_path: Path) -> Path:
    c = tmp_path / "config"
    tokens = {"access_token": jwt(time.time() + 3600), "refresh_token": "refresh-1"}
    ys.write_private(c / "yoto-token.json", tokens)
    (c / "yoto-client-id").write_text("client\n")
    return c


@pytest.fixture(autouse=True)
def no_env(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("YOTO_CLIENT_ID", raising=False)


def go(api: FakeYoto, content: Path, config: Path, *args: str) -> int:
    return ys.run(["sync", str(content), *args], api, config, lambda s: None)


def test_dry_run_makes_no_requests_and_needs_no_sign_in(content, tmp_path, capsys):
    api = FakeYoto()
    assert go(api, content, tmp_path / "none") == 0
    assert api.calls == []
    assert not (content / ys.STATE_FILE).exists()
    out = capsys.readouterr().out
    assert "legends-s1/1  Legends: Season 1" in out
    assert "legends-s2/1  Legends 2: Bonus Stories" in out


def test_apply_needs_an_explicit_season(content, config):
    api = FakeYoto()
    assert go(api, content, config, "--apply") == 2
    assert api.calls == []


def test_unknown_season_lists_the_known_ones(content, config, capsys):
    assert go(FakeYoto(), content, config, "--season", "legends-s9") == 2
    assert "legends-s1, legends-s2" in capsys.readouterr().err


def test_creates_only_the_season_in_play_order(content, config):
    api = FakeYoto()
    assert go(api, content, config, "--season", "legends-s1", "--apply") == 0
    (card,) = api.cards.values()
    assert card["title"] == "Legends: Season 1"
    chapters = card["content"]["chapters"]
    assert [c["title"] for c in chapters] == ["One", "Three", "Two"]
    assert [c["overlayLabel"] for c in chapters] == ["1", "2", "3"]
    track = chapters[0]["tracks"][0]
    assert track["trackUrl"].startswith("yoto:#T")
    assert (track["type"], track["format"], track["channels"]) == ("audio", "opus", "stereo")
    assert card["metadata"]["cover"] == {"imageL": "https://img.invalid/c"}
    assert card["metadata"]["media"] == {"duration": 3, "fileSize": 30}


def test_signed_upload_never_gets_the_token(content, config):
    api = FakeYoto()
    go(api, content, config, "--season", "legends-s2", "--apply")
    puts = [h for m, _, h, _ in api.calls if m == "PUT"]
    assert puts == [{"Content-Type": "audio/mpeg"}]


def test_second_run_is_a_no_op_and_force_reuploads_no_audio(content, config, capsys):
    api = FakeYoto()
    go(api, content, config, "--season", "all", "--apply")
    before = len(api.calls)
    assert go(api, content, config, "--season", "all", "--apply") == 0
    assert len(api.calls) == before
    assert "up to date" in capsys.readouterr().out
    puts = api.count("PUT", "")
    assert go(api, content, config, "--season", "all", "--apply", "--force") == 0
    assert api.count("PUT", "") == puts
    assert len(api.cards) == 2  # updated, not duplicated


def test_update_keeps_the_card_and_choices_made_in_the_app(content, config):
    api = FakeYoto()
    go(api, content, config, "--season", "legends-s2", "--apply")
    (card,) = api.cards.values()
    card["content"]["config"] = {"resumeTimeout": 5}
    card["content"]["chapters"][0]["display"] = {"icon16x16": "yoto:#mine"}
    shutil.copy(MP3, content / "legends/season-02/2 New.mp3")
    assert go(api, content, config, "--season", "legends-s2", "--apply") == 0
    ((card_id, new),) = api.cards.items()
    assert card_id == "card1"
    assert new["content"]["config"] == {"resumeTimeout": 5}
    icons = [c["display"]["icon16x16"] for c in new["content"]["chapters"]]
    assert icons == ["yoto:#mine", ys.ICON]


def test_playlist_deleted_in_the_app_is_not_silently_remade(content, config, capsys):
    api = FakeYoto()
    go(api, content, config, "--season", "legends-s2", "--apply")
    api.cards.clear()
    assert go(api, content, config, "--season", "legends-s2", "--apply", "--force") == 2
    assert "no longer in your Yoto library" in capsys.readouterr().err
    assert api.cards == {}


def test_splits_by_size_and_by_track_count(monkeypatch):
    eps = [{"id": n, "sizeBytes": 40, "durationSec": 9} for n in range(5)]
    monkeypatch.setattr(ys, "MAX_CARD_BYTES", 100)
    assert [[e["id"] for e in p] for p in ys.split(eps)] == [[0, 1], [2, 3], [4]]
    monkeypatch.setattr(ys, "MAX_CARD_BYTES", 1000)
    monkeypatch.setattr(ys, "MAX_TRACKS", 3)
    assert [len(p) for p in ys.split(eps)] == [3, 2]
    assert ys.split([]) == []


def test_split_season_titles_say_which_part(content, monkeypatch):
    monkeypatch.setattr(ys, "MAX_TRACKS", 2)
    cards = ys.plan(content, "legends-s1")
    assert [c.title for c in cards] == ["Legends: Season 1 (1 of 2)", "Legends: Season 1 (2 of 2)"]
    assert [c.key for c in cards] == ["legends-s1/1", "legends-s1/2"]


def test_track_over_the_limit_is_an_error(content, config, monkeypatch, capsys):
    monkeypatch.setattr(ys, "MAX_TRACK_BYTES", 1)
    assert go(FakeYoto(), content, config, "--season", "legends-s2") == 2
    assert "legends-s2-e01" in capsys.readouterr().err


def test_transcode_timeout_creates_no_card(content, config, capsys):
    api = FakeYoto()
    api.polls_needed = 10**9
    assert go(api, content, config, "--season", "legends-s2", "--apply") == 2
    assert "not transcoded in time" in capsys.readouterr().err
    assert api.cards == {}


def test_expired_token_is_refreshed_and_the_new_refresh_token_kept(content, config):
    path = config / "yoto-token.json"
    ys.write_private(path, {"access_token": jwt(1), "refresh_token": "refresh-1"})
    api = FakeYoto()
    assert go(api, content, config, "--season", "legends-s2", "--apply") == 0
    assert api.count("POST", "/oauth/token") == 1
    assert json.loads(path.read_text())["refresh_token"] == "refresh-2"
    assert stat.S_IMODE(path.stat().st_mode) == 0o600


def test_not_signed_in(content, tmp_path, capsys):
    assert go(FakeYoto(), content, tmp_path / "none", "--season", "all", "--apply") == 2
    assert "make yoto-login" in capsys.readouterr().err


def test_login_uses_pkce_and_stores_the_tokens(config):
    api = FakeYoto()
    seen = {}

    def wait(url: str, state: str) -> str:
        seen.update({k: v[0] for k, v in parse_qs(urlsplit(url).query).items()})
        assert seen["state"] == state
        return "the-code"

    (config / "yoto-token.json").unlink()
    ys.Auth(config, api).login(wait)
    form = {k: v[0] for k, v in parse_qs(api.calls[0][3].decode()).items()}
    digest = ys.hashlib.sha256(form["code_verifier"].encode()).digest()
    assert base64.urlsafe_b64encode(digest).rstrip(b"=").decode() == seen["code_challenge"]
    assert (form["code"], form["client_id"]) == ("the-code", "client")
    scopes = {"user:content:view", "user:content:manage", "offline_access"}
    assert set(seen["scope"].split()) == scopes
    assert (config / "yoto-token.json").is_file()


def test_callback_checks_the_state():
    assert ys.parse_callback("/callback?code=c&state=s", "s") == "c"
    assert ys.parse_callback("/callback?code=c&state=other", "s") is None
    assert ys.parse_callback("/favicon.ico", "s") is None
    with pytest.raises(ys.YotoError, match="denied"):
        ys.parse_callback("/callback?error=denied&state=s", "s")


def test_only_https_is_sent():
    with pytest.raises(ys.YotoError, match="not https"):
        ys.http_send("GET", "http://example.invalid/", {}, None)


def test_login_port_in_use_is_explained(monkeypatch):
    with socket.create_server(("127.0.0.1", 0)) as taken:
        port = taken.getsockname()[1]
        monkeypatch.setattr(ys, "REDIRECT", f"http://127.0.0.1:{port}/callback")
        with pytest.raises(ys.YotoError, match=f"cannot listen on port {port}"):
            ys.browser_code("https://login.invalid/", "s")


def test_cover_shows_the_whole_artwork_at_the_card_shape(tmp_path):
    art = Image.new("RGB", (1400, 1400), (200, 0, 0))
    art.paste((0, 200, 0), (0, 0, 60, 1400))  # a left edge that a crop would lose
    art.save(tmp_path / "a.png")
    cover = Image.open(io.BytesIO(ys.render_cover(tmp_path / "a.png")))
    assert (cover.format, cover.size) == ("JPEG", ys.COVER_SIZE)
    r, g, _ = cover.getpixel((5, ys.COVER_SIZE[1] // 2))
    assert g > 150 > r


def test_size_is_what_yoto_stores_not_the_source():
    assert ys.stored_size({"sizeBytes": 34_000_000, "durationSec": 1238}) == 14_856_000
    assert ys.stored_size({"sizeBytes": 1000, "durationSec": 1238}) == 1000
