#!/usr/bin/env bash
# Generates App/Resources/DevContent: a small, silent dev library so the Debug app shows real
# screens without AWS. Two collections ("Legends of Magic Woods", 2 seasons; "Tales from the
# Hollow", 1 season), silent low-bitrate m4a stories and painted placeholder covers in the
# approved mockup's palette, then catalog.json from the backend content builder.
# Needs: ffmpeg, ImageMagick (`magick`), uv. Usage: make app-devfixture
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/App/Resources/DevContent"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SRC="$WORK/content"
mkdir -p "$SRC/art"

for tool in ffmpeg magick uv; do
  command -v "$tool" >/dev/null || { echo "make-devcontent: '$tool' not found" >&2; exit 2; }
done

# Season 1 titles and lengths (minutes) from docs/design/screens-approved.html.
S1_TITLES=(
  "The Pumpkin of Magic Woods (Part I)" "The Pumpkin of Magic Woods (Part II)"
  "The Pumpkin of Magic Woods (Part III)" "Dr. Didmore" "The Vitamin E Door" "Cookie KItten"
  "Whisker & Myrrh" "Attack of the Fuzzy Bloodsuckers!" "Mr. Ribbits" "Pranking the Prankster"
  "A Rabid, Meat-Eating Brontosaurus Rex!" "The Lava Cave" "In the Belly of Mr. Bliss"
  "Golden Bubble Gum Backpack" "Roo-Roo" "The Marvelous Meadow" "Silent K" "Ghost Town"
  "City of Penelopolee" "Whisker on the Lam" "The Elephant Bus"
  "The Queen of the Forest in the Sky"
)
S1_MINS=(17 12 9 14 7 10 9 9 10 9 8 9 15 12 9 11 8 15 9 12 8 8)
S2_TITLES=("The Moonlit Bridge" "Owl's Lost Spectacles" "The Snow That Sang")
S2_MINS=(10 11 12)
# Stories 4 to 8 are the "Doggie" stories (own covers): what a spoken "doggy" has to find.
TALES_TITLES=(
  "The Mushroom Door" "Badger's Birthday" "A Lantern for Hedgehog" "Doggie Falls in Love"
  "Doggie’s Magic Wand" "Doggie and the Moon Pie" "Doggie’s Big Dig" "Doggie Learns to Swim"
)
TALES_MINS=(6 8 7 7 9 8 6 10)

# Cover palettes: top, bottom, moon (from the mockup's placeholder covers).
PALETTES=(
  "#3B1F2B #E2572B #FFB347" "#2E3A5C #7A6FD0 #F4C2E3" "#5C3A12 #F2B53A #FFE6A6"
  "#22402F #6BAA6E #DDF2C8" "#3D2410 #D9731F #FFD08A" "#203448 #5B8DB8 #CFE4F2"
  "#1E2650 #5A5FB0 #F3E6A8"
)

# cover <out.png> <top> <bottom> <moon> <hill style: hills|pines|dome>
cover() {
  local out="$1" a="$2" b="$3" c="$4" style="$5" hill
  case "$style" in
    pines) hill="path 'M 0,375 L 75,225 L 150,375 L 225,175 L 300,375 L 375,212 L 450,375 L 525,237 L 600,375 L 600,600 L 0,600 Z'" ;;
    dome) hill="path 'M 0,375 Q 300,175 600,375 L 600,600 L 0,600 Z'" ;;
    *) hill="path 'M 0,375 Q 150,275 300,350 T 600,300 L 600,600 L 0,600 Z'" ;;
  esac
  magick -size 600x600 "gradient:$a-$b" \
    -fill "$c" -draw "circle 445,145 445,210" \
    -fill "${a}BF" -draw "$hill" \
    -fill "${c}CC" -draw "circle 120,460 120,468" -draw "circle 250,520 250,526" \
    -draw "circle 390,470 390,479" -draw "circle 500,540 500,546" -draw "circle 180,300 180,305" \
    -strip "$out"
}

# story <collection> <season> <number> <title> <minutes>
story() {
  local dir="$SRC/$1/season-$(printf %02d "$2")"
  mkdir -p "$dir"
  ffmpeg -nostdin -loglevel error -y -f lavfi -i anullsrc=r=16000:cl=mono -t "$(($5 * 60))" \
    -c:a aac -b:a 12k "$dir/$3 $4.m4a"
}

echo "Generating covers..."
cover "$SRC/art/legends.png" "#14302B" "#2F6B4F" "#F2C75C" pines
cover "$SRC/art/tales.png" "#3A2540" "#9C5C8F" "#F6C7A0" dome

META="$SRC/metadata.yaml"
cat >"$META" <<YAML
collections:
  - id: legends
    title: Legends of Magic Woods
    subtitle: Legends
    description: Bedtime adventures from deep in the woods.
    artwork: art/legends.png
    accentColor: "#2F6B4F"
    seasons:
      - number: 1
        episodes:
YAML
echo "Generating Legends season 1 (${#S1_TITLES[@]} silent stories)..."
for i in "${!S1_TITLES[@]}"; do
  n=$((i + 1))
  read -r a b c <<<"${PALETTES[$((i % ${#PALETTES[@]}))]}"
  styles=(hills dome hills pines)
  cover "$SRC/art/legends-s1-e$n.png" "$a" "$b" "$c" "${styles[$((i % 4))]}"
  echo "          $n: { artwork: art/legends-s1-e$n.png }" >>"$META"
  story legends 1 "$n" "${S1_TITLES[$i]}" "${S1_MINS[$i]}"
done
echo "      - number: 2" >>"$META"
for i in "${!S2_TITLES[@]}"; do story legends 2 "$((i + 1))" "${S2_TITLES[$i]}" "${S2_MINS[$i]}"; done
cat >>"$META" <<YAML
  - id: tales
    title: Tales from the Hollow
    subtitle: Tales
    artwork: art/tales.png
    accentColor: "#9C5C8F"
    seasons:
      - number: 1
        episodes:
YAML
for i in "${!TALES_TITLES[@]}"; do
  n=$((i + 1))
  if [ "$n" -gt 3 ]; then
    read -r a b c <<<"${PALETTES[$(((i + 2) % ${#PALETTES[@]}))]}"
    cover "$SRC/art/tales-s1-e$n.png" "$a" "$b" "$c" dome
    echo "          $n: { artwork: art/tales-s1-e$n.png }" >>"$META"
  fi
  story tales 1 "$n" "${TALES_TITLES[$i]}" "${TALES_MINS[$i]}"
done

echo "Building catalog..."
(cd "$ROOT/backend" && uv run --locked python -m mwp.content build "$SRC")

# Lay files out by their catalog keys (audio/<collection>/s<N>/..., art/...), as the CDN does.
echo "Copying into ${OUT}..."
find "$OUT" -mindepth 1 ! -name README.md -exec rm -rf {} +
(cd "$ROOT/backend" && uv run --locked python - "$SRC" "$OUT" <<'PY'
import shutil, sys, time
from pathlib import Path
from mwp.content import _collect

src, out = Path(sys.argv[1]), Path(sys.argv[2])
_, sources = _collect(src, int(time.time()))
for key, path in sources.items():
    dest = out / key
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(path, dest)
print(f"copied {len(sources)} files")
PY
)
cp "$SRC/catalog.json" "$OUT/catalog.json"
echo "DevContent ready: $(du -sh "$OUT" | cut -f1)"
