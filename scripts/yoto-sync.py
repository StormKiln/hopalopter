#!/usr/bin/env python3
"""Make one Yoto playlist per season of content/ (see "Yoto cards" in content/README.md).

Run it with `make yoto-login` once, then `make content-yoto` (dry run) or
`make content-yoto SEASON=<season id> APPLY=1`. A season over a card's limits becomes several
playlists. Linking a playlist to a physical card is done by hand in the Yoto app.

CONTENT_DIR/yoto-cards.json remembers which playlist belongs to which season, so a later run
updates that playlist instead of making a second one.

Usage: yoto-sync.py login
       yoto-sync.py sync CONTENT_DIR [--season ID|all] [--apply] [--force]
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import http.client
import http.server
import io
import json
import os
import secrets
import sys
import time
import urllib.error
import urllib.request
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, quote, urlencode, urlsplit

from mwp.content import AUDIO_TYPES, ContentError, collect
from PIL import Image, ImageEnhance, ImageFilter, ImageOps

API = "https://api.yotoplay.com"
LOGIN = "https://login.yotoplay.com"
REDIRECT = "http://127.0.0.1:8787/callback"
# `manage` is documented to include `view`, but reading a playlist back is refused without it.
SCOPE = "user:content:view user:content:manage offline_access"
USER_AGENT = "hopalopter-yoto-sync/1.0"
CONFIG_DIR = Path("~/.config/hopalopter").expanduser()
STATE_FILE = "yoto-cards.json"

# https://us.yotoplay.com/make-your-own, "How much can I put on each card?"
MAX_TRACKS = 100
MAX_CARD_BYTES = 500_000_000
MAX_TRACK_BYTES = 100_000_000
MAX_TRACK_SECONDS = 3600
MAX_TITLE = 140
# Yoto stores uploads as Opus: 93 kbit/s on average over 28 stories, 80-104 for one story.
STORED_BYTES_PER_SECOND = 12_000
COVER_SIZE = (638, 1011)  # the API's default cover; it crops anything of another shape
COVER_STYLE = 1  # raise when `render_cover` changes, so existing playlists get the new cover
# The public icon the Yoto docs use; the player shows the story number over it.
ICON = "yoto:#aUm9i3ex3qqAMYBv-i-O-pYMKuMJGICtR3Vhf289u2Q"

POLL_SECONDS = 2.0
TRANSCODE_TIMEOUT = 900.0


class YotoError(Exception):
    """A problem to show the user, without a traceback. Never holds a token or signed URL."""


# --- HTTP -----------------------------------------------------------------------------------

# (method, url, headers, body: bytes | file path | None) -> (status, response body)
Send = Callable[[str, str, dict[str, str], bytes | Path | None], tuple[int, bytes]]


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """The API does not redirect; following one could carry the token to another host."""

    def redirect_request(self, *args: Any, **kwargs: Any) -> None:
        return None


def http_send(
    method: str, url: str, headers: dict[str, str], body: bytes | Path | None
) -> tuple[int, bytes]:
    parts = urlsplit(url)
    if parts.scheme != "https":
        raise YotoError(f"refusing a URL that is not https (host {parts.hostname})")
    headers = {"User-Agent": USER_AGENT, **headers}
    stream = body.open("rb") if isinstance(body, Path) else None
    if isinstance(body, Path):
        headers["Content-Length"] = str(body.stat().st_size)
    try:
        req = urllib.request.Request(url, data=stream or body, headers=headers, method=method)
        with urllib.request.build_opener(_NoRedirect).open(req, timeout=300) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except (OSError, http.client.HTTPException) as e:  # URLError is an OSError
        reason = getattr(e, "reason", None) or type(e).__name__
        raise YotoError(f"{method} to {parts.hostname} failed: {reason}") from None
    finally:
        if stream:
            stream.close()


def _json(data: bytes, what: str) -> dict[str, Any]:
    try:
        value = json.loads(data)
    except ValueError:
        value = None
    if not isinstance(value, dict):
        raise YotoError(f"{what}: the response is not a JSON object")
    return value


def _failure(what: str, status: int, data: bytes) -> YotoError:
    """The API's own error message; other bodies are not echoed."""
    try:
        err = json.loads(data)
        err = err.get("error_description") or err.get("error") or err.get("message")
        detail = err.get("message") if isinstance(err, dict) else err
    except (ValueError, AttributeError):
        detail = None
    return YotoError(f"{what} failed (HTTP {status})" + (f": {detail}" if detail else ""))


