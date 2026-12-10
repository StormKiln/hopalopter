import hashlib
import json
import re
import shutil
from pathlib import Path
from typing import Any

import boto3
import pytest
from moto import mock_aws

from mwp.content import ContentError, build_catalog, parse_filename, slugify, sync_content

FIXTURES = Path(__file__).parent / "fixtures" / "content"
SWIFT_FIXTURE = (
    Path(__file__).resolve().parents[2]
    / "Packages/MWPCore/Tests/MWPCoreTests/Fixtures/catalog.json"
)
SWIFT_MODELS = (
    Path(__file__).resolve().parents[2]
    / "Packages/MWPCore/Sources/MWPCore/Catalog/CatalogModels.swift"
)
BUCKET = "mwp-test-content"


@pytest.fixture
def content(tmp_path: Path) -> Path:
    dest = tmp_path / "content"
    shutil.copytree(FIXTURES, dest)
    return dest


@pytest.mark.parametrize(
    ("name", "expected"),
    [
        ("1 The Pumpkin of Magic Woods (Part I).m4a", (1, "The Pumpkin of Magic Woods (Part I)")),
        ("6 Cookie KItten.m4a", (6, "Cookie KItten")),
        ("7 Whisker & Myrrh.m4a", (7, "Whisker & Myrrh")),
        (
            "11 A Rabid, Meat-Eating Brontosaurus Rex!.m4a",
            (11, "A Rabid, Meat-Eating Brontosaurus Rex!"),
        ),
        ("22 The Queen of the Forest in the Sky.m4a", (22, "The Queen of the Forest in the Sky")),
    ],
)
def test_parse_filename(name: str, expected: tuple[int, str]) -> None:
    assert parse_filename(name) == expected


@pytest.mark.parametrize("name", ["Untitled.m4a", "12.m4a", "x 12 Title.m4a", ""])
def test_parse_filename_rejects(name: str) -> None:
    with pytest.raises(ContentError):
        parse_filename(name)


def test_slugify() -> None:
    assert (
        slugify("A Rabid, Meat-Eating Brontosaurus Rex!") == "a-rabid-meat-eating-brontosaurus-rex"
    )
    assert slugify("Whisker & Myrrh") == "whisker-myrrh"
    assert slugify("  Café -- Crème  ") == "cafe-creme"
    assert slugify("!!!") == "untitled"


def test_build_catalog_fixture_tree(content: Path) -> None:
    cat = build_catalog(content, version=42)
    assert cat["version"] == 42
    assert [c["id"] for c in cat["collections"]] == ["legends"]
    assert cat["collections"][0]["subtitle"] == "Old stories"
    assert cat["collections"][0]["order"] == 1
    (season,) = cat["seasons"]
    assert season["id"] == "legends-s1"
    assert season["collectionId"] == "legends"
    assert season["title"] == "The First Season"
    assert season["order"] == season["number"] == 1
    e1, e6 = cat["episodes"]
    assert [e["id"] for e in (e1, e6)] == ["legends-s1-e01", "legends-s1-e06"]
    assert e1["title"] == "The Pumpkin of Magic Woods (Part I)"
    assert e1["audioPath"] == "audio/legends/s1/01-the-pumpkin-of-magic-woods-part-i.m4a"
    assert e1["format"] == "m4a"
    assert e6["title"] == "Cookie KItten"
    assert e6["audioPath"] == "audio/legends/s1/06-cookie-kitten.mp3"
    assert e6["format"] == "mp3"
    assert e6["description"] == "A kitten tale."
    assert e6["order"] == e6["number"] == 6
    for ep, src in (
        (e1, "1 The Pumpkin of Magic Woods (Part I).m4a"),
        (e6, "6 Cookie KItten.mp3"),
    ):
        data = (content / "legends/season-01" / src).read_bytes()
        assert ep["sha256"] == hashlib.sha256(data).hexdigest()
        assert ep["sizeBytes"] == len(data)
        assert ep["durationSec"] == pytest.approx(1.0, abs=0.1)
    assert season["sizeBytes"] == e1["sizeBytes"] + e6["sizeBytes"]
    json.dumps(cat)


def test_default_season_title_and_overrides(content: Path) -> None:
    (content / "metadata.yaml").write_text(
        """
collections:
  - id: legends
    title: L
    seasons:
      - number: 1
        episodes:
          1: {title: Renamed, description: d, artwork: art/e1.jpg}
"""
    )
    (content / "art").mkdir()
    (content / "art/e1.jpg").write_bytes(b"jpg")
    cat = build_catalog(content, version=1)
    assert cat["seasons"][0]["title"] == "Season 1"
    ep = cat["episodes"][0]
    assert (ep["title"], ep["description"], ep["artwork"]) == ("Renamed", "d", "art/e1.jpg")
    assert ep["audioPath"].endswith("01-renamed.m4a")


