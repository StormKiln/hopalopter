"""Content pipeline: build `catalog.json` from a content folder and sync it to S3.

Usage: python -m mwp.content build <content-dir>
       MWP_BUCKET=... [MWP_DISTRIBUTION=...] python -m mwp.content sync <content-dir>
"""

import hashlib
import json
import os
import re
import sys
import time
import unicodedata
from collections.abc import Iterable
from pathlib import Path
from typing import Any
from urllib.parse import quote

import yaml
from botocore.exceptions import ClientError
from mutagen.mp3 import MP3
from mutagen.mp4 import MP4

AUDIO_FORMATS = {".m4a": "m4a", ".mp3": "mp3"}
AUDIO_TYPES = {"m4a": "audio/mp4", "mp3": "audio/mpeg"}
ART_TYPES = {".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png"}
CATALOG = "catalog.json"
_FILENAME = re.compile(r"(\d+)\s+(\S.*)")
_SEASON_DIR = re.compile(r"season-(\d+)")
_COLLECTION_ID = re.compile(r"[a-z0-9][a-z0-9-]*")


class ContentError(Exception):
    """Raised with every problem found in the content folder."""

    def __init__(self, problems: list[str] | str) -> None:
        self.problems = [problems] if isinstance(problems, str) else problems
        super().__init__("\n".join(self.problems))


def slugify(s: str) -> str:
    ascii_ = unicodedata.normalize("NFKD", s).encode("ascii", "ignore").decode()
    return re.sub(r"[^a-z0-9]+", "-", ascii_.lower()).strip("-") or "untitled"


def parse_filename(name: str) -> tuple[int, str]:
    """`"11 A Rabid Rex!.m4a"` -> `(11, "A Rabid Rex!")`; the title is kept verbatim."""
    m = _FILENAME.fullmatch(os.path.splitext(name)[0])
    if not m:
        raise ContentError(f"cannot parse episode filename (expected '<number> <title>'): {name}")
    return int(m.group(1)), m.group(2).strip()


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def _duration(path: Path, fmt: str) -> float:
    info = (MP4(path) if fmt == "m4a" else MP3(path)).info
    return round(float(info.length), 3)


def _compact(d: dict[str, Any]) -> dict[str, Any]:
    return {k: v for k, v in d.items() if v is not None}


def _text(
    d: dict[str, Any], key: str, where: str, problems: list[str], required: bool = False
) -> str | None:
    """A metadata string field: absent -> None; wrong type (or empty if required) -> problem."""
    v = d.get(key)
    if v is None:
        if required:
            problems.append(f"{where}: {key} is required")
        return None
    if not isinstance(v, str) or (required and not v.strip()):
        problems.append(f"{where}: {key} must be {'a non-empty ' if required else 'a '}string")
        return None
    return v


def episode_sequence(numbers: Iterable[int], after: dict[int, int]) -> list[int]:
    """Story order of a season, as file numbers.

    Files run in number order, except each number in `after` (number -> anchor) sits directly
    after its anchor (0 = first); several after one anchor keep number order, and an anchor may
    itself be placed. Raises `ContentError` for an unknown anchor or a cycle.
    """
    numbers = set(numbers)
    problems = [
        f"episode {n}: after {a}, no such episode"
        for n, a in sorted(after.items())
        if a != 0 and a not in numbers
    ] + [f"episode {n}: cannot be placed after itself" for n, a in sorted(after.items()) if n == a]
    if problems:
        raise ContentError(problems)
    children: dict[int, list[int]] = {}
    for n in sorted(after):
        children.setdefault(after[n], []).append(n)
    out: list[int] = []

    def emit(n: int) -> None:
        out.append(n)
        for c in children.get(n, []):
            emit(c)

    for n in [*children.get(0, []), *sorted(numbers - set(after))]:
        emit(n)
    if len(out) != len(numbers):
        raise ContentError(
            f"episodes placed with 'after' form a cycle: {sorted(numbers - set(out))}"
        )
    return out


def _season_dir(collection_dir: Path, n: int, problems: list[str]) -> Path:
    """Accepts `season-1` or `season-01`, but not both."""
    padded, plain = collection_dir / f"season-{n:02d}", collection_dir / f"season-{n}"
    if padded != plain and padded.is_dir() and plain.is_dir():
        problems.append(f"{collection_dir.name}: both {plain.name}/ and {padded.name}/ exist")
    return plain if plain.is_dir() and not padded.is_dir() else padded