def write_private(path: Path, value: dict[str, Any]) -> None:
    """Replace `path` atomically; readable by the user only."""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.unlink(missing_ok=True)
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f:
        json.dump(value, f, indent=2, ensure_ascii=False)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    tmp.replace(path)


# --- Sign-in --------------------------------------------------------------------------------


def client_id(config: Path) -> str:
    path = config / "yoto-client-id"
    value = os.environ.get("YOTO_CLIENT_ID") or (path.read_text() if path.is_file() else "")
    if not value.strip():
        raise YotoError(
            f"no Yoto client id: create a public client at https://dashboard.yoto.dev/ with the "
            f"callback URL {REDIRECT}, then put its client id in {path}"
        )
    return value.strip()


def token_expiry(token: str) -> float:
    """The `exp` claim of a JWT; 0 (expired) if it cannot be read."""
    try:
        payload = token.split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        return float(claims["exp"])
    except (IndexError, KeyError, TypeError, ValueError):
        return 0.0


class Auth:
    def __init__(self, config: Path, send: Send) -> None:
        self.config, self.send = config, send
        self.path = config / "yoto-token.json"

    def _exchange(self, fields: dict[str, str], old_refresh: str | None) -> str:
        status, data = self.send(
            "POST",
            f"{LOGIN}/oauth/token",
            {"Content-Type": "application/x-www-form-urlencoded"},
            urlencode({"client_id": client_id(self.config), **fields}).encode(),
        )
        if status != 200:
            err = _failure("Yoto sign-in", status, data)
            raise YotoError(f"{err}; run `make yoto-login`") from None
        got = _json(data, "Yoto sign-in")
        access, refresh = got.get("access_token"), got.get("refresh_token") or old_refresh
        if not access or not refresh:
            raise YotoError("Yoto sign-in: the response has no access and refresh token")
        # Refresh tokens are single use: store the new one before anything can fail.
        write_private(self.path, {"access_token": access, "refresh_token": refresh})
        return access

    def token(self) -> str:
        if not self.path.is_file():
            raise YotoError("not signed in to Yoto: run `make yoto-login`")
        saved = _json(self.path.read_bytes(), str(self.path))
        access, refresh = saved.get("access_token"), saved.get("refresh_token")
        if access and token_expiry(access) > time.time() + 60:
            return access
        if not refresh:
            raise YotoError("not signed in to Yoto: run `make yoto-login`")
        return self._exchange({"grant_type": "refresh_token", "refresh_token": refresh}, refresh)

    def login(self, wait_for_code: Callable[[str, str], str]) -> None:
        verifier, state = secrets.token_urlsafe(64), secrets.token_urlsafe(24)
        digest = hashlib.sha256(verifier.encode()).digest()
        query = {
            "audience": API,
            "scope": SCOPE,
            "response_type": "code",
            "client_id": client_id(self.config),
            "code_challenge": base64.urlsafe_b64encode(digest).rstrip(b"=").decode(),
            "code_challenge_method": "S256",
            "redirect_uri": REDIRECT,
            "state": state,
        }
        code = wait_for_code(f"{LOGIN}/authorize?{urlencode(query)}", state)
        self._exchange(
            {
                "grant_type": "authorization_code",
                "code": code,
                "code_verifier": verifier,
                "redirect_uri": REDIRECT,
            },
            None,
        )


def parse_callback(path: str, state: str) -> str | None:
    """The code from a callback request; None for any other request (such as a favicon)."""
    parts = urlsplit(path)
    q = parse_qs(parts.query)
    if parts.path != urlsplit(REDIRECT).path or q.get("state") != [state]:
        return None
    if "code" not in q:
        reason = (q.get("error_description") or q.get("error") or ["no code"])[0]
        raise YotoError(f"Yoto sign-in was not completed: {reason}")
    return q["code"][0]


def browser_code(url: str, state: str, timeout: float = 300) -> str:
    """Print the sign-in URL and serve the loopback callback until the code arrives."""
    result: list[str | YotoError] = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            try:
                code = parse_callback(self.path, state)
            except YotoError as e:
                code = None
                result.append(e)
            if code:
                result.append(code)
            text = (
                b"Signed in. You can close this tab."
                if code
                else b"Not signed in. See the terminal."
            )
            self.send_response(200 if code else 400)
            self.send_header("Content-Type", "text/plain")
            self.end_headers()
            self.wfile.write(text)

        def log_message(self, *args: Any) -> None:  # the request line holds the code
            pass

    redirect = urlsplit(REDIRECT)
    try:
        server = http.server.HTTPServer((redirect.hostname or "", redirect.port or 0), Handler)
    except OSError as e:
        raise YotoError(
            f"cannot listen on port {redirect.port} for the sign-in ({e.strerror}). `make "
            f"backend-local` uses it too; `lsof -nP -iTCP:{redirect.port}` shows what has it"
        ) from None
    with server:
        print(f"Open this URL in your browser to sign in to Yoto:\n\n{url}\n", flush=True)
        server.timeout = 1
        deadline = time.monotonic() + timeout
        while not result and time.monotonic() < deadline:
            server.handle_request()
    if not result:
        raise YotoError("timed out waiting for the Yoto sign-in")
    if isinstance(result[0], YotoError):
        raise result[0]
    return result[0]


