#!/usr/bin/env python3
"""Fill content/ from the patron's private Patreon RSS feeds: story descriptions, artwork and
the stories the library is missing (see "Patreon import" in content/README.md).

Run it with `make content-patreon` (dry run) or `make content-patreon APPLY=1`. A dry run reads
the feeds and downloads cover images into a cache outside content/, then prints the plan; it
writes nothing under content/. Apply downloads the missing audio, writes content/metadata.yaml
and content/art/, and puts the new audio into the season folders.

The feed URLs are secrets: they are read from a file, passed to curl on stdin, and every URL is
redacted from messages. Downloads are untrusted: they are checked by magic bytes and size, are
only ever read, and land in their own directories first.

Usage: patreon-import.py CONTENT_DIR --feeds FILE [--apply] [--force] [--overrides FILE]
                         [--cache-dir DIR]
"""

from __future__ import annotations

import argparse
import copy
import difflib
import hashlib
import html.parser
import os
import re
import shutil
import subprocess
import sys
import traceback
import unicodedata
import xml.etree.ElementTree as ET
from collections import Counter
from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import UTC, datetime
from email.utils import parsedate_to_datetime
from pathlib import Path
from urllib.parse import quote, urlsplit

import yaml
from mutagen.mp3 import MP3
from mutagen.mp4 import MP4
from mwp.content import AUDIO_FORMATS, ContentError, episode_sequence, parse_filename

USER_AGENT = "hopalopter-content-import/1.0"
BONUS_SEASON_TITLE = "Bonus Stories"
MAX_IMAGE_PX = 1400
TARGET_IMAGE_BYTES = 900_000
MAX_IMAGE_DOWNLOAD = 40 << 20
MAX_AUDIO_DOWNLOAD = 2 << 30
MIN_AUDIO_BYTES = 100_000
FUZZY_MIN = 0.6  # similarity (difflib ratio of normalised titles) needed for a fuzzy match
FUZZY_MARGIN = 0.05  # a rival this close to a fuzzy match makes it ambiguous
SPLIT_MIN = 0.9  # a library story this close to one "A / B" part of a feed title
STAGING = ".patreon-staging"


@dataclass(frozen=True)
class Spec:
    """One feed's collection. `title` and `subtitle` only matter when it has to be created."""

    id: str
    title: str
    subtitle: str | None = None
    season_title: str | None = None  # a single season holding every item, numbered by title
    numbered: bool = False


# Feed channel title -> collection. The order is the order of new collections in metadata.yaml.
COLLECTIONS: dict[str, Spec] = {
    "Legends of Magic Woods": Spec("legends", "Legends of Magic Woods"),
    "The Worlds Beyond Magic Woods": Spec("worlds-beyond", "Worlds Beyond Magic Woods"),
    "MORE Magic Woods!": Spec("magic-woods", "Magic Woods"),
    "Magic Woods Questions": Spec(
        "questions",
        "Magic Woods Questions",
        subtitle="Author Q&A",
        season_title="Questions",
        numbered=True,
    ),
}


class PatreonError(Exception):
    """A problem with a clear message (never carrying a URL)."""


# --- URL redaction ------------------------------------------------------------------------

_URL = re.compile(r"[a-zA-Z][a-zA-Z0-9+.-]*://[^\s'\"<>]+")


def redact(text: str, secrets: tuple[str, ...] = ()) -> str:
    """Replace the known secrets, then anything that looks like a URL."""
    for s in sorted(secrets, key=len, reverse=True):
        if s:
            text = text.replace(s, "<url>")
    return _URL.sub("<url>", text)


# --- text ---------------------------------------------------------------------------------


def normalise(title: str) -> str:
    """Matching key: NFKD, ASCII, lowercase, apostrophes dropped, punctuation as one space."""
    s = unicodedata.normalize("NFKD", title).encode("ascii", "ignore").decode().lower()
    s = re.sub(r"['`]", "", s)  # "’" is not ASCII, so NFKD+ignore already dropped it
    return " ".join(re.sub(r"[^a-z0-9]+", " ", s).split())


def slug(title: str) -> str:
    return normalise(title).replace(" ", "-") or "untitled"


