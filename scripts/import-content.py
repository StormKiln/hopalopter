#!/usr/bin/env python3
"""Import Magic Woods season zips into content/ and write content/metadata.yaml.

Source layout (as downloaded):
  <SRC>/<n> - <Collection Title>/Season <N> - <Season Title>.zip
each zip holding "<n> <Episode Title>.m4a|.mp3" files (any folder inside the zip).

Episode titles: "_" in a filename stands for an apostrophe ("Bobcat_s Tale"), so it is
replaced with "’". Existing content/metadata.yaml is never overwritten (pass --force).
Usage: import-content.py SRC DEST [--force]
"""

from __future__ import annotations

import re
import sys
import zipfile
from pathlib import Path

COLLECTION_IDS = {
    "Magic Woods": "magic-woods",
    "Legends of Magic Woods": "legends",
    "Worlds Beyond Magic Woods": "worlds-beyond",
}
COLLECTION_DIR = re.compile(r"^(\d+) - (.+)$")
SEASON_ZIP = re.compile(r"^Season (\d+) - (.+)\.zip$")
EPISODE = re.compile(r"^(\d+)\s+(.+)\.(m4a|mp3)$", re.IGNORECASE)


def clean(title: str) -> str:
    return title.replace("_", "’").strip()


def yaml_str(s: str) -> str:
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


Job = tuple[Path, str, Path]  # (zip, member name inside it, output file)


def plan(src: Path, dest: Path):
    """Read every zip's directory (no extraction) and decide what to write.

    Returns (problems, collections, jobs). Nothing is written, so a bad library is reported in
    full before any audio is copied.
    """
    problems: list[str] = []
    collections: list[tuple[int, str, str, list[tuple[int, str]]]] = []
    jobs: list[Job] = []
    out_of: dict[tuple[str, int, int], str] = {}  # (collection, season, episode) -> zip name

    for cdir in sorted(p for p in src.iterdir() if p.is_dir()):
        m = COLLECTION_DIR.match(cdir.name)
        if not m or m.group(2) not in COLLECTION_IDS:
            problems.append(f"unknown collection folder: {cdir.name}")
            continue
        order, ctitle = int(m.group(1)), m.group(2)
        cid = COLLECTION_IDS[ctitle]
        seasons: dict[int, tuple[str, str]] = {}  # season number -> (title, zip name)
        for z in sorted(cdir.glob("*.zip")):
            sm = SEASON_ZIP.match(z.name)
            if not sm:
                problems.append(f"unparseable season zip: {z}")
                continue
            snum, stitle = int(sm.group(1)), clean(sm.group(2))
            if snum in seasons:
                problems.append(
                    f"duplicate season {snum} in {cid}: {seasons[snum][1]} and {z.name}"
                )
            else:
                seasons[snum] = (stitle, z.name)
            sdir = dest / cid / f"season-{snum:02d}"
            count = 0
            with zipfile.ZipFile(z) as zf:
                for info in zf.infolist():
                    name = Path(info.filename).name
                    if info.is_dir() or name.startswith(".") or "__MACOSX" in info.filename:
                        continue
                    em = EPISODE.match(name)
                    if not em:
                        problems.append(f"unparseable episode {name!r} in {z.name}")
                        continue
                    num = int(em.group(1))
                    key = (cid, snum, num)
                    if key in out_of:
                        problems.append(
                            f"duplicate episode {num} in {cid} season {snum}: "
                            f"{out_of[key]} and {z.name}"
                        )
                        continue
                    out_of[key] = z.name
                    jobs.append(
                        (
                            z,
                            info.filename,
                            sdir / f"{num} {clean(em.group(2))}.{em.group(3).lower()}",
                        )
                    )
                    count += 1
            print(f"{cid} season {snum}: {count} stories — {stitle}")
        collections.append((order, cid, ctitle, sorted((n, t) for n, (t, _) in seasons.items())))
    return problems, collections, jobs


def extract(jobs: list[Job]) -> None:
    for zpath, member, out in jobs:
        out.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(zpath) as zf:
            info = zf.getinfo(member)
            if out.exists() and out.stat().st_size == info.file_size:
                continue
            with zf.open(info) as r, open(out, "wb") as w:
                while chunk := r.read(1 << 20):
                    w.write(chunk)


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    src, dest = Path(argv[0]).expanduser(), Path(argv[1]).expanduser()
    force = "--force" in argv[2:]
    if not src.is_dir():
        print(f"error: source folder not found: {src}", file=sys.stderr)
        return 2

    problems, collections, jobs = plan(src, dest)
    if problems:
        print("\n".join(problems), file=sys.stderr)
        return 1
    extract(jobs)

    meta = dest / "metadata.yaml"
    if meta.exists() and not force:
        print(f"kept existing {meta} (use --force to rewrite)")
        return 0
    lines = ["collections:"]
    for _, cid, ctitle, seasons in sorted(collections):
        lines += [f"  - id: {cid}", f"    title: {yaml_str(ctitle)}", "    seasons:"]
        for snum, stitle in seasons:
            lines += [f"      - number: {snum}", f"        title: {yaml_str(stitle)}"]
    dest.mkdir(parents=True, exist_ok=True)
    meta.write_text("\n".join(lines) + "\n")
    print(f"wrote {meta}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