def test_errors_are_aggregated(content: Path) -> None:
    season = content / "legends/season-01"
    shutil.copy(season / "1 The Pumpkin of Magic Woods (Part I).m4a", season / "1 Again.m4a")
    (season / "9 Broken.m4a").write_bytes(b"not audio")
    (season / "no number here.m4a").write_bytes(b"x")
    (season / "7 Seven.wav").write_bytes(b"x")
    (season / ".DS_Store").write_bytes(b"x")  # ignored
    (content / "legends/season-02").mkdir()  # no metadata entry
    with pytest.raises(ContentError) as exc:
        build_catalog(content, version=1)
    text = str(exc.value)
    assert "duplicate episode number 1" in text
    assert "9 Broken.m4a: cannot read audio" in text
    assert "no number here.m4a" in text
    assert "7 Seven.wav" in text
    assert "season-02" in text
    assert ".DS_Store" not in text


def test_missing_metadata_artwork_is_an_error(content: Path) -> None:
    (content / "metadata.yaml").write_text(
        "collections:\n  - id: legends\n    title: L\n    artwork: art/nope.jpg\n"
        "    seasons:\n      - number: 1\n"
    )
    with pytest.raises(ContentError, match="art/nope.jpg"):
        build_catalog(content, version=1)


def _swift_fields() -> dict[str, tuple[set[str], set[str]]]:
    """Per Swift struct: (all property names, required i.e. non-optional property names)."""
    src = SWIFT_MODELS.read_text()
    out: dict[str, tuple[set[str], set[str]]] = {}
    for name, body in re.findall(r"public struct (\w+): [^{]*\{(.*?)\n  public init", src, re.S):
        props = re.findall(r"public var (\w+): ([\w\[\]]+\??)", body)
        out[name] = ({n for n, _ in props}, {n for n, t in props if not t.endswith("?")})
    return out


def test_catalog_matches_swift_models_and_fixture(content: Path) -> None:
    """Generated key sets must stay decodable by the Swift `Catalog` (drift guard)."""
    (content / "metadata.yaml").write_text(
        """
collections:
  - id: legends
    title: L
    subtitle: s
    description: d
    artwork: art/c.jpg
    accentColor: "#3A7D44"
    seasons:
      - number: 1
        description: d
        artwork: art/c.jpg
        episodes:
          1: {description: d, artwork: art/c.jpg}
"""
    )
    (content / "art").mkdir()
    (content / "art/c.jpg").write_bytes(b"jpg")
    cat = build_catalog(content, version=1)
    swift = json.loads(SWIFT_FIXTURE.read_text())
    fields = _swift_fields()
    assert set(fields) >= {"Catalog", "StoryCollection", "Season", "Episode"}

    assert fields["Catalog"][1] <= set(cat) <= fields["Catalog"][0]
    for kind, struct in (
        ("collections", "StoryCollection"),
        ("seasons", "Season"),
        ("episodes", "Episode"),
    ):
        allowed, required = fields[struct]
        # The Swift fixture itself must satisfy the models, and so must we.
        for obj in swift[kind] + cat[kind]:
            assert required <= set(obj) <= allowed, (kind, set(obj) ^ allowed)
        # Fully populated metadata exercises every optional key the Swift model knows.
        emitted = set().union(*(o.keys() for o in cat[kind]))
        assert emitted >= allowed, (kind, allowed - emitted)
        assert all(v is not None for obj in cat[kind] for v in obj.values())
    assert type(cat["version"]) is int
    for kind, ints in (
        ("collections", ("order",)),
        ("seasons", ("number", "order", "sizeBytes")),
        ("episodes", ("number", "order", "sizeBytes")),
    ):
        for obj in cat[kind]:
            assert all(type(obj[k]) is int for k in ints), (kind, obj)
    for ep in cat["episodes"]:
        assert isinstance(ep["durationSec"], int | float)
        assert ep["format"] in {"m4a", "mp3"}