# --- Planning -------------------------------------------------------------------------------


@dataclass
class Card:
    key: str  # `<season id>/<part>`, the key in the state file
    title: str
    description: str | None
    cover: Path | None
    episodes: list[dict[str, Any]]  # catalog episodes, in play order
    files: list[Path]

    @property
    def size(self) -> int:
        return sum(stored_size(e) for e in self.episodes)

    @property
    def seconds(self) -> float:
        return sum(e["durationSec"] for e in self.episodes)

    def fingerprint(self) -> str:
        """Changes when anything the playlist shows or plays does."""
        cover = hashlib.sha256(self.cover.read_bytes()).hexdigest() if self.cover else None
        tracks = [[e["sha256"], e["title"], e["number"]] for e in self.episodes]
        value = json.dumps([self.title, self.description, cover, COVER_STYLE, tracks])
        return hashlib.sha256(value.encode()).hexdigest()


def stored_size(episode: dict[str, Any]) -> int:
    """About what Yoto keeps of a story; the real size is checked after transcoding."""
    return min(episode["sizeBytes"], round(episode["durationSec"] * STORED_BYTES_PER_SECOND))


def render_cover(path: Path) -> bytes:
    """The whole artwork across the card's width, over a blurred, darker copy filling the rest."""
    with Image.open(path) as im:
        art = im.convert("RGB")
    back = ImageOps.fit(art, COVER_SIZE).filter(ImageFilter.GaussianBlur(30))
    back = ImageEnhance.Brightness(back).enhance(0.7)
    front = ImageOps.contain(art, COVER_SIZE)
    x, y = ((b - f) // 2 for b, f in zip(COVER_SIZE, front.size, strict=True))
    back.paste(front, (x, y))
    out = io.BytesIO()
    back.save(out, "JPEG", quality=92)
    return out.getvalue()


def split(episodes: list[dict[str, Any]]) -> list[list[dict[str, Any]]]:
    """Fill cards in order, so a story added at the end only changes the last one."""
    parts: list[list[dict[str, Any]]] = []
    size = 0
    for e in episodes:
        if not parts or len(parts[-1]) == MAX_TRACKS or size + stored_size(e) > MAX_CARD_BYTES:
            parts.append([])
            size = 0
        parts[-1].append(e)
        size += stored_size(e)
    return parts


def plan(content: Path, season: str) -> list[Card]:
    catalog, sources = collect(content, 0)
    collections = {c["id"]: c for c in catalog["collections"]}
    seasons = sorted(
        catalog["seasons"], key=lambda s: (collections[s["collectionId"]]["order"], s["order"])
    )
    if season != "all":
        known = [s["id"] for s in seasons]
        seasons = [s for s in seasons if s["id"] == season]
        if not seasons:
            raise YotoError(f"no season {season!r}; the seasons are: {', '.join(known)}")
    cards: list[Card] = []
    problems: list[str] = []
    for s in seasons:
        episodes = [e for e in catalog["episodes"] if e["seasonId"] == s["id"]]
        episodes.sort(key=lambda e: (e["order"], e["number"]))
        for e in episodes:
            if e["sizeBytes"] > MAX_TRACK_BYTES or e["durationSec"] > MAX_TRACK_SECONDS:
                problems.append(f"{e['id']} is over Yoto's limit for one track (100 MB, 1 hour)")
        collection = collections[s["collectionId"]]
        label = f"Season {s['number']}"
        title = f"{collection['title']}: {label}"
        if s["title"] != label:
            title = f"{collection['title']} {s['number']}: {s['title']}"
        art = s.get("artwork") or collection.get("artwork")
        parts = split(episodes)
        for n, part in enumerate(parts, start=1):
            suffix = f" ({n} of {len(parts)})" if len(parts) > 1 else ""
            cards.append(
                Card(
                    key=f"{s['id']}/{n}",
                    title=title[: MAX_TITLE - len(suffix)] + suffix,
                    description=s.get("description"),
                    cover=sources[art] if art else None,
                    episodes=part,
                    files=[sources[e["audioPath"]] for e in part],
                )
            )
    if problems:
        raise YotoError("\n".join(problems))
    return cards


# --- Yoto API -------------------------------------------------------------------------------


class Yoto:
    def __init__(self, auth: Auth, send: Send, sleep: Callable[[float], None] = time.sleep) -> None:
        self.auth, self.send, self.sleep = auth, send, sleep

    def _call(
        self,
        method: str,
        path: str,
        body: bytes | Path | None = None,
        content_type: str | None = None,
    ) -> tuple[int, bytes]:
        headers = {"Authorization": f"Bearer {self.auth.token()}", "Accept": "application/json"}
        if content_type:
            headers["Content-Type"] = content_type
        return self.send(method, API + path, headers, body)

    def _ok(self, what: str, *args: Any) -> dict[str, Any]:
        status, data = self._call(*args)
        if not 200 <= status < 300:
            raise _failure(what, status, data)
        return _json(data, what)

    def upload_audio(self, path: Path, sha256: str, content_type: str) -> dict[str, Any]:
        """Upload (unless Yoto has the file already) and return its `transcode` object."""
        query = urlencode({"sha256": sha256, "filename": path.name})
        got = self._ok("upload URL", "GET", f"/media/transcode/audio/uploadUrl?{query}")
        upload = got.get("upload") or {}
        upload_id = upload.get("uploadId")
        if not upload_id:
            raise YotoError("upload URL: the response has no uploadId")
        if url := upload.get("uploadUrl"):
            # A signed URL: it must not be given the token.
            status, data = self.send("PUT", url, {"Content-Type": content_type}, path)
            if not 200 <= status < 300:
                raise YotoError(f"uploading {path.name} failed (HTTP {status})")
        return self._transcoded(upload_id, path.name)

    def _transcoded(self, upload_id: str, name: str) -> dict[str, Any]:
        waited, status = 0.0, 0
        while waited < TRANSCODE_TIMEOUT:
            status, data = self._call(
                "GET", f"/media/upload/{quote(upload_id, safe='')}/transcoded?loudnorm=false"
            )
            if status in (401, 403):
                raise _failure(f"transcoding {name}", status, data)
            if status == 200:
                transcode = _json(data, f"transcoding {name}").get("transcode") or {}
                if transcode.get("transcodedSha256"):
                    return transcode
            self.sleep(POLL_SECONDS)
            waited += POLL_SECONDS
        raise YotoError(f"{name} was not transcoded in time (last HTTP {status}); run again later")

    def upload_cover(self, jpeg: bytes) -> str:
        query = urlencode({"autoconvert": "true", "coverType": "default"})
        got = self._ok(
            "cover upload",
            "POST",
            f"/media/coverImage/user/me/upload?{query}",
            jpeg,
            "image/jpeg",
        )
        url = (got.get("coverImage") or {}).get("mediaUrl")
        if not url:
            raise YotoError("cover upload: the response has no mediaUrl")
        return url

    def get_card(self, card_id: str) -> dict[str, Any] | None:
        status, data = self._call("GET", f"/content/{quote(card_id, safe='')}")
        if status == 404:
            return None
        if status != 200:
            raise _failure("reading the playlist", status, data)
        card = _json(data, "reading the playlist").get("card") or {}
        return None if card.get("deleted") else card

    def save_card(self, body: dict[str, Any]) -> str:
        data = json.dumps(body).encode()
        got = self._ok("saving the playlist", "POST", "/content", data, "application/json")
        card_id = (got.get("card") or got).get("cardId")
        if not card_id:
            raise YotoError("saving the playlist: the response has no cardId")
        return card_id


def card_body(
    card: Card,
    transcodes: list[dict[str, Any]],
    cover_url: str | None,
    existing: dict[str, Any] | None,
) -> dict[str, Any]:
    """The POST /content body. An update keeps the settings and icons chosen in the Yoto app."""
    old = (existing or {}).get("content") or {}
    icons: dict[str, Any] = {}
    for ch in old.get("chapters") or []:
        for t in ch.get("tracks") or []:
            icons[t.get("trackUrl")] = (ch.get("display"), t.get("display"))
    chapters = []
    for n, (e, t) in enumerate(zip(card.episodes, transcodes, strict=True), start=1):
        info = t.get("transcodedInfo") or {}
        url = f"yoto:#{t['transcodedSha256']}"
        chapter_icon, track_icon = icons.get(url, (None, None))
        facts = {
            "title": e["title"],
            "key": f"{n:02d}",
            "overlayLabel": str(e["number"]),
            "duration": info.get("duration") or round(e["durationSec"]),
            "fileSize": info.get("fileSize") or e["sizeBytes"],
        }
        track = {
            **facts,
            "trackUrl": url,
            "type": "audio",
            "format": info.get("format") or "",
            "display": track_icon or {"icon16x16": ICON},
        }
        if info.get("channels") in ("mono", "stereo"):
            track["channels"] = info["channels"]
        chapters.append(
            {**facts, "display": chapter_icon or {"icon16x16": ICON}, "tracks": [track]}
        )
    size = sum(c["fileSize"] for c in chapters)
    if size > MAX_CARD_BYTES:
        raise YotoError(f"{card.title}: {_mb(size)} after transcoding, over a card's 500 MB")
    metadata: dict[str, Any] = {**((existing or {}).get("metadata") or {}), "category": "stories"}
    metadata["media"] = {"duration": sum(c["duration"] for c in chapters), "fileSize": size}
    if card.description:
        metadata["description"] = card.description
    if cover_url:
        metadata["cover"] = {"imageL": cover_url}
    body = {
        "title": card.title,
        "content": {**old, "chapters": chapters},
        "metadata": metadata,
    }
    if existing:
        body["cardId"] = existing["cardId"]
    return body


# --- Commands -------------------------------------------------------------------------------


def _mb(n: float) -> str:
    return f"{n / 1e6:.0f} MB"


def load_state(path: Path) -> dict[str, Any]:
    return _json(path.read_bytes(), str(path)) if path.is_file() else {}


def sync(content: Path, season: str, apply: bool, force: bool, yoto: Yoto) -> None:
    cards = plan(content, season)
    state_path = content / STATE_FILE
    state = load_state(state_path)
    print("Yoto sync: " + ("APPLY" if apply else "DRY RUN (nothing is uploaded)"))
    for card in cards:
        saved = state.get(card.key)
        fingerprint = card.fingerprint()
        action = "create" if not saved else "update"
        if saved and saved["fingerprint"] == fingerprint and not force:
            action = "up to date"
        print(
            f"\n{card.key}  {card.title}\n  {action}: {len(card.episodes)} stories, "
            f"about {_mb(card.size)} on Yoto, {card.seconds / 3600:.1f} h",
            flush=True,
        )
        if not apply or action == "up to date":
            continue
        existing = None
        if saved:
            existing = yoto.get_card(saved["cardId"])
            if existing is None:
                raise YotoError(
                    f"the playlist {card.title!r} is no longer in your Yoto library. To make a "
                    f"new one, remove {card.key!r} from {state_path} and run again"
                )
        transcodes = []
        for n, (e, path) in enumerate(zip(card.episodes, card.files, strict=True), start=1):
            print(f"  [{n}/{len(card.files)}] {e['title']} ({_mb(e['sizeBytes'])})", flush=True)
            transcodes.append(yoto.upload_audio(path, e["sha256"], AUDIO_TYPES[e["format"]]))
        cover = yoto.upload_cover(render_cover(card.cover)) if card.cover else None
        card_id = yoto.save_card(card_body(card, transcodes, cover, existing))
        state[card.key] = {"cardId": card_id, "fingerprint": fingerprint, "title": card.title}
        write_private(state_path, state)
        print(f"  saved as playlist {card_id}")
    planned = {c.key for c in cards}
    for key in sorted(set(state) - planned):
        if season == "all" or key.rsplit("/", 1)[0] == season:
            print(f"\nnote: {key} ({state[key]['title']!r}) is no longer needed; delete it in Yoto")


def run(
    argv: list[str],
    send: Send = http_send,
    config: Path = CONFIG_DIR,
    sleep: Callable[[float], None] = time.sleep,
) -> int:
    parser = argparse.ArgumentParser(description="One Yoto playlist per season of content/.")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("login")
    p = sub.add_parser("sync")
    p.add_argument("content", type=Path)
    p.add_argument("--season", help="a season id such as legends-s12, or `all`")
    p.add_argument("--apply", action="store_true")
    p.add_argument("--force", action="store_true", help="also update playlists that are up to date")
    args = parser.parse_args(argv)
    auth = Auth(config, send)
    try:
        if args.command == "login":
            auth.login(browser_code)
            print("Signed in to Yoto.")
            return 0
        if args.apply and not args.season:
            raise YotoError("--apply needs --season: a season id, or `all`")
        yoto = Yoto(auth, send, sleep)
        sync(args.content, args.season or "all", args.apply, args.force, yoto)
    except (YotoError, ContentError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(run(sys.argv[1:]))