_BLOCKS = {"p", "div", "li", "ul", "ol", "tr", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6"}


class _Text(html.parser.HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.parts: list[str] = []
        self._skip = 0

    def handle_starttag(self, tag: str, attrs: list) -> None:
        if tag in ("script", "style"):
            self._skip += 1
        elif tag == "br":
            self.parts.append("\x01")
        elif tag in _BLOCKS:
            self.parts.append("\x00")

    def handle_endtag(self, tag: str) -> None:
        if tag in ("script", "style"):
            self._skip = max(0, self._skip - 1)
        elif tag in _BLOCKS:
            self.parts.append("\x00")

    def handle_data(self, data: str) -> None:
        if not self._skip:
            self.parts.append(data)


def html_to_text(markup: str) -> str:
    """Plain text: entities decoded, runs of whitespace collapsed, paragraphs kept (blank line
    between them), `<br>` as a line break."""
    p = _Text()
    p.feed(markup)
    p.close()
    paragraphs = []
    for chunk in "".join(p.parts).split("\x00"):
        lines = [" ".join(line.split()) for line in chunk.split("\x01")]
        text = "\n".join(line for line in lines if line)
        if text:
            paragraphs.append(text)
    return "\n\n".join(paragraphs)


def filename_title(title: str) -> str:
    """A feed title as the `<title>` of `<N> <title>.<ext>`: curly apostrophes and quotes like
    the library, no path or reserved characters."""
    t = unicodedata.normalize("NFC", title).replace("'", "’")
    t = re.sub(r'"([^"]*)"', r"“\1”", t).replace('"', "")
    t = re.sub(r"\s*[/\\:|]\s*", " - ", t)
    t = re.sub(r"[*?<>\x00-\x1f\x7f]", "", t)
    t = " ".join(t.split()).lstrip(".").encode()[:200].decode(errors="ignore").strip()
    if not t:
        raise PatreonError(f"title {title!r} has nothing usable for a filename")
    return t


# --- feed ---------------------------------------------------------------------------------

_ITUNES = "{http://www.itunes.com/dtds/podcast-1.0.dtd}"
_CHAPTER = re.compile(r"Chapter\s+(\d+)\s*:\s*(.+)", re.IGNORECASE | re.DOTALL)
_BONUS = re.compile(r"Bonus\s+\w+\s*:\s*(.+)", re.IGNORECASE | re.DOTALL)
_NUMBER = re.compile(r"#\s*(\d+)")


@dataclass
class Item:
    key: str  # "ch<N>" or "bonus-<slug>": how overrides name an item
    title: str  # without the "Chapter N:" / "Bonus ...:" prefix
    norm: str
    chapter: int | None
    bonus: bool
    text: str
    pub: datetime
    feed_season: int | None
    audio_type: str
    audio_len: int | None
    image_url: str | None = field(default=None, repr=False)
    audio_url: str = field(default="", repr=False)

    @property
    def label(self) -> str:
        return f"{self.key} {self.title!r}"


@dataclass
class Feed:
    channel: str
    image_url: str | None
    items: list[Item]
    notes: list[str] = field(default_factory=list)


def _is_int(v: object) -> bool:
    return isinstance(v, int) and not isinstance(v, bool)


def _int(text: str | None) -> int | None:
    try:
        return int(text) if text is not None else None
    except ValueError:
        return None


def parse_feed(data: bytes) -> Feed:
    wide = data.startswith((b"\xff\xfe", b"\xfe\xff", b"\x00\x00\xfe\xff")) or b"\x00" in data[:64]
    if wide or re.search(rb"<!(DOCTYPE|ENTITY)", data, re.IGNORECASE):
        raise PatreonError(
            "the feed declares a DOCTYPE/ENTITY (or is not UTF-8), which a podcast feed never needs"
        )
    try:
        root = ET.fromstring(data)
    except ET.ParseError as e:
        raise PatreonError(f"the feed is not valid XML: {e}") from None
    ch = root.find("channel")
    if ch is None or not (ch.findtext("title") or "").strip():
        raise PatreonError("the feed has no channel title")
    channel = ch.findtext("title", "").strip()
    spec = COLLECTIONS.get(channel)
    img = ch.find(f"{_ITUNES}image")
    image_url = (img.get("href") if img is not None else None) or ch.findtext("image/url")
    items: list[Item] = []
    for n, it in enumerate(ch.findall("item"), start=1):
        raw = (it.findtext("title") or "").strip()
        enc = it.find("enclosure")
        if not raw or enc is None or not enc.get("url"):
            raise PatreonError(f"{channel}: item #{n} has no title or enclosure")
        try:
            pub = parsedate_to_datetime(it.findtext("pubDate") or "")
        except (TypeError, ValueError):
            raise PatreonError(f"{channel}: {raw!r} has no valid pubDate") from None
        if pub.tzinfo is None:
            pub = pub.replace(tzinfo=UTC)
        chapter: int | None = None
        etype = (it.findtext(f"{_ITUNES}episodeType") or "").strip().lower()
        title = raw
        if spec is not None and spec.numbered:
            m = _NUMBER.search(raw)
            chapter = int(m.group(1)) if m else None
            bonus = chapter is None
        else:
            by_chapter, by_bonus = _CHAPTER.fullmatch(raw), _BONUS.fullmatch(raw)
            prefixed = by_chapter or by_bonus
            title = prefixed.group(prefixed.lastindex).strip() if prefixed else raw
            # The feed's episodeType decides: "bonus" is a bonus whatever the title says.
            bonus = etype == "bonus" or by_chapter is None
            chapter = None if bonus else int(by_chapter.group(1))
        ihref = it.find(f"{_ITUNES}image")
        items.append(
            Item(
                key=f"ch{chapter}" if chapter is not None else f"bonus-{slug(title)}",
                title=title,
                norm=normalise(title),
                chapter=chapter,
                bonus=bonus,
                text=html_to_text(it.findtext("description") or ""),
                pub=pub,
                feed_season=_int(it.findtext(f"{_ITUNES}season")),
                audio_type=(enc.get("type") or "").lower(),
                audio_len=_int(enc.get("length")),
                image_url=ihref.get("href") if ihref is not None else None,
                audio_url=enc.get("url", ""),
            )
        )
    seen: set[str] = set()
    unique: list[Item] = []
    notes: list[str] = []
    for i in items:
        if i.key in seen:
            notes.append(
                f"{i.key}: the feed has it twice; the later one ({i.title!r}) is skipped "
                "(match:, place: or ignore: in the overrides file settle it)"
            )
        else:
            seen.add(i.key)
            unique.append(i)
    return Feed(channel, image_url, unique, notes)


# --- library ------------------------------------------------------------------------------


@dataclass(frozen=True)
class Story:
    cid: str
    season: int
    number: int  # the file number: part of the id, never changes
    title: str
    norm: str

    @property
    def id(self) -> str:
        return f"{self.cid}-s{self.season}-e{self.number:02d}"


_SEASON_DIR = re.compile(r"season-(\d+)")


class Library:
    """A collection's stories on disk, in story order (honouring `after` in metadata)."""

    def __init__(self, content: Path, cid: str, coll_meta: dict | None) -> None:
        self.cid = cid
        found: dict[int, dict[int, Story]] = {}
        base = content / cid
        for d in sorted(base.iterdir()) if base.is_dir() else []:
            m = _SEASON_DIR.fullmatch(d.name)
            if not (m and d.is_dir()):
                continue
            season = int(m.group(1))
            for f in sorted(d.iterdir()):
                if (
                    f.name.startswith(".")
                    or not f.is_file()
                    or f.suffix.lower() not in AUDIO_FORMATS
                ):
                    continue
                try:
                    number, title = parse_filename(f.name)
                except ContentError as e:
                    raise PatreonError(str(e)) from None
                found.setdefault(season, {})[number] = Story(
                    cid, season, number, title, normalise(title)
                )
        self.seasons = found
        self.stories: list[Story] = []
        for season in sorted(found):
            afters = {
                n: e["after"]
                for n, e in _episode_meta(coll_meta, season).items()
                if n in found[season] and isinstance(e, dict) and _is_int(e.get("after"))
            }
            try:
                seq = episode_sequence(found[season], afters)
            except ContentError as e:
                raise PatreonError(f"{cid} season {season}: {e}") from None
            self.stories.extend(found[season][n] for n in seq)
        self.index = {s.id: i for i, s in enumerate(self.stories)}
        self.by_id = {s.id: s for s in self.stories}

    def sequence(self, season: int) -> list[int]:
        return [s.number for s in self.stories if s.season == season]


def _season_meta(coll: dict | None, season: int) -> dict | None:
    for s in (coll or {}).get("seasons") or []:
        if isinstance(s, dict) and s.get("number") == season:
            return s
    return None


def _episode_meta(coll: dict | None, season: int) -> dict:
    return ((_season_meta(coll, season) or {}).get("episodes")) or {}


# --- overrides ----------------------------------------------------------------------------


@dataclass
class Overrides:
    match: dict[str, str] = field(default_factory=dict)  # item key -> episode id
    ignore: set[str] = field(default_factory=set)
    place: dict[str, tuple[int, int | None]] = field(default_factory=dict)  # key -> (season, after)


def load_overrides(path: Path | None, cid: str) -> Overrides:
    if path is None or not path.is_file():
        return Overrides()
    raw = yaml.safe_load(path.read_text()) or {}
    if not isinstance(raw, dict):
        raise PatreonError(f"{path.name}: must map collection ids to overrides")
    mine = raw.get(cid) or {}
    if not isinstance(mine, dict) or not set(mine) <= {"match", "ignore", "place"}:
        raise PatreonError(f"{path.name}: {cid}: allowed keys are match, ignore, place")
    o = Overrides()
    for k, v in (mine.get("match") or {}).items():
        if not isinstance(v, str):
            raise PatreonError(f"{path.name}: {cid}.match.{k} must be an episode id")
        o.match[str(k)] = v
    o.ignore = {str(k) for k in (mine.get("ignore") or [])}
    for k, v in (mine.get("place") or {}).items():
        after = v.get("after") if isinstance(v, dict) else None
        if not isinstance(v, dict) or not _is_int(v.get("season")):
            raise PatreonError(f"{path.name}: {cid}.place.{k} needs an integer season")
        if after is not None and (not _is_int(after) or after < 0):
            raise PatreonError(f"{path.name}: {cid}.place.{k}.after must be 0 or an episode number")
        o.place[str(k)] = (v["season"], v.get("after"))
    return o


# --- matching -----------------------------------------------------------------------------


@dataclass
class Match:
    item: Item
    story: Story
    how: str  # exact | override | fuzzy | split
    score: float = 1.0


@dataclass
class Matching:
    matches: list[Match] = field(default_factory=list)
    ambiguous: list[str] = field(default_factory=list)
    blocked: set[str] = field(default_factory=set)  # item keys left out until resolved
    notes: list[str] = field(default_factory=list)

    def matched_keys(self) -> set[str]:
        return {m.item.key for m in self.matches}


def _ratio(a: str, b: str) -> float:
    return difflib.SequenceMatcher(None, a, b).ratio()


def _segments(item: Item) -> list[str]:
    parts = [normalise(p) for p in item.title.split("/")]
    return [p for p in parts if p] if len(parts) > 1 else []


def _score(item: Item, story: Story) -> float:
    """How alike a feed title and a library title are: difflib's ratio, or against one part of
    an "A / B" title, or 0.85 when one is the other plus whole words ("Afterworld" and
    "Afterworld (All Good Hearts Shall Be at Rest)")."""
    best = max(_ratio(c, story.norm) for c in [item.norm, *_segments(item)])
    short, long_ = sorted((item.norm, story.norm), key=len)
    if len(short) >= 6 and (long_.startswith(short + " ") or long_.endswith(" " + short)):
        best = max(best, 0.85)
    return best


def match_items(spec: Spec, items: list[Item], lib: Library, ovr: Overrides) -> Matching:
    """Exact by normalised title, then fuzzy inside this collection only.

    Fuzzy needs the chapter number: a story is only a candidate for a chapter if it sits in the
    library between the stories of the nearest exactly matched chapters before and after it.
    """
    res = Matching()
    by_key = {i.key: i for i in items}
    used: set[str] = set()
    for key, eid in ovr.match.items():
        if key not in by_key or eid not in lib.by_id:
            raise PatreonError(f"{lib.cid} overrides: match {key} -> {eid} names nothing known")
        res.matches.append(Match(by_key[key], lib.by_id[eid], "override"))
        used.add(eid)
    done = res.matched_keys()

    stories_by_norm: dict[str, list[Story]] = {}
    for s in lib.stories:
        if s.id not in used:
            stories_by_norm.setdefault(s.norm, []).append(s)
    items_by_norm: dict[str, list[Item]] = {}
    for i in items:
        if i.key not in done:
            items_by_norm.setdefault(i.norm, []).append(i)
    for norm, its in items_by_norm.items():
        stories = stories_by_norm.get(norm, [])
        if len(its) == 1 and len(stories) == 1:
            res.matches.append(Match(its[0], stories[0], "exact"))
            used.add(stories[0].id)
        elif its and stories:
            res.ambiguous.append(
                f"{lib.cid}: {len(its)} feed item(s) {[i.key for i in its]} and "
                f"{len(stories)} library stor(ies) {[s.id for s in stories]} share the title "
                f"{norm!r} (resolve with match: in the overrides file)"
            )
            used.update(s.id for s in stories)
            done.update(i.key for i in its)
            res.blocked.update(i.key for i in its)
    if spec.numbered:
        return res

    done = res.matched_keys() | res.blocked
    anchors = sorted(
        (m.item.chapter, lib.index[m.story.id]) for m in res.matches if m.item.chapter is not None
    )
    free = [s for s in lib.stories if s.id not in used]
    pairs: list[tuple[float, Item, Story]] = []
    near: list[tuple[Item, list[Story]]] = []
    for it in items:
        if it.key in done or it.chapter is None:
            continue
        lo = max((p for c, p in anchors if c < it.chapter), default=-1)
        hi = min((p for c, p in anchors if c > it.chapter), default=len(lib.stories))
        window = [s for s in free if lo < lib.index[s.id] < hi]
        scored = [(_score(it, s), s) for s in window]
        pairs += [(x, it, s) for x, s in scored if x >= FUZZY_MIN]
        if hi < len(lib.stories) and window and not any(x >= FUZZY_MIN for x, _ in scored):
            near.append((it, window))
    taken_items: set[str] = set()
    taken_stories: set[str] = set()
    # "A / B" titles that the library holds as separate stories: one item, several stories.
    for it in items:
        parts = _segments(it)
        if not parts or it.key in done:
            continue
        hits = {}
        for _, i2, s in pairs:
            if i2 is it:
                best = max(range(len(parts)), key=lambda k: _ratio(parts[k], s.norm))
                if _ratio(parts[best], s.norm) >= SPLIT_MIN:
                    hits[s.id] = (best, s)
        if len({b for b, _ in hits.values()}) >= 2:
            for b, s in hits.values():
                res.matches.append(Match(it, s, "split", _ratio(parts[b], s.norm)))
                taken_stories.add(s.id)
            taken_items.add(it.key)
    live = [p for p in pairs if p[1].key not in taken_items and p[2].id not in taken_stories]
    for x, it, s in sorted(live, key=lambda p: (-p[0], p[1].chapter or 0, p[2].id)):
        if it.key in taken_items or s.id in taken_stories:
            continue
        rivals = [
            (y, i2, s2)
            for y, i2, s2 in live
            if (i2 is it) != (s2 is s)
            and (i2 is it or s2 is s)
            and y >= x - FUZZY_MARGIN
            and i2.key not in taken_items
            and s2.id not in taken_stories
        ]
        if rivals:
            others = ", ".join(f"{i2.label}~{s2.id}" for _, i2, s2 in rivals)
            res.ambiguous.append(
                f"{lib.cid}: {it.label} could be {s.id} {s.title!r} ({x:.2f}) but also "
                f"{others} (resolve with match: in the overrides file)"
            )
            for _, i2, s2 in [(x, it, s), *rivals]:
                res.blocked.add(i2.key)
                taken_items.add(i2.key)
                taken_stories.add(s2.id)
            continue
        res.matches.append(Match(it, s, "fuzzy", x))
        taken_items.add(it.key)
        taken_stories.add(s.id)
    matched_ids = {m.story.id for m in res.matches}
    for it, window in near:
        left = [s for s in window if s.id not in matched_ids]
        if it.key not in res.matched_keys() and left:
            res.notes.append(
                f"{lib.cid}: {it.label} resembles none of the unmatched library stories near it: "
                + ", ".join(f"{s.id} {s.title!r}" for s in left)
            )
    # Fuzzy matches must keep the chapters in library order.
    ordered = sorted(
        (m for m in res.matches if m.item.chapter is not None),
        key=lambda m: (m.item.chapter, lib.index[m.story.id]),
    )
    for a, b in zip(ordered, ordered[1:], strict=False):
        if lib.index[a.story.id] > lib.index[b.story.id] and "fuzzy" in (a.how, b.how):
            res.ambiguous.append(
                f"{lib.cid}: {a.item.label}~{a.story.id} and {b.item.label}~{b.story.id} are out "
                "of library order"
            )
    return res


# --- planning -----------------------------------------------------------------------------


@dataclass
class NewStory:
    item: Item
    season: int
    number: int
    after: int | None  # anchor file number; None = natural position (the end)
    filename: str  # planned, with the extension the enclosure type implies
    new_season: bool


@dataclass
class DescAction:
    season: int
    number: int
    text: str
    action: str  # add | replace | keep | same


@dataclass
class ArtAction:
    path: str  # relative to content/
    key: str  # the feed item (or "channel") whose image it is
    action: str  # write | keep


@dataclass
class Plan:
    spec: Spec
    feed: Feed
    create_collection: bool
    matching: Matching
    unmatched_lib: list[Story]
    new_stories: list[NewStory] = field(default_factory=list)
    new_seasons: dict[int, str] = field(default_factory=dict)
    ambiguous: list[str] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)
    descs: list[DescAction] = field(default_factory=list)
    season_art: dict[int, ArtAction] = field(default_factory=dict)
    episode_art: dict[tuple[int, int], ArtAction] = field(default_factory=dict)
    collection_art: ArtAction | None = None
    season_orders: dict[int, int] = field(default_factory=dict)  # season -> `order` to record
    season_counts: dict[int, tuple[int, int]] = field(default_factory=dict)  # season -> (n, odd)


def _ext(item: Item) -> str:
    kinds = {"audio/mpeg": "mp3", "audio/mp3": "mp3", "audio/mp4": "m4a", "audio/x-m4a": "m4a"}
    if item.audio_type not in kinds:
        raise PatreonError(f"{item.label}: unsupported enclosure type {item.audio_type!r}")
    return kinds[item.audio_type]


def _feed_season_map(matching: Matching) -> dict[int, int]:
    votes: Counter[tuple[int, int]] = Counter(
        (m.item.feed_season, m.story.season)
        for m in matching.matches
        if m.item.feed_season is not None and m.item.chapter is not None
    )
    best: dict[int, tuple[int, int]] = {}
    for (fs, ls), n in votes.items():
        if fs not in best or n > best[fs][1]:
            best[fs] = (ls, n)
    return {fs: ls for fs, (ls, _) in best.items()}


def _group_new_seasons(
    items: list[Item], hashes: dict[str, str]
) -> list[tuple[int | None, list[Item]]]:
    """Chapters past the end, in chapter order, grouped into seasons.

    The feed's own season number decides when it is there (a chapter without one stays with the
    previous chapter; so does one that goes backwards). A feed with no season numbers at all
    falls back to runs of chapters sharing one cover image.
    """
    if any(i.feed_season is not None for i in items):
        filled: list[int | None] = []
        prev: int | None = None
        for i in items:
            fs = i.feed_season
            if fs is None or (prev is not None and fs < prev):
                fs = prev
            filled.append(fs)
            prev = fs if fs is not None else prev
        first = next(fs for fs in filled if fs is not None)
        filled = [first if fs is None else fs for fs in filled]
        groups: list[tuple[int | None, list[Item]]] = []
        for i, fs in zip(items, filled, strict=True):
            if groups and groups[-1][0] == fs:
                groups[-1][1].append(i)
            else:
                groups.append((fs, [i]))
        return groups
    runs: list[tuple[int | None, list[Item]]] = []
    for i in items:
        if runs and hashes.get(runs[-1][1][-1].key) == hashes.get(i.key):
            runs[-1][1].append(i)
        else:
            runs.append((None, [i]))
    return runs


def plan_collection(
    spec: Spec,
    feed: Feed,
    content: Path,
    meta: dict,
    ovr: Overrides,
    hashes: dict[str, str],
    force: bool = False,
) -> Plan:
    coll = next((c for c in meta.get("collections") or [] if c.get("id") == spec.id), None)
    lib = Library(content, spec.id, coll)
    items = [i for i in feed.items if i.key not in ovr.ignore]
    matching = match_items(spec, items, lib, ovr)
    plan = Plan(
        spec,
        feed,
        coll is None,
        matching,
        [],
        ambiguous=list(matching.ambiguous),
        notes=[*feed.notes, *matching.notes],
    )
    matched = matching.matched_keys()
    loose = [i for i in items if i.key not in matched and i.key not in matching.blocked]
    plan.unmatched_lib = [
        s for s in lib.stories if s.id not in {m.story.id for m in matching.matches}
    ]

    existing = {n for n in lib.seasons} | {
        s["number"] for s in ((coll or {}).get("seasons") or []) if isinstance(s.get("number"), int)
    }
    placements: list[tuple[Item, int, int | None]] = []  # item, season, anchor
    overridden: set[str] = set()  # items placed by `place:`: their `after` is taken as given

    def next_season() -> int:
        return max(existing | set(plan.new_seasons) | {0}) + 1

    if spec.numbered:
        season = 1
        if season not in existing:
            plan.new_seasons[season] = spec.season_title or "Season 1"
        for i in loose:
            if i.chapter is None:
                plan.ambiguous.append(f"{spec.id}: {i.label} has no number in its title")
            else:
                placements.append((i, season, None))
    else:
        by_chapter: dict[int, list[Story]] = {}
        for m in matching.matches:
            if m.item.chapter is not None:
                by_chapter.setdefault(m.item.chapter, []).append(m.story)
        fsmap = _feed_season_map(matching)
        chapters = sorted(by_chapter)
        past_end: list[Item] = []
        for i in sorted((i for i in loose if not i.bonus), key=lambda i: i.chapter or 0):
            if i.key in ovr.place:
                placements.append((i, *ovr.place[i.key]))
                overridden.add(i.key)
                if ovr.place[i.key][0] not in existing | set(plan.new_seasons):
                    plan.new_seasons[ovr.place[i.key][0]] = f"Season {ovr.place[i.key][0]}"
                continue
            # Anchors: the last library story of any lower chapter, the first of any higher one
            # (so an inversion already in the files cannot put the new story out of order).
            below = [s for c in chapters if c < i.chapter for s in by_chapter[c]]
            above = [s for c in chapters if c > i.chapter for s in by_chapter[c]]
            lo = max(below, key=lambda s: lib.index[s.id]) if below else None
            hi = min(above, key=lambda s: lib.index[s.id]) if above else None
            if lo and hi and lib.index[lo.id] > lib.index[hi.id]:
                plan.ambiguous.append(
                    f"{spec.id}: {i.label} sits between {lo.id} and {hi.id}, which are out of order"
                )
                continue
            lo_i = lib.index[lo.id] if lo else -1
            hi_i = lib.index[hi.id] if hi else len(lib.stories)
            near = [s for s in plan.unmatched_lib if lo_i < lib.index[s.id] < hi_i]
            if near:
                plan.ambiguous.append(
                    f"{spec.id}: {i.label} would be imported as new, but the unmatched library "
                    "stor(ies) there may be the same story: "
                    + ", ".join(f"{s.id} {s.title!r}" for s in near)
                    + " (resolve with match:, ignore: or place: in the overrides file)"
                )
                continue
            if hi is None:
                past_end.append(i)
            elif lo is None or lo.season == hi.season:
                placements.append((i, hi.season, lo.number if lo else 0))
            elif lo.season < hi.season:
                fs = fsmap.get(i.feed_season) if i.feed_season is not None else None
                if fs == lo.season:
                    placements.append((i, lo.season, lo.number))
                elif fs == hi.season:
                    placements.append((i, hi.season, 0))
                else:
                    plan.ambiguous.append(
                        f"{spec.id}: {i.label} falls between {lo.id} and {hi.id} and the feed "
                        "does not say which season (add place: to the overrides file)"
                    )
            else:
                plan.ambiguous.append(
                    f"{spec.id}: {i.label} sits between {lo.id} and {hi.id}, which are out of order"
                )
        if past_end:
            last = (
                max(by_chapter[chapters[-1]], key=lambda s: lib.index[s.id]) if chapters else None
            )
            for n, (fs, group) in enumerate(_group_new_seasons(past_end, hashes)):
                if n == 0 and last is not None and fs is not None and fsmap.get(fs) == last.season:
                    season = last.season
                    anchor: int | None = last.number
                else:
                    season = next_season()
                    plan.new_seasons[season] = f"Season {season}"
                    anchor = None
                placements += [(i, season, anchor) for i in group]
        bonus = sorted((i for i in loose if i.bonus), key=lambda i: i.pub)
        if bonus:
            known = next(
                (n for n, t in _season_titles(lib, coll).items() if t == BONUS_SEASON_TITLE), None
            )
            if known is None:
                known = next_season()
                plan.new_seasons[known] = BONUS_SEASON_TITLE
            dated = [(m.item.pub, m.story) for m in matching.matches if m.story.season == known]
            for i in bonus:
                before = [
                    s for pub, s in sorted(dated, key=lambda d: lib.index[d[1].id]) if pub <= i.pub
                ]
                placements.append(
                    (i, known, before[-1].number if before else (0 if dated else None))
                )

    # File numbers and `after` anchors.
    taken = {s: max(nums) for s, nums in lib.seasons.items()}
    for item, season, anchor in sorted(
        placements, key=lambda p: (p[1], p[0].chapter or 0, p[0].pub)
    ):
        planned = {n.number for n in plan.new_stories if n.season == season}
        if item.key in overridden and anchor is not None:
            if anchor != 0 and anchor not in lib.seasons.get(season, {}) | dict.fromkeys(planned):
                plan.ambiguous.append(
                    f"{spec.id}: {item.label} is placed after {anchor}, but season {season} has "
                    "no such episode (place.after must be 0 or an existing or planned number)"
                )
                continue
        if spec.numbered and item.chapter is not None:
            number = item.chapter
            clash = lib.seasons.get(season, {}).get(number)
            if clash is not None or number in planned:
                plan.ambiguous.append(
                    f"{spec.id}: {item.label} wants number {number}, already used"
                )
                continue
        else:
            number = taken.get(season, 0) + 1
            taken[season] = number
        seq = lib.sequence(season)
        after = anchor
        if (seq and anchor == seq[-1]) or (not seq and anchor == 0):
            after = None
        elif season in plan.new_seasons and item.key not in overridden:
            after = None
        ext = _ext(item)
        plan.new_stories.append(
            NewStory(
                item,
                season,
                number,
                after,
                f"{number} {filename_title(item.title)}.{ext}",
                season in plan.new_seasons,
            )
        )

    _check_chapter_order(plan, lib, coll)
    _plan_season_orders(plan, lib, coll, existing)
    _plan_descriptions(plan, coll, force)
    _plan_art(plan, coll, hashes, force)
    return plan


def _check_chapter_order(plan: Plan, lib: Library, coll: dict | None) -> None:
    """Every season the import adds to must end up in increasing chapter order around the new
    stories. An inversion already in the library files is left alone."""
    chapter: dict[tuple[int, int], int] = {}
    for m in plan.matching.matches:
        if m.item.chapter is not None:
            key = (m.story.season, m.story.number)
            chapter[key] = min(m.item.chapter, chapter.get(key, m.item.chapter))
    new = {(n.season, n.number): n for n in plan.new_stories if n.item.chapter is not None}
    for (season, number), n in new.items():
        chapter[(season, number)] = n.item.chapter
    for season in sorted({n.season for n in plan.new_stories}):
        afters = {
            num: e["after"]
            for num, e in _episode_meta(coll, season).items()
            if isinstance(e, dict)
            and _is_int(e.get("after"))
            and num in lib.seasons.get(season, {})
        }
        afters.update(
            {
                n.number: n.after
                for n in plan.new_stories
                if n.season == season and n.after is not None
            }
        )
        numbers = set(lib.seasons.get(season, {})) | {
            n.number for n in plan.new_stories if n.season == season
        }
        try:
            seq = episode_sequence(numbers, afters)
        except ContentError as e:
            plan.ambiguous.append(f"{plan.spec.id} season {season}: {e}")
            continue
        for at, num in enumerate(seq):
            n = new.get((season, num))
            if n is None:
                continue
            others = [(x, chapter[(season, x)]) for x in seq if x != num and (season, x) in chapter]
            for x, c in others:
                before = seq.index(x) < at
                if (before and c > n.item.chapter) or (not before and c < n.item.chapter):
                    plan.ambiguous.append(
                        f"{plan.spec.id}: {n.item.label} would sit "
                        f"{'after' if before else 'before'} "
                        f"ch{c} in season {season}, out of chapter order (adjust place: or match:)"
                    )
                    break


def _plan_season_orders(plan: Plan, lib: Library, coll: dict | None, existing: set[int]) -> None:
    """Keep the Bonus Stories season last by `order` without changing any season id."""
    titles = {**_season_titles(lib, coll), **plan.new_seasons}
    bonus = next((n for n, t in sorted(titles.items()) if t == BONUS_SEASON_TITLE), None)
    chapter_seasons = (existing | set(plan.new_seasons)) - {bonus}
    if bonus is None or not chapter_seasons or bonus > max(chapter_seasons):
        return
    current = (_season_meta(coll, bonus) or {}).get("order", bonus)
    if current != max(chapter_seasons) + 1:
        plan.season_orders[bonus] = max(chapter_seasons) + 1


def _season_titles(lib: Library, coll: dict | None) -> dict[int, str]:
    return {
        s["number"]: s.get("title")
        for s in (coll or {}).get("seasons") or []
        if isinstance(s.get("number"), int)
    }


def _targets(plan: Plan) -> list[tuple[int, int, Item]]:
    """Every (season, file number, feed item) this run touches, in season/number order."""
    out = [(m.story.season, m.story.number, m.item) for m in plan.matching.matches]
    out += [(n.season, n.number, n.item) for n in plan.new_stories]
    return sorted(out, key=lambda t: (t[0], t[1]))


def _plan_descriptions(plan: Plan, coll: dict | None, force: bool) -> None:
    for season, number, item in _targets(plan):
        if not item.text:
            continue
        have = (_episode_meta(coll, season).get(number) or {}).get("description")
        have = have.strip() if isinstance(have, str) else ""
        action = (
            "add" if not have else "same" if have == item.text else "replace" if force else "keep"
        )
        plan.descs.append(DescAction(season, number, item.text, action))


def _plan_art(plan: Plan, coll: dict | None, hashes: dict[str, str], force: bool) -> None:
    cid = plan.spec.id
    by_season: dict[int, list[tuple[int, Item]]] = {}
    for season, number, item in _targets(plan):
        if item.key in hashes:
            by_season.setdefault(season, []).append((number, item))
    added = {(n.season, n.number) for n in plan.new_stories}
    for season, rows in sorted(by_season.items()):
        seen = [hashes[i.key] for _, i in rows]
        have = (_season_meta(coll, season) or {}).get("artwork")
        # The image in use is the season artwork already there: the one shared by the stories
        # that had no artwork of their own. Otherwise (a new season, or --force) the most common.
        settled = [
            hashes[i.key]
            for n, i in rows
            if (season, n) not in added
            and not (_episode_meta(coll, season).get(n) or {}).get("artwork")
        ]
        pool = settled if have and not force and settled else seen
        counts = Counter(pool)
        mode = min(counts, key=lambda h: (-counts[h], pool.index(h)))
        rep_item = rows[seen.index(mode)][1]
        plan.season_art[season] = ArtAction(
            f"art/{cid}/s{season:02d}.jpg", rep_item.key, "keep" if have and not force else "write"
        )
        odd = 0
        for number, item in rows:
            if hashes[item.key] == mode:
                continue
            odd += 1
            have = (_episode_meta(coll, season).get(number) or {}).get("artwork")
            plan.episode_art[(season, number)] = ArtAction(
                f"art/{cid}/s{season:02d}-e{number:02d}.jpg",
                item.key,
                "keep" if have and not force else "write",
            )
        plan.season_counts[season] = (len(rows), odd)
    if "channel" in hashes:
        have = (coll or {}).get("artwork")
        plan.collection_art = ArtAction(
            f"art/{cid}/collection.jpg", "channel", "keep" if have and not force else "write"
        )


# --- metadata -----------------------------------------------------------------------------


class _Dumper(yaml.SafeDumper):
    def increase_indent(self, flow: bool = False, indentless: bool = False):  # list items indented
        return super().increase_indent(flow, False)


def _str(dumper: yaml.SafeDumper, s: str):
    return dumper.represent_scalar("tag:yaml.org,2002:str", s, style="|" if "\n" in s else '"')


def _mapping(dumper: yaml.SafeDumper, data: dict):
    """Block mapping with plain keys (values are quoted) in insertion order."""
    node = yaml.MappingNode("tag:yaml.org,2002:map", [], flow_style=False)
    for k, v in data.items():
        key = dumper.represent_scalar("tag:yaml.org,2002:str", k) if isinstance(k, str) else None
        plain = k == "id" and isinstance(v, str)  # ids stay unquoted, like the importer writes them
        value = (
            dumper.represent_scalar("tag:yaml.org,2002:str", v)
            if plain
            else dumper.represent_data(v)
        )
        node.value.append((key or dumper.represent_data(k), value))
    return node


_Dumper.add_representer(str, _str)
_Dumper.add_representer(dict, _mapping)
_Dumper.ignore_aliases = lambda self, data: True


def dump_metadata(meta: dict) -> str:
    return yaml.dump(meta, Dumper=_Dumper, sort_keys=False, allow_unicode=True, width=float("inf"))


def has_comments(text: str) -> bool:
    """True if a rewrite would drop a YAML comment (text inside block scalars is not one)."""
    block: int | None = None
    for line in text.splitlines():
        stripped = line.strip()
        indent = len(line) - len(line.lstrip())
        if block is not None:
            if not stripped or indent > block:
                continue
            block = None
        if stripped.startswith("#"):
            return True
        if re.search(r"""^[^"']*\s#""", line):
            return True
        if re.search(r":\s+[|>][+-]?\d*\s*$", line) or re.search(r"-\s+[|>][+-]?\d*\s*$", line):
            block = indent
    return False


def apply_to_meta(meta: dict, plans: list[Plan]) -> None:
    colls = meta.setdefault("collections", [])
    for plan in plans:
        spec, cid = plan.spec, plan.spec.id
        coll = next((c for c in colls if c.get("id") == cid), None)
        if coll is None:
            coll = {"id": cid, "title": spec.title}
            if spec.subtitle:
                coll["subtitle"] = spec.subtitle
            colls.append(coll)
        seasons = coll.setdefault("seasons", [])

        def season(n: int, title: str | None = None, seasons: list = seasons) -> dict:
            return _season(seasons, n, title)

        for n, title in plan.new_seasons.items():
            season(n, title)
        if plan.collection_art and plan.collection_art.action == "write":
            coll["artwork"] = plan.collection_art.path
        for n, art in plan.season_art.items():
            if art.action == "write":
                season(n)["artwork"] = art.path
        for n, order in plan.season_orders.items():
            season(n)["order"] = order
        for d in plan.descs:
            if d.action in ("add", "replace"):
                _episode(season(d.season), d.number)["description"] = d.text
        for (n, number), art in plan.episode_art.items():
            if art.action == "write":
                _episode(season(n), number)["artwork"] = art.path
        for ns in plan.new_stories:
            if ns.after is not None:
                _episode(season(ns.season), ns.number)["after"] = ns.after
        for s in seasons:
            if isinstance(s.get("episodes"), dict):
                s["episodes"] = dict(sorted(s["episodes"].items()))


def _season(seasons: list[dict], n: int, title: str | None) -> dict:
    s = next((s for s in seasons if s.get("number") == n), None)
    if s is None:
        s = {"number": n, "title": title or f"Season {n}"}
        seasons.append(s)
        seasons.sort(key=lambda s: s["number"])
    return s


def _episode(season: dict, number: int) -> dict:
    return season.setdefault("episodes", {}).setdefault(number, {})


# --- downloads ----------------------------------------------------------------------------

Fetch = Callable[[str, Path, int], None]


def safe_url(url: str) -> str:
    """The URL as it may go into curl's config: https with a host, printable ASCII only.

    URLs come from the feed, and a curl config line ends at a newline, so a URL carrying
    whitespace or a control character could add options (`output = ...`). Those are refused;
    other non-ASCII characters, quotes and backslashes are percent-encoded. The message never
    carries the URL.
    """
    if any(ord(c) <= 0x20 or ord(c) == 0x7F for c in url):
        raise PatreonError("refusing a URL with whitespace or control characters")
    url = quote(url, safe="".join(chr(c) for c in range(0x21, 0x7F) if chr(c) not in '"\\'))
    parts = urlsplit(url)
    if parts.scheme != "https" or not parts.hostname:
        raise PatreonError("refusing a URL that is not https with a host")
    if not all(0x21 <= ord(c) <= 0x7E for c in url):  # unreachable after quote(); belt and braces
        raise PatreonError("refusing a URL with characters outside printable ASCII")
    return url


def curl_fetch(url: str, dest: Path, max_bytes: int) -> None:
    """Download with curl (redirects followed, retried). The URL goes in on stdin, not argv."""
    cfg = f'url = "{safe_url(url)}"\n'
    cmd = [
        "curl",
        "--silent",
        "--show-error",
        "--fail",
        "--globoff",
        "--location",
        "--max-redirs",
        "5",
        "--proto",
        "=https",
        "--proto-redir",
        "=https",
        "--retry",
        "3",
        "--retry-delay",
        "2",
        "--connect-timeout",
        "20",
        "--max-time",
        "3600",
        "--max-filesize",
        str(max_bytes),
        "--user-agent",
        USER_AGENT,
        "--output",
        str(dest),
        "--config",
        "-",
    ]
    r = subprocess.run(cmd, input=cfg, capture_output=True, text=True)
    if r.returncode != 0:
        dest.unlink(missing_ok=True)
        raise PatreonError(
            f"download failed (curl exit {r.returncode}): {redact(r.stderr, (url,)).strip()}"
        )


def sniff_image(path: Path) -> str:
    head = path.read_bytes()[:12] if path.is_file() else b""
    if head.startswith(b"\xff\xd8\xff"):
        return "jpeg"
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    raise PatreonError(f"not a JPEG or PNG image ({path.name})")


def sniff_audio(path: Path) -> str:
    with path.open("rb") as f:
        head = f.read(12)
    if head[4:8] == b"ftyp":
        return "m4a"
    if head.startswith(b"ID3") or (len(head) > 1 and head[0] == 0xFF and head[1] & 0xE0 == 0xE0):
        return "mp3"
    raise PatreonError(f"not an MP3 or M4A file ({path.name})")


def check_audio(path: Path, declared: int | None) -> str:
    size = path.stat().st_size
    if size < MIN_AUDIO_BYTES or size > MAX_AUDIO_DOWNLOAD:
        raise PatreonError(f"audio size {size} is out of range ({path.name})")
    if declared and not 0.95 * declared <= size <= 1.05 * declared:
        raise PatreonError(
            f"audio size {size} does not match the declared {declared} ({path.name})"
        )
    fmt = sniff_audio(path)
    try:
        length = (MP4(path) if fmt == "m4a" else MP3(path)).info.length
    except Exception as e:  # mutagen raises assorted types
        raise PatreonError(f"unreadable {fmt} audio ({path.name}): {type(e).__name__}") from None
    if not length > 0:
        raise PatreonError(f"audio has no duration ({path.name})")
    return fmt


class Images:
    """Cover images downloaded once into the cache, keyed by the URL's host and path (the query
    carries a rotating token)."""

    def __init__(self, cache: Path, fetch: Fetch) -> None:
        self.dir = cache / "img"
        self.fetch = fetch
        self.downloaded = 0

    def path(self, url: str) -> Path:
        u = urlsplit(url)
        return self.dir / hashlib.sha256(f"{u.netloc}{u.path}".encode()).hexdigest()[:40]

    def get(self, url: str) -> tuple[str, Path]:
        p = self.path(url)
        if not p.is_file():
            self.dir.mkdir(parents=True, exist_ok=True)
            part = p.with_suffix(".part")
            self.fetch(url, part, MAX_IMAGE_DOWNLOAD)
            try:
                sniff_image(part)
            except PatreonError:
                part.unlink(missing_ok=True)
                raise
            os.replace(part, p)
            self.downloaded += 1
        return hashlib.sha256(p.read_bytes()).hexdigest(), p


def sips_convert(src: Path, dst: Path) -> None:
    """Re-encode as JPEG with at most MAX_IMAGE_PX on the long side, aiming under 1 MB."""
    out = subprocess.run(
        ["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(src)], capture_output=True, text=True
    )
    dims = [int(x) for x in re.findall(r"pixel(?:Width|Height): (\d+)", out.stdout)]
    if out.returncode != 0 or len(dims) != 2:
        raise PatreonError(f"sips could not read {src.name}: {out.stderr.strip()}")
    scale = ["-Z", str(MAX_IMAGE_PX)] if max(dims) > MAX_IMAGE_PX else []
    for quality in (80, 70, 60, 50):
        r = subprocess.run(
            [
                *("sips", "-s", "format", "jpeg", "-s", "formatOptions", str(quality)),
                *scale,
                *(str(src), "--out", str(dst)),
            ],
            capture_output=True,
            text=True,
        )
        if r.returncode != 0 or not dst.is_file():
            raise PatreonError(f"sips failed on {src.name}: {r.stderr.strip()}")
        if dst.stat().st_size <= TARGET_IMAGE_BYTES:
            break
    if sniff_image(dst) != "jpeg":
        raise PatreonError(f"sips did not produce a JPEG for {src.name}")


Convert = Callable[[Path, Path], None]


# --- report -------------------------------------------------------------------------------


def _mb(n: int) -> str:
    return f"{n / (1 << 20):.1f} MB"


def render(plans: list[Plan], apply: bool, force: bool) -> str:
    out = [f"Patreon import: {'APPLY' if apply else 'DRY RUN (nothing under content/ is written)'}"]
    tot = Counter()
    est = 0
    for p in plans:
        m = p.matching.matches
        kinds = Counter(x.how for x in m)
        out += ["", f"== {p.spec.id} ({p.feed.channel}): {len(p.feed.items)} feed items"]
        if p.create_collection:
            out.append(
                f"  new collection {p.spec.id!r}: {p.spec.title!r}, subtitle {p.spec.subtitle!r}"
            )
        out.append(
            "  matched: "
            + (", ".join(f"{n} {k}" for k, n in sorted(kinds.items())) or "none")
            + f" ({len(m)} total)"
        )
        for x in m:
            if x.how != "exact":
                out.append(
                    f"    {x.how}: {x.item.label} = {x.story.id} {x.story.title!r}"
                    + (f" ({x.score:.2f})" if x.how in ("fuzzy", "split") else "")
                )
        dc = Counter(d.action for d in p.descs)
        out.append(
            f"  descriptions: {dc['add']} to add, {dc['replace']} to replace (--force), "
            f"{dc['keep']} kept (hand-written differs), {dc['same']} already set"
        )
        ac = Counter(a.action for a in [*p.season_art.values(), *p.episode_art.values()])
        out.append(
            f"  images: {len(p.season_art)} season image(s), {len(p.episode_art)} per-story "
            f"exception(s); {ac['write']} to write, {ac['keep']} kept"
            + (
                "; collection image"
                if p.collection_art and p.collection_art.action == "write"
                else ""
            )
        )
        for s, (n, odd) in sorted(p.season_counts.items()):
            if odd:
                ex = sorted(num for (ss, num) in p.episode_art if ss == s)
                out.append(
                    f"    season {s}: {n} stories, {odd} differ from the season image: e{ex}"
                )
        if p.new_seasons:
            out.append(
                "  new seasons: "
                + ", ".join(f"{n} {t!r}" for n, t in sorted(p.new_seasons.items()))
            )
        out.append(f"  new stories: {len(p.new_stories)}")
        for n in sorted(p.new_stories, key=lambda n: (n.season, n.number)):
            where = "end" if n.after is None else "first" if n.after == 0 else f"after #{n.after}"
            size = f", {_mb(n.item.audio_len)}" if n.item.audio_len else ""
            out.append(
                f"    {n.item.label} -> season {n.season}{' (new)' if n.new_season else ''} "
                f"#{n.number} {n.filename!r} [{where}{size}]"
            )
            est += n.item.audio_len or 0
        out.append(f"  unmatched library stories: {len(p.unmatched_lib)}")
        for s in p.unmatched_lib:
            out.append(f"    {s.id} {s.title!r}")
        for note in p.notes:
            out.append(f"  note: {note}")
        for a in p.ambiguous:
            out.append(f"  AMBIGUOUS: {a}")
        tot.update(kinds)
        tot["new"] += len(p.new_stories)
        tot["seasons"] += len(p.new_seasons)
        tot["desc"] += dc["add"] + dc["replace"]
        tot["art"] += ac["write"]
        tot["unmatched"] += len(p.unmatched_lib)
        tot["ambiguous"] += len(p.ambiguous)
    out += [
        "",
        "== totals",
        f"  matched: {sum(tot[k] for k in ('exact', 'override', 'fuzzy', 'split'))} "
        f"({tot['exact']} exact, {tot['fuzzy']} fuzzy, {tot['split']} split, "
        f"{tot['override']} override)",
        f"  descriptions to write: {tot['desc']}; images to write: {tot['art']}",
        f"  new stories: {tot['new']} in {tot['seasons']} new season(s); audio to download "
        f"~{_mb(est)} (from the enclosure lengths)",
        f"  unmatched library stories: {tot['unmatched']}; ambiguous: {tot['ambiguous']}",
    ]
    if tot["ambiguous"]:
        out.append("  resolve the ambiguities in the overrides file, then run again")
    return "\n".join(out)


# --- run ----------------------------------------------------------------------------------


def read_feed_urls(path: Path) -> list[str]:
    if not path.is_file():
        raise PatreonError(f"feeds file not found: {path}")
    urls = []
    for n, line in enumerate(path.read_text().splitlines(), start=1):
        line = line.strip()
        if line and not line.startswith("#"):
            if not line.startswith("https://"):
                raise PatreonError(f"{path.name} line {n}: not an https URL")
            urls.append(line)
    if not urls:
        raise PatreonError(f"{path.name} has no feed URLs")
    return urls


def fetch_feeds(urls: list[str], cache: Path, fetch: Fetch) -> list[Feed]:
    feeds: list[Feed] = []
    (cache / "feeds").mkdir(parents=True, exist_ok=True)
    for n, url in enumerate(urls, start=1):
        dest = cache / "feeds" / f"feed{n}.xml"
        try:
            fetch(url, dest, 64 << 20)
            feed = parse_feed(dest.read_bytes())
        except PatreonError as e:
            raise PatreonError(f"feed {n}: {redact(str(e), (url,))}") from None
        finally:
            dest.unlink(missing_ok=True)  # the XML carries signed media URLs
        if feed.channel not in COLLECTIONS:
            raise PatreonError(
                f"feed {n}: channel {feed.channel!r} has no collection in COLLECTIONS"
            )
        if any(f.channel == feed.channel for f in feeds):
            raise PatreonError(f"feed {n}: channel {feed.channel!r} appears twice")
        feeds.append(feed)
    return feeds


def build_plans(
    content: Path,
    feeds: list[Feed],
    overrides: Path | None,
    images: Images,
    force: bool,
    problems: list[str],
) -> tuple[list[Plan], dict[str, Path]]:
    meta_path = content / "metadata.yaml"
    if not meta_path.is_file():
        raise PatreonError(f"missing {meta_path}")
    meta = yaml.safe_load(meta_path.read_text()) or {}
    plans: list[Plan] = []
    sources: dict[str, Path] = {}  # item key (per collection) -> cached image
    for feed in sorted(feeds, key=lambda f: list(COLLECTIONS).index(f.channel)):
        spec = COLLECTIONS[feed.channel]
        ovr = load_overrides(overrides, spec.id)
        hashes: dict[str, str] = {}
        urls = [(i.key, i.image_url) for i in feed.items if i.image_url]
        if feed.image_url:
            urls.append(("channel", feed.image_url))
        for n, (key, url) in enumerate(urls, start=1):
            try:
                hashes[key], sources[f"{spec.id}/{key}"] = images.get(url)
            except PatreonError as e:
                problems.append(f"{spec.id}: image for {key}: {redact(str(e), (url,))}")
            if n % 50 == 0:
                print(f"  {spec.id}: {n}/{len(urls)} images", file=sys.stderr)
        plans.append(plan_collection(spec, feed, content, meta, ovr, hashes, force))
    return plans, sources


def apply_plans(
    content: Path,
    plans: list[Plan],
    sources: dict[str, Path],
    fetch: Fetch,
    convert: Convert,
    force: bool,
) -> None:
    meta_path = content / "metadata.yaml"
    text = meta_path.read_text()
    if has_comments(text):
        raise PatreonError(
            "metadata.yaml has comments, which rewriting it would drop: remove them first"
        )
    meta = yaml.safe_load(text) or {}
    updated = copy.deepcopy(meta)
    apply_to_meta(updated, plans)

    # 1. Audio into a staging dir inside content/ (same filesystem), validated before it moves.
    stage = content / STAGING
    staged: list[tuple[Path, str, NewStory, str]] = []
    todo = [(p, n) for p in plans for n in p.new_stories]
    for i, (p, n) in enumerate(todo, start=1):
        stage.mkdir(exist_ok=True)
        name = stage_name(p.spec.id, n.item.key, n.item.audio_url)
        part, final = stage / f"{name}.part", stage / name
        print(f"  [{i}/{len(todo)}] downloading {p.spec.id} {n.item.key}", file=sys.stderr)
        try:
            if not final.is_file():
                fetch(n.item.audio_url, part, MAX_AUDIO_DOWNLOAD)
                os.replace(part, final)
            fmt = check_audio(final, n.item.audio_len)
        except PatreonError as e:
            final.unlink(missing_ok=True)
            raise PatreonError(
                f"{p.spec.id} {n.item.key}: {redact(str(e), (n.item.audio_url,))}"
            ) from None
        staged.append((final, p.spec.id, n, fmt))

    # 2. Artwork.
    for p in plans:
        arts = [
            *p.season_art.values(),
            *p.episode_art.values(),
            *([p.collection_art] if p.collection_art else []),
        ]
        for art in arts:
            dst = content / art.path
            if art.action != "write" or (dst.is_file() and not force):
                continue
            dst.parent.mkdir(parents=True, exist_ok=True)
            tmp = dst.with_name(f".{dst.name}.tmp")
            convert(sources[f"{p.spec.id}/{art.key}"], tmp)
            os.replace(tmp, dst)

    # 3. Audio into place, in number order, then the metadata that names it. Metadata is written
    # last, so it never refers to a file that is not there; if anything fails, the moves are undone.
    moved: list[tuple[Path, Path]] = []  # (placed file, its staged copy)
    made: list[Path] = []
    try:
        for final, cid, n, fmt in staged:
            base = content / cid
            sdir = next(
                (
                    d
                    for d in (base / f"season-{n.season}", base / f"season-{n.season:02d}")
                    if d.is_dir()
                ),
                base / f"season-{n.season:02d}",
            )
            dst = sdir / (re.sub(r"\.[^.]+$", "", n.filename) + f".{fmt}")
            if dst.exists():
                raise PatreonError(f"{dst.relative_to(content)} already exists; not overwriting")
            missing = []
            for d in (dst.parent, *dst.parent.parents):
                if d.exists() or d == content:
                    break
                missing.append(d)
            dst.parent.mkdir(parents=True, exist_ok=True)
            made += missing
            os.replace(final, dst)
            moved.append((dst, final))
        _drop_stale(content, updated, plans)
        if updated != meta:
            shutil.copy2(meta_path, meta_path.with_name("metadata.yaml.bak"))
            tmp = meta_path.with_name(".metadata.yaml.tmp")
            tmp.write_text(dump_metadata(updated))
            os.replace(tmp, meta_path)
    except BaseException:
        for dst, back in reversed(moved):
            os.replace(dst, back)
        for d in made:
            try:
                d.rmdir()
            except OSError:
                pass
        raise
    shutil.rmtree(stage, ignore_errors=True)  # our own staging dir, with anything left over


def stage_name(cid: str, key: str, url: str) -> str:
    """Staged audio is named for the feed item (collection, item key, enclosure path), never for
    the number it is planned to get, so a changed plan cannot put it under another story."""
    raw = f"{cid}\0{key}\0{urlsplit(url).path}".encode()
    return hashlib.sha256(raw).hexdigest()[:32] + ".audio"


def _drop_stale(content: Path, meta: dict, plans: list[Plan]) -> None:
    """Drop episode entries whose file is not in the season folder: the build rejects them."""
    for plan in plans:
        coll = next((c for c in meta.get("collections") or [] if c.get("id") == plan.spec.id), None)
        files = Library(content, plan.spec.id, None).seasons
        for season in (coll or {}).get("seasons") or []:
            eps = season.get("episodes")
            for number in [n for n in eps or {} if n not in files.get(season.get("number"), {})]:
                print(
                    f"  dropped metadata for {plan.spec.id} season {season.get('number')} "
                    f"episode {number}: no such file",
                    file=sys.stderr,
                )
                del eps[number]
            if eps == {}:
                del season["episodes"]


def run(argv: list[str], fetch: Fetch = curl_fetch, convert: Convert = sips_convert) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("content_dir")
    ap.add_argument("--feeds", required=True, help="file with one private feed URL per line")
    ap.add_argument("--apply", action="store_true", help="write (default: dry run)")
    ap.add_argument("--force", action="store_true", help="also replace hand-written metadata")
    ap.add_argument("--overrides", help="default: <content_dir>/patreon-overrides.yaml")
    ap.add_argument(
        "--cache-dir", default=os.environ.get("PATREON_CACHE", "~/.cache/hopalopter/patreon")
    )
    a = ap.parse_args(argv)
    content = Path(a.content_dir).expanduser().resolve()
    if not content.is_dir():
        raise PatreonError(f"content folder not found: {content}")
    cache = Path(a.cache_dir).expanduser()
    overrides = (
        Path(a.overrides).expanduser() if a.overrides else content / "patreon-overrides.yaml"
    )
    urls = read_feed_urls(Path(a.feeds).expanduser())
    secrets = tuple(urls)
    try:
        feeds = fetch_feeds(urls, cache, fetch)
        problems: list[str] = []
        images = Images(cache, fetch)
        plans, sources = build_plans(content, feeds, overrides, images, a.force, problems)
        print(render(plans, a.apply, a.force))
        for p in problems:
            print(f"PROBLEM: {p}")
        if problems or any(p.ambiguous for p in plans):
            return 1
        if a.apply:
            apply_plans(content, plans, sources, fetch, convert, a.force)
            print("\napplied; run `make content-build` to check the catalog")
        return 0
    except PatreonError as e:
        raise PatreonError(redact(str(e), secrets)) from None
    except Exception:
        raise PatreonError(redact(traceback.format_exc(), secrets)) from None


def main(argv: list[str]) -> int:
    try:
        return run(argv)
    except PatreonError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