def test_sync_content(content: Path) -> None:
    cat = build_catalog(content, version=7)
    with mock_aws():
        s3 = boto3.client("s3")
        s3.create_bucket(Bucket=BUCKET)
        first = sync_content(content, BUCKET, s3)
        assert len(first) == 3
        assert first[-1] == "catalog.json"
        assert set(first[:-1]) == {e["audioPath"] for e in cat["episodes"]}
        assert sync_content(content, BUCKET, s3) == ["catalog.json"]

        ep = cat["episodes"][0]
        head = s3.head_object(Bucket=BUCKET, Key=ep["audioPath"])
        assert head["Metadata"]["sha256"] == ep["sha256"]
        assert head["ContentType"] == "audio/mp4"
        mp3 = s3.head_object(Bucket=BUCKET, Key=cat["episodes"][1]["audioPath"])
        assert mp3["ContentType"] == "audio/mpeg"
        head = s3.head_object(Bucket=BUCKET, Key="catalog.json")
        assert head["CacheControl"] == "max-age=60"  # matches the CDN catalog TTL
        assert head["ContentType"] == "application/json"

        # Changing one audio file re-uploads only it (plus the catalog).
        audio = content / "legends/season-01/6 Cookie KItten.mp3"
        audio.write_bytes(audio.read_bytes() + b"\0")
        assert sync_content(content, BUCKET, s3) == [
            "audio/legends/s1/06-cookie-kitten.mp3",
            "catalog.json",
        ]


def test_sync_uploads_artwork_and_invalidates(content: Path) -> None:
    (content / "metadata.yaml").write_text(
        'collections:\n  - id: legends\n    title: L\n    artwork: "art/legends art.png"\n'
        "    seasons:\n      - number: 1\n"
    )
    (content / "art").mkdir()
    (content / "art/legends art.png").write_bytes(b"png")
    with mock_aws():
        s3 = boto3.client("s3")
        s3.create_bucket(Bucket=BUCKET)
        calls: list[dict[str, Any]] = []

        class FakeCloudFront:
            def create_invalidation(self, **kw: Any) -> None:
                calls.append(kw)

        keys = sync_content(
            content, BUCKET, s3, cloudfront=FakeCloudFront(), distribution_id="EDIST"
        )
        assert "art/legends art.png" in keys and keys[-1] == "catalog.json"
        assert (
            s3.head_object(Bucket=BUCKET, Key="art/legends art.png")["ContentType"] == "image/png"
        )
        assert calls[0]["DistributionId"] == "EDIST"
        # First sync: nothing existed remotely, so only the catalog needs invalidating.
        assert calls[0]["InvalidationBatch"]["Paths"] == {"Quantity": 1, "Items": ["/catalog.json"]}

        # Replacing an existing object invalidates it (URL-encoded) plus the catalog.
        (content / "art/legends art.png").write_bytes(b"png2")
        sync_content(content, BUCKET, s3, cloudfront=FakeCloudFront(), distribution_id="EDIST")
        assert calls[1]["InvalidationBatch"]["Paths"] == {
            "Quantity": 2,
            "Items": ["/art/legends%20art.png", "/catalog.json"],
        }


def test_sync_builds_matching_catalog_from_current_media(content: Path) -> None:
    stale = build_catalog(content, version=1)
    (content / "catalog.json").write_text(json.dumps(stale))
    audio = content / "legends/season-01/6 Cookie KItten.mp3"
    audio.write_bytes(audio.read_bytes() + b"\0")
    with mock_aws():
        s3 = boto3.client("s3")
        s3.create_bucket(Bucket=BUCKET)
        sync_content(content, BUCKET, s3)
        body = json.loads(s3.get_object(Bucket=BUCKET, Key="catalog.json")["Body"].read())
        ep = next(e for e in body["episodes"] if e["number"] == 6)
        assert ep["sha256"] == hashlib.sha256(audio.read_bytes()).hexdigest()
        assert ep["sha256"] != stale["episodes"][1]["sha256"]
        assert (
            s3.head_object(Bucket=BUCKET, Key=ep["audioPath"])["Metadata"]["sha256"] == ep["sha256"]
        )
        assert json.loads((content / "catalog.json").read_text()) == body


def _meta(content: Path, text: str) -> None:
    (content / "metadata.yaml").write_text(text)


@pytest.mark.parametrize(
    ("art", "needle"),
    [
        ("../secret/s.png", "relative path under art/"),
        ("/etc/passwd.png", "relative path under art/"),
        ("art/../../x.png", "relative path under art/"),
        ("other/x.png", "relative path under art/"),
    ],
)
def test_artwork_path_traversal_rejected(content: Path, art: str, needle: str) -> None:
    (content.parent / "secret").mkdir()
    (content.parent / "secret/s.png").write_bytes(b"png")
    _meta(
        content,
        f"collections:\n  - id: legends\n    title: L\n    artwork: {art}\n"
        "    seasons:\n      - number: 1\n",
    )
    with pytest.raises(ContentError, match=needle):
        build_catalog(content, version=1)