def build_catalog(content_dir: Path, version: int) -> dict[str, Any]:
    return _collect(content_dir, version)[0]


def _collect(content_dir: Path, version: int) -> tuple[dict[str, Any], dict[str, Path]]:
    """Returns the catalog plus every uploadable file keyed by its S3 key."""
    problems: list[str] = []
    meta_path = content_dir / "metadata.yaml"
    if not meta_path.is_file():
        raise ContentError(f"missing {meta_path}")
    meta = yaml.safe_load(meta_path.read_text()) or {}
    collections: list[dict[str, Any]] = []
    seasons: list[dict[str, Any]] = []
    episodes: list[dict[str, Any]] = []
    known_dirs: set[str] = set()
    sources: dict[str, Path] = {}

    art_root = (content_dir / "art").resolve()

    def check_art(path: Any, where: str) -> str | None:
        if path is None or path == "":
            return None
        if not isinstance(path, str):
            problems.append(f"{where}: artwork must be a string path")
            return None
        rel = Path(path)
        full = (content_dir / rel).resolve()
        if rel.is_absolute() or ".." in rel.parts or not full.is_relative_to(art_root):
            problems.append(f"{where}: artwork must be a relative path under art/: {path}")
        elif not full.is_file():
            problems.append(f"{where}: artwork file not found: {path}")
        elif rel.suffix.lower() not in ART_TYPES:
            problems.append(f"{where}: artwork must be .jpg or .png: {path}")
        else:
            sources[rel.as_posix()] = full
            return rel.as_posix()
        return None

    def as_int(v: Any) -> int | None:
        return v if isinstance(v, int) and not isinstance(v, bool) and v > 0 else None

    raw_collections = meta.get("collections") if isinstance(meta, dict) else None
    if not isinstance(raw_collections, list):
        raise ContentError("metadata.yaml: 'collections' must be a list")
    seen_cids: set[str] = set()
    for c_idx, c in enumerate(raw_collections, start=1):
        if not isinstance(c, dict):
            problems.append(f"collection #{c_idx}: must be a mapping")
            continue
        cid = c.get("id")
        if not isinstance(cid, str) or not _COLLECTION_ID.fullmatch(cid):
            problems.append(f"collection #{c_idx}: id must match [a-z0-9][a-z0-9-]*: {cid!r}")
            continue
        where = f"collection {cid}"
        n_problems = len(problems)
        c_title = _text(c, "title", where, problems, required=True)
        c_sub = _text(c, "subtitle", where, problems)
        c_desc = _text(c, "description", where, problems)
        c_accent = _text(c, "accentColor", where, problems)
        if len(problems) > n_problems:
            continue
        if cid in seen_cids:
            problems.append(f"collection {cid}: duplicate collection id")
            continue
        seen_cids.add(cid)
        known_dirs.add(cid)
        collections.append(
            _compact(
                {
                    "id": cid,
                    "title": c_title,
                    "subtitle": c_sub,
                    "description": c_desc,
                    "artwork": check_art(c.get("artwork"), f"collection {cid}"),
                    "accentColor": c_accent,
                    "order": c_idx,
                }
            )
        )
        declared: set[int] = set()
        raw_seasons = c.get("seasons") or []
        if not isinstance(raw_seasons, list):
            problems.append(f"collection {cid}: 'seasons' must be a list")
            raw_seasons = []
        for s in raw_seasons:
            n = as_int(s.get("number")) if isinstance(s, dict) else None
            if n is None:
                problems.append(f"collection {cid}: season needs a positive integer 'number'")
                continue
            if n in declared:
                problems.append(f"collection {cid}: duplicate season number {n}")
                continue
            declared.add(n)
            sid = f"{cid}-s{n}"
            s_dir = _season_dir(content_dir / cid, n, problems)
            s_title = _text(s, "title", f"season {sid}", problems)
            s_desc = _text(s, "description", f"season {sid}", problems)
            s_order = s.get("order", n)
            if as_int(s_order) is None:
                problems.append(f"season {sid}: order must be a positive integer")
                s_order = n
            raw_eps = s.get("episodes") or {}
            overrides: dict[int, dict[str, Any]] = {}
            if not isinstance(raw_eps, dict):
                problems.append(f"season {sid}: 'episodes' must be a mapping keyed by number")
                raw_eps = {}
            for k, v in raw_eps.items():
                if as_int(k) is None or not isinstance(v, dict):
                    problems.append(
                        f"season {sid}: episode override {k!r} must map a number to a mapping"
                    )
                else:
                    overrides[k] = v
            eps = _build_episodes(s_dir, cid, n, overrides, problems, check_art, sources)
            episodes.extend(eps)
            season_bytes = sum(e["sizeBytes"] for e in eps)
            seasons.append(
                _compact(
                    {
                        "id": sid,
                        "collectionId": cid,
                        "number": n,
                        "title": s_title or f"Season {n}",
                        "description": s_desc,
                        "artwork": check_art(s.get("artwork"), f"season {sid}"),
                        "order": s_order,
                        "sizeBytes": season_bytes,
                    }
                )
            )
        c_dir = content_dir / cid
        for d in sorted(c_dir.iterdir()) if c_dir.is_dir() else []:
            m = _SEASON_DIR.fullmatch(d.name)
            if d.is_dir() and m and int(m.group(1)) not in declared:
                problems.append(
                    f"{d.relative_to(content_dir)}: season folder has no metadata entry"
                )
    for d in sorted(content_dir.iterdir()):
        if d.is_dir() and d.name not in known_dirs and d.name != "art" and d.name[0] != ".":
            problems.append(f"{d.name}/: collection folder has no metadata entry")
    if problems:
        raise ContentError(problems)
    catalog = {
        "version": version,
        "collections": collections,
        "seasons": seasons,
        "episodes": episodes,
    }
    return catalog, sources


