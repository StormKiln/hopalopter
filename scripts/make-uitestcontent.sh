#!/usr/bin/env bash
# Generates App/Resources/UITestContent: one collection with 5 silent 30 s stories, used by the
# UI tests (`-UITestFixture`). Nothing generated is committed. Needs ffmpeg and uv.
# Usage: make app-uitestfixture
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/App/Resources/UITestContent"
# Incremental: nothing to do while the output is newer than this script.
if [ -f "$OUT/catalog.json" ] && [ "$OUT/catalog.json" -nt "$0" ]; then
  echo "UITestContent is up to date"
  exit 0
fi
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SRC="$WORK/content"

for tool in ffmpeg uv; do
  command -v "$tool" >/dev/null || { echo "make-uitestcontent: '$tool' not found" >&2; exit 2; }
done

# The Doggie titles are what a spoken "doggy" has to find (voice search UI test).
TITLES=("The Lantern Path" "The Quiet Pond" "The Sleepy Fox" "Doggie Falls in Love" "Doggie’s Magic Wand")
# Descriptions, by story number (no double quotes: they go into YAML). Story 1's is long, with
# "Jerome" far in (only the description has it: the search and "More" tests); story 3 has none.
# None may say "pond", "quiet", "zebra" or "doggy"/"doggie": the search tests count on titles.
DESCS=(
  "A boy follows a glowing lantern along a winding path through the dark trees, past the sleeping owls and the silver stream, until he reaches a hidden clearing where Jerome the bat is waiting to tell him a secret about the moon."
  "Frogs sing the sun to sleep."
  ""
  "A tail-wagging adventure."
  "A wand with one trick."
)
DIR="$SRC/tests/season-01"
mkdir -p "$DIR"
cat >"$SRC/metadata.yaml" <<YAML
collections:
  - id: tests
    title: Test Tales
    subtitle: Tests
    accentColor: "#2F6B4F"
    seasons:
      - number: 1
        episodes:
YAML
for i in "${!TITLES[@]}"; do
  ffmpeg -nostdin -loglevel error -y -f lavfi -i anullsrc=r=16000:cl=mono -t 30 \
    -c:a aac -b:a 12k "$DIR/$((i + 1)) ${TITLES[$i]}.m4a"
  [ -z "${DESCS[$i]}" ] || echo "          $((i + 1)): { description: \"${DESCS[$i]}\" }" >>"$SRC/metadata.yaml"
done

find "$OUT" -mindepth 1 ! -name README.md -exec rm -rf {} +
(cd "$ROOT/backend" && uv run --locked python - "$SRC" "$OUT" <<'PY'
import json, shutil, sys, time
from pathlib import Path
from mwp.content import build_catalog

src, out = Path(sys.argv[1]), Path(sys.argv[2])
catalog = build_catalog(src, int(time.time()))
for episode in catalog["episodes"].values() if isinstance(catalog["episodes"], dict) else catalog["episodes"]:
    season = f"season-{int(episode['audioPath'].split('/')[2][1:]):02d}"
    number = episode["number"]
    source = next((src / episode["audioPath"].split("/")[1] / season).glob(f"{number} *.m4a"))
    dest = out / episode["audioPath"]
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, dest)
(out / "catalog.json").write_text(json.dumps(catalog, indent=2, ensure_ascii=False))
print(f"wrote {len(catalog['episodes'])} episodes")
PY
)
echo "UITestContent ready: $(du -sh "$OUT" | cut -f1)"