def test_artwork_symlink_escape_rejected(content: Path) -> None:
    (content.parent / "secret.png").write_bytes(b"png")
    (content / "art").mkdir()
    (content / "art/link.png").symlink_to(content.parent / "secret.png")
    _meta(
        content,
        "collections:\n  - id: legends\n    title: L\n    artwork: art/link.png\n"
        "    seasons:\n      - number: 1\n",
    )
    with pytest.raises(ContentError, match="relative path under art/"):
        build_catalog(content, version=1)


@pytest.mark.parametrize("cid", ["A B/c", "../x", "Legends", "-a"])
def test_bad_collection_id_rejected(content: Path, cid: str) -> None:
    _meta(content, f'collections:\n  - id: "{cid}"\n    title: L\n')
    with pytest.raises(ContentError, match="id must match"):
        build_catalog(content, version=1)


def test_duplicate_collection_and_season_numbers(content: Path) -> None:
    _meta(
        content,
        """
collections:
  - id: legends
    title: L
    seasons:
      - number: 1
      - number: 1
  - id: legends
    title: Again
""",
    )
    with pytest.raises(ContentError) as exc:
        build_catalog(content, version=1)
    assert "duplicate season number 1" in str(exc.value)
    assert "duplicate collection id" in str(exc.value)


_ONE = "seasons: [{number: 1}]"
_C = "collections:\n  - {id: legends, title: L, "


@pytest.mark.parametrize(
    ("text", "match"),
    [
        ("collections: nope\n", "'collections' must be a list"),
        ("- just\n- a list\n", "'collections' must be a list"),
        ("collections:\n  - not-a-dict\n", "must be a mapping"),
        (_C + "seasons: [{title: x}]}\n", "positive integer 'number'"),
        (_C + "seasons: [{number: one}]}\n", "positive integer 'number'"),
        (_C + "seasons: [5]}\n", "positive integer 'number'"),
        (_C + "seasons: [{number: 1, episodes: {1: x}}]}\n", "must map a number to a mapping"),
        (_C + "seasons: [{number: 1, episodes: [1]}]}\n", "'episodes' must be a mapping"),
        (_C + "artwork: 5, " + _ONE + "}\n", "artwork must be a string"),
        (_C + "seasons: 5}\n", "'seasons' must be a list"),
        ("collections:\n  - {id: legends, title: [x], " + _ONE + "}\n", "title must be"),
        (_C + "subtitle: 3, " + _ONE + "}\n", "subtitle must be"),
        (_C + "description: 3, " + _ONE + "}\n", "description must be"),
        (_C + "accentColor: [1], " + _ONE + "}\n", "accentColor must be"),
        ("collections:\n  - {id: legends, title: '', " + _ONE + "}\n", "title must be"),
        ("collections:\n  - {id: legends, " + _ONE + "}\n", "title is required"),
        (_C + "seasons: [{number: 1, title: 4}]}\n", "title must be a string"),
        (_C + "seasons: [{number: 1, description: 4}]}\n", "description must be a string"),
        (_C + "seasons: [{number: 1, episodes: {1: {title: 5}}}]}\n", "title must be a string"),
        (
            _C + "seasons: [{number: 1, episodes: {1: {description: [a]}}}]}\n",
            "description must be a string",
        ),
    ],
)
def test_malformed_metadata_is_content_error(content: Path, text: str, match: str) -> None:
    _meta(content, text)
    with pytest.raises(ContentError, match=match):
        build_catalog(content, version=1)


def test_season_folder_name_without_zero_padding(content: Path) -> None:
    (content / "legends/season-01").rename(content / "legends/season-1")
    cat = build_catalog(content, version=1)
    assert len(cat["episodes"]) == 2


def test_both_season_folder_spellings_is_ambiguous(content: Path) -> None:
    shutil.copytree(content / "legends/season-01", content / "legends/season-1")
    with pytest.raises(ContentError, match="both season-1/ and season-01/"):
        build_catalog(content, version=1)