def _build_episodes(
    s_dir: Path,
    cid: str,
    season: int,
    overrides: dict[int, dict[str, Any]],
    problems: list[str],
    check_art: Any,
    sources: dict[str, Path],
) -> list[dict[str, Any]]:
    if not s_dir.is_dir():
        problems.append(f"{s_dir.name}: season folder for {cid} season {season} not found")
        return []
    seen: dict[int, str] = {}
    found: list[tuple[int, str, Path, str]] = []
    for f in sorted(s_dir.iterdir()):
        if f.name.startswith(".") or not f.is_file():
            continue
        fmt = AUDIO_FORMATS.get(f.suffix.lower())
        if fmt is None:
            problems.append(f"{cid}/{s_dir.name}/{f.name}: unsupported extension {f.suffix!r}")
            continue
        try:
            number, title = parse_filename(f.name)
        except ContentError as e:
            problems.extend(e.problems)
            continue
        if number in seen:
            problems.append(
                f"{cid}/{s_dir.name}: duplicate episode number {number} "
                f"({seen[number]!r} and {f.name!r})"
            )
            continue
        seen[number] = f.name
        found.append((number, title, f, fmt))
    for number in sorted(set(overrides) - set(seen)):
        problems.append(f"{cid}/{s_dir.name}: metadata overrides episode {number}, no such file")
    afters: dict[int, int] = {}
    for number, o in sorted(overrides.items()):
        a = o.get("after")
        if a is None:
            continue
        if not isinstance(a, int) or isinstance(a, bool) or a < 0:
            problems.append(
                f"{cid}/{s_dir.name}: episode {number}: after must be 0 or an episode number"
            )
        elif number in seen:
            afters[number] = a
    try:
        sequence = episode_sequence(seen, afters)
    except ContentError as e:
        problems.extend(f"{cid}/{s_dir.name}: {p}" for p in e.problems)
        return []
    # Ids and audio keys come from the file number and never move. Only when a season places
    # episodes with `after` do `number` and `order` become the story's position.
    position = {n: i for i, n in enumerate(sequence, start=1)} if afters else {}
    by_number = {n: (t, f, fmt) for n, t, f, fmt in found}
    out: list[dict[str, Any]] = []
    for number in sequence:
        parsed_title, f, fmt = by_number[number]
        o = overrides.get(number, {})
        try:
            duration = _duration(f, fmt)
        except Exception as e:  # mutagen raises assorted types for unreadable audio
            problems.append(f"{cid}/{s_dir.name}/{f.name}: cannot read audio ({e})")
            continue
        eid = f"{cid}-s{season}-e{number:02d}"
        title = _text(o, "title", f"episode {eid}", problems) or parsed_title
        ep_desc = _text(o, "description", f"episode {eid}", problems)
        audio_path = f"audio/{cid}/s{season}/{number:02d}-{slugify(title)}.{fmt}"
        sources[audio_path] = f
        shown = position.get(number, number)
        out.append(
            _compact(
                {
                    "id": eid,
                    "seasonId": f"{cid}-s{season}",
                    "number": shown,
                    "title": title,
                    "description": ep_desc,
                    "durationSec": duration,
                    "audioPath": audio_path,
                    "format": fmt,
                    "sizeBytes": f.stat().st_size,
                    "sha256": _sha256(f),
                    "artwork": check_art(o.get("artwork"), f"episode {eid}"),
                    "order": shown,
                }
            )
        )
    return out


def _content_type(key: str) -> str:
    suffix = Path(key).suffix.lower()
    if suffix in ART_TYPES:
        return ART_TYPES[suffix]
    return AUDIO_TYPES[AUDIO_FORMATS[suffix]]


def _remote_sha(s3: Any, bucket: str, key: str) -> tuple[bool, str | None]:
    """(exists, sha256 metadata); an object without our metadata exists with sha None."""
    try:
        head = s3.head_object(Bucket=bucket, Key=key)
    except ClientError as e:
        if e.response["Error"]["Code"] in {"404", "NoSuchKey", "NotFound"}:
            return False, None
        raise
    return True, head.get("Metadata", {}).get("sha256")


def sync_content(
    content_dir: Path,
    bucket: str,
    s3: Any,
    cloudfront: Any = None,
    distribution_id: str | None = None,
) -> list[str]:
    """Build the catalog, upload changed audio/artwork, then `catalog.json` last.

    The catalog is built here (and written to content/catalog.json) so it always matches the
    media uploaded. Returns the keys uploaded; CloudFront invalidates the catalog and any
    media that replaced an existing object.
    """
    catalog, sources = _collect(content_dir, int(time.time()))
    body = json.dumps(catalog, indent=2, ensure_ascii=False)
    (content_dir / CATALOG).write_text(body)
    uploaded: list[str] = []
    existed: list[str] = []
    for key, path in sorted(sources.items()):
        digest = _sha256(path)
        exists, remote = _remote_sha(s3, bucket, key)
        if remote == digest:
            continue
        if exists:
            existed.append(key)
        s3.upload_file(
            str(path),
            bucket,
            key,
            ExtraArgs={"ContentType": _content_type(key), "Metadata": {"sha256": digest}},
        )
        uploaded.append(key)
    s3.put_object(
        Bucket=bucket,
        Key=CATALOG,
        Body=body.encode(),
        ContentType="application/json",
        CacheControl="max-age=60",  # the CDN catalog behaviour caps TTL at 60 s
    )
    uploaded.append(CATALOG)
    if cloudfront is not None and distribution_id:
        paths = [quote(f"/{k}", safe="/") for k in [*existed, CATALOG]]
        cloudfront.create_invalidation(
            DistributionId=distribution_id,
            InvalidationBatch={
                "Paths": {"Quantity": len(paths), "Items": paths},
                "CallerReference": f"mwp-{time.time_ns()}",
            },
        )
    return uploaded


def main(argv: list[str]) -> int:
    if len(argv) != 2 or argv[0] not in {"build", "sync"}:
        print(__doc__, file=sys.stderr)
        return 2
    command, content_dir = argv[0], Path(argv[1])
    try:
        if command == "build":
            catalog = build_catalog(content_dir, version=int(time.time()))
            (content_dir / CATALOG).write_text(json.dumps(catalog, indent=2, ensure_ascii=False))
            print(
                f"wrote {content_dir / CATALOG}: {len(catalog['collections'])} collections, "
                f"{len(catalog['seasons'])} seasons, {len(catalog['episodes'])} episodes"
            )
            return 0
        bucket = os.environ.get("MWP_BUCKET")
        if not bucket:
            print("error: MWP_BUCKET is not set", file=sys.stderr)
            return 2
        import boto3

        distribution = os.environ.get("MWP_DISTRIBUTION") or None
        keys = sync_content(
            content_dir,
            bucket,
            boto3.client("s3"),
            boto3.client("cloudfront") if distribution else None,
            distribution,
        )
        print(f"uploaded {len(keys)} object(s):", *keys, sep="\n  ")
        return 0
    except ContentError as e:
        print(f"content error:\n{e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