def test_sync_reuploads_and_invalidates_object_without_sha_metadata(content: Path) -> None:
    calls: list[dict[str, Any]] = []

    class FakeCloudFront:
        def create_invalidation(self, **kw: Any) -> None:
            calls.append(kw)

    ep = build_catalog(content, version=1)["episodes"][0]
    with mock_aws():
        s3 = boto3.client("s3")
        s3.create_bucket(Bucket=BUCKET)
        s3.put_object(Bucket=BUCKET, Key=ep["audioPath"], Body=b"unmanaged")
        keys = sync_content(
            content, BUCKET, s3, cloudfront=FakeCloudFront(), distribution_id="EDIST"
        )
        assert ep["audioPath"] in keys
        head = s3.head_object(Bucket=BUCKET, Key=ep["audioPath"])
        assert head["Metadata"]["sha256"] == ep["sha256"]
    assert f"/{ep['audioPath']}" in calls[0]["InvalidationBatch"]["Paths"]["Items"]


def _season_with_inserts(content: Path, episodes: str) -> None:
    """Season 1 holds files 1 and 6; copy them to 2 and 3, then declare `episodes` overrides."""
    season = content / "legends/season-01"
    shutil.copy(season / "6 Cookie KItten.mp3", season / "2 Second.mp3")
    shutil.copy(season / "6 Cookie KItten.mp3", season / "3 Third.mp3")
    (content / "metadata.yaml").write_text(
        f"""
collections:
  - id: legends
    title: L
    seasons:
      - number: 1
        episodes:
{episodes}
"""
    )


def test_after_places_an_episode_without_changing_ids_or_audio(content: Path) -> None:
    before = {e["id"]: e for e in build_catalog(content, version=1)["episodes"]}
    _season_with_inserts(content, "          3: {after: 1}\n          2: {after: 1}")
    eps = build_catalog(content, version=1)["episodes"]
    # Files 2 and 3 follow file 1 (in number order), then file 6.
    assert [e["id"] for e in eps] == [
        "legends-s1-e01",
        "legends-s1-e02",
        "legends-s1-e03",
        "legends-s1-e06",
    ]
    assert [(e["number"], e["order"]) for e in eps] == [(1, 1), (2, 2), (3, 3), (4, 4)]
    for ep in eps:
        if ep["id"] in before:
            assert ep["audioPath"] == before[ep["id"]]["audioPath"]
            assert ep["sha256"] == before[ep["id"]]["sha256"]


def test_after_zero_is_first_and_anchors_may_chain(content: Path) -> None:
    _season_with_inserts(content, "          2: {after: 0}\n          3: {after: 2}")
    eps = build_catalog(content, version=1)["episodes"]
    assert [e["id"][-3:] for e in eps] == ["e02", "e03", "e01", "e06"]


def test_seasons_without_after_keep_their_numbers(content: Path) -> None:
    _season_with_inserts(content, "          3: {description: d}")
    eps = build_catalog(content, version=1)["episodes"]
    assert [(e["number"], e["order"]) for e in eps] == [(1, 1), (2, 2), (3, 3), (6, 6)]


@pytest.mark.parametrize(
    ("episodes", "needle"),
    [
        ("          3: {after: 9}", "after 9"),
        ("          3: {after: 3}", "after itself"),
        ("          3: {after: x}", "after must be"),
        ("          2: {after: 3}\n          3: {after: 2}", "cycle"),
    ],
)
def test_bad_after_is_a_content_error(content: Path, episodes: str, needle: str) -> None:
    _season_with_inserts(content, episodes)
    with pytest.raises(ContentError, match=needle):
        build_catalog(content, version=1)


def _two_seasons(content: Path, order: str) -> None:
    season2 = content / "legends/season-02"
    season2.mkdir()
    shutil.copy(content / "legends/season-01/6 Cookie KItten.mp3", season2 / "1 Bonus.mp3")
    (content / "metadata.yaml").write_text(
        f"""
collections:
  - id: legends
    title: L
    seasons:
      - number: 1
        {order}
      - number: 2
"""
    )


def test_season_order_override_changes_sorting_but_not_ids(content: Path) -> None:
    _two_seasons(content, "order: 3")
    cat = build_catalog(content, version=1)
    assert [(s["id"], s["number"], s["order"]) for s in cat["seasons"]] == [
        ("legends-s1", 1, 3),
        ("legends-s2", 2, 2),
    ]
    assert {e["seasonId"] for e in cat["episodes"]} == {"legends-s1", "legends-s2"}


@pytest.mark.parametrize("order", ["order: 0", "order: x", "order: true", "order: 1.5"])
def test_bad_season_order_is_a_content_error(content: Path, order: str) -> None:
    _two_seasons(content, order)
    with pytest.raises(ContentError, match="order"):
        build_catalog(content, version=1)
