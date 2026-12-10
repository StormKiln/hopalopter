"""Tests for scripts/patreon-import.py, offline: fixture feeds, fake downloads, tiny audio.

The library is built in a temp dir from the backend's fixture audio; downloads are served by a
fake `fetch`. Nothing here touches the network, the real content or `~/.config`.
"""

import hashlib
import importlib.util
import shutil
import subprocess
import sys
import zlib
from datetime import UTC, datetime
from pathlib import Path
from xml.sax.saxutils import escape

import pytest
import yaml
from mwp.content import build_catalog, parse_filename

SPEC = importlib.util.spec_from_file_location(
    "patreon_import", Path(__file__).resolve().parents[1] / "patreon-import.py"
)
pi = importlib.util.module_from_spec(SPEC)
sys.modules["patreon_import"] = pi
SPEC.loader.exec_module(pi)

FIXTURES = Path(__file__).parent / "fixtures" / "patreon"
AUDIO = Path(__file__).resolve().parents[2] / "backend/tests/fixtures/content/legends/season-01"
M4A = next(AUDIO.glob("*.m4a")).read_bytes()
MP3 = next(AUDIO.glob("*.mp3")).read_bytes()
FEED_URLS = ["https://feeds.invalid/secret-one", "https://feeds.invalid/secret-two"]
LEGENDS = pi.COLLECTIONS["Legends of Magic Woods"]
QUESTIONS = pi.COLLECTIONS["Magic Woods Questions"]


@pytest.fixture(autouse=True)
def tiny_audio(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(pi, "MIN_AUDIO_BYTES", 1)


# --- builders -------------------------------------------------------------------------------


def item(
    chapter: int | None,
    title: str,
    season: int | None = None,
    bonus: bool = False,
    pub: str = "2026-01-01",
    text: str = "About it.",
    ctype: str = "audio/mpeg",
) -> "pi.Item":
    key = f"ch{chapter}" if chapter is not None else f"bonus-{pi.slug(title)}"
    return pi.Item(
        key=key,
        title=title,
        norm=pi.normalise(title),
        chapter=chapter,
        bonus=bonus,
        text=text,
        pub=datetime.fromisoformat(pub).replace(tzinfo=UTC),
        feed_season=season,
        audio_type=ctype,
        audio_len=1000,
    )


def make_content(root: Path, layout: dict[str, dict[int, list[str]]], **extra) -> Path:
    """`layout`: collection id -> season number -> titles (file numbers 1..n, `.m4a`)."""
    content = root / "content"
    colls = []
    for cid, seasons in layout.items():
        for season, titles in seasons.items():
            d = content / cid / f"season-{season:02d}"
            d.mkdir(parents=True)
            for n, title in enumerate(titles, start=1):
                (d / f"{n} {title}.m4a").write_bytes(M4A)
        colls.append(
            {
                "id": cid,
                "title": cid.title(),
                "seasons": [{"number": s, "title": f"Season {s} title"} for s in seasons],
            }
        )
    (content / "metadata.yaml").write_text(pi.dump_metadata({"collections": colls, **extra}))
    return content


def plan(content: Path, items: list, spec=LEGENDS, hashes=None, ovr=None, force=False):
    meta = yaml.safe_load((content / "metadata.yaml").read_text())
    feed = pi.Feed(next(k for k, v in pi.COLLECTIONS.items() if v is spec), None, items)
    return pi.plan_collection(spec, feed, content, meta, ovr or pi.Overrides(), hashes or {}, force)


def placed(p) -> list[tuple[str, int, int, int | None]]:
    return [(n.item.key, n.season, n.number, n.after) for n in p.new_stories]


def audio_bytes(ctype: str, channel: str, n: int) -> bytes:
    """Fixture audio; MP3s carry a per-item tail so a misplaced file shows up in a comparison."""
    return MP3 + f"\x00{pi.slug(channel)}/{n}".encode() if ctype == "audio/mpeg" else M4A


def feed_xml(channel: str, items: list[dict], image: str | None = "channel") -> str:
    rows = []
    for n, i in enumerate(items):
        ctype = i.get("type", "audio/mpeg")
        data = audio_bytes(ctype, channel, n)
        rows.append(
            f"<item><title>{escape(i['title'])}</title>"
            f"<description>{escape(i.get('desc', '<p>About it.</p>'))}</description>"
            f'<itunes:image href="https://img.invalid/{i["img"]}.jpg?token=secret"/>'
            f"<itunes:episodeType>{i.get('kind', 'full')}</itunes:episodeType>"
            + (f"<itunes:season>{i['season']}</itunes:season>" if "season" in i else "")
            + f'<enclosure url="https://media.invalid/{pi.slug(channel)}/{n}?token=secret" '
            f'length="{len(data)}" type="{ctype}"/>'
            f"<pubDate>{i.get('pub', 'Thu, 01 Jan 2026 10:00:00 GMT')}</pubDate></item>"
        )
    img = f'<itunes:image href="https://img.invalid/{image}.jpg?token=secret"/>' if image else ""
    return (
        '<rss xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel>'
        f"<title>{escape(channel)}</title>{img}{''.join(rows)}</channel></rss>"
    )


class Net:
    """Serves the feeds, images and audio; records every URL asked for."""

    def __init__(self) -> None:
        self.files: dict[str, bytes] = {}
        self.calls: list[str] = []

    def feed(self, url: str, channel: str, items: list[dict]) -> None:
        self.files[url] = feed_xml(channel, items).encode()
        for n, i in enumerate(items):
            data = audio_bytes(i.get("type", "audio/mpeg"), channel, n)
            self.files[f"https://media.invalid/{pi.slug(channel)}/{n}?token=secret"] = data
            self.files[f"https://img.invalid/{i['img']}.jpg?token=secret"] = (
                b"\xff\xd8\xff\xe0" + i["img"].encode()
            )
        self.files["https://img.invalid/channel.jpg?token=secret"] = b"\xff\xd8\xff\xe0channel"

    def __call__(self, url: str, dest: Path, max_bytes: int) -> None:
        self.calls.append(url)
        if url not in self.files:
            raise pi.PatreonError(f"download failed (curl exit 22): GET {url} returned 404")
        dest.write_bytes(self.files[url])

    def audio_calls(self) -> list[str]:
        return [u for u in self.calls if "media.invalid" in u]


def fake_convert(src: Path, dst: Path) -> None:
    shutil.copyfile(src, dst)


def snapshot(root: Path) -> dict[str, bytes]:
    return {
        str(p.relative_to(root)): p.read_bytes() for p in sorted(root.rglob("*")) if p.is_file()
    }


# --- text -----------------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("raw", "expected"),
    [
        ("The Pumpkin’s Tale!", "the pumpkins tale"),
        ("Garbagé & Co. — (Part II)", "garbage co part ii"),
        ("  Dark   Butterfly / The World ", "dark butterfly the world"),
        ('Kitty\'s "Gift"', "kittys gift"),
        ("N. S. E. W.", "n s e w"),
    ],
)
def test_normalise(raw: str, expected: str) -> None:
    assert pi.normalise(raw) == expected


def test_html_to_text_decodes_entities_collapses_space_keeps_paragraphs() -> None:
    markup = (
        "<html><p>A &amp; B&nbsp;  C,\n  d &#39;e&#39;</p><p>Second<br>line</p>"
        "<p> </p><p>Third <b>bold</b> <a href='https://x.invalid/'>link</a></p></html>"
    )
    assert pi.html_to_text(markup) == "A & B C, d 'e'\n\nSecond\nline\n\nThird bold link"
    assert pi.html_to_text("") == ""
    assert pi.html_to_text("<style>p{}</style><p>kept</p>") == "kept"


@pytest.mark.parametrize(
    ("title", "expected"),
    [
        ("Oh, Carrotcakes!", "Oh, Carrotcakes!"),
        ("Dark Butterfly / The World", "Dark Butterfly - The World"),
        ("Baker's Fortnight", "Baker’s Fortnight"),
        ('Kitty\'s "Gift"', "Kitty’s “Gift”"),
        ("Why: What? <Now>", "Why - What Now"),
        ("  .hidden  ", "hidden"),
        ("Questions #7", "Questions #7"),
    ],
)
def test_filename_title(title: str, expected: str) -> None:
    assert pi.filename_title(title) == expected


def test_filename_title_parses_back_and_matches_the_feed_title() -> None:
    for title in ["Dark Butterfly / The World", "Baker's Fortnight", 'Kitty\'s "Gift"']:
        name = f"12 {pi.filename_title(title)}.mp3"
        number, parsed = parse_filename(name)
        assert number == 12
        assert pi.normalise(parsed) == pi.normalise(title)


def test_redact_removes_known_and_unknown_urls() -> None:
    secret = "https://www.patreon.com/rss/abc?auth=hunter2"
    text = f"failed {secret} then https://c10.example/x.jpg?token-hash=zzz and ftp://h/p"
    out = pi.redact(text, (secret,))
    assert "hunter2" not in out and "token-hash" not in out and "example" not in out
    assert out.count("<url>") == 3


# --- feed -----------------------------------------------------------------------------------


def test_parse_trimmed_real_feed_fixture() -> None:
    feed = pi.parse_feed((FIXTURES / "legends-trimmed.xml").read_bytes())
    assert feed.channel == "Legends of Magic Woods"
    assert feed.image_url == "https://example.invalid/channel.jpg"
    by = {i.key: i for i in feed.items}
    assert set(by) == {"bonus-euricos-gift", "ch173", "ch172", "ch147", "ch19"}
    assert by["bonus-euricos-gift"].bonus and by["bonus-euricos-gift"].title == "Eurico's Gift"
    assert by["ch172"].chapter == 172 and by["ch172"].title == "Delirium, Come Forth"
    assert by["ch172"].feed_season == 11
    assert "/" in by["ch173"].title
    assert by["ch147"].text.startswith("Kay-Cee seeks")
    assert by["ch147"].audio_type in ("audio/mpeg", "audio/mp4") and by["ch147"].audio_len


def test_parse_feed_rejects_a_doctype() -> None:
    with pytest.raises(pi.PatreonError, match="DOCTYPE"):
        pi.parse_feed(
            b'<!DOCTYPE x [<!ENTITY a "b">]><rss><channel><title>t</title></channel></rss>'
        )


def test_parse_numbered_feed() -> None:
    xml = feed_xml(
        "Magic Woods Questions",
        [{"title": "Questions #12", "img": "a"}, {"title": "Questions #3", "img": "a"}],
    )
    feed = pi.parse_feed(xml.encode())
    assert [(i.key, i.chapter, i.title, i.bonus) for i in feed.items] == [
        ("ch12", 12, "Questions #12", False),
        ("ch3", 3, "Questions #3", False),
    ]


# --- matching -------------------------------------------------------------------------------


def test_exact_and_fuzzy_match_within_the_collection(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha", "Beta Beta Story", "Gamma"]}})
    items = [
        item(1, "Alpha"),
        item(2, "The Beta Beta Story"),
        item(3, "Gamma!"),
    ]
    p = plan(content, items)
    got = {m.item.key: (m.story.id, m.how) for m in p.matching.matches}
    assert got == {
        "ch1": ("legends-s1-e01", "exact"),
        "ch2": ("legends-s1-e02", "fuzzy"),
        "ch3": ("legends-s1-e03", "exact"),
    }
    assert not p.new_stories and not p.unmatched_lib and not p.ambiguous


def test_a_near_title_in_another_collection_is_not_a_match(tmp_path: Path) -> None:
    content = make_content(
        tmp_path,
        {
            "legends": {1: ["Alpha", "Bravo", "Charlie"]},
            "magic-woods": {1: ["The Dragon Tea Party"]},
        },
    )
    items = [item(1, "Alpha"), item(2, "Dragon Tea Party"), item(3, "Charlie")]
    p = plan(content, items)
    assert "ch2" not in p.matching.matched_keys()
    assert p.new_stories == []  # not imported blindly: legends-s1-e02 sits where ch2 belongs
    assert len(p.ambiguous) == 1 and "ch2" in p.ambiguous[0] and "legends-s1-e02" in p.ambiguous[0]
    p = plan(content, items, ovr=pi.Overrides(place={"ch2": (1, 1)}))
    assert [n.item.key for n in p.new_stories] == ["ch2"] and not p.ambiguous
    assert [s.id for s in p.unmatched_lib] == ["legends-s1-e02"]


def test_fuzzy_needs_the_library_position_between_the_neighbouring_chapters(
    tmp_path: Path,
) -> None:
    content = make_content(
        tmp_path, {"legends": {1: ["Alpha", "Bravo Tale", "Charlie", "Delta Story"]}}
    )
    # ch2 looks like "Delta Story" but sits between Alpha and Charlie, where only Bravo is.
    p = plan(content, [item(1, "Alpha"), item(2, "Delta Storey"), item(3, "Charlie")])
    assert "ch2" not in p.matching.matched_keys()
    assert any("ch2" in n and "legends-s1-e02" in n for n in p.notes)
    assert p.new_stories == [] and "legends-s1-e02" in p.ambiguous[0]
    p = plan(
        content,
        [item(1, "Alpha"), item(2, "Delta Storey"), item(3, "Charlie")],
        ovr=pi.Overrides(ignore={"ch2"}),
    )
    assert not p.ambiguous and not p.new_stories


def test_a_title_that_is_the_library_title_plus_words_is_a_fuzzy_match(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha", "Afterworld"]}})
    p = plan(content, [item(1, "Alpha"), item(2, "Afterworld (All Good Hearts Shall Be at Rest)")])
    assert [(m.item.key, m.how) for m in p.matching.matches if m.how == "fuzzy"] == [
        ("ch2", "fuzzy")
    ]


def test_two_items_resembling_one_story_are_ambiguous_until_overridden(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha", "The Wizards Tale", "Omega"]}})
    items = [
        item(1, "Alpha"),
        item(2, "The Wizards Tale (Part I)"),
        item(3, "The Wizards Tale (Part II)"),
        item(4, "Omega"),
    ]
    p = plan(content, items)
    assert len(p.ambiguous) == 1 and "ch2" in p.ambiguous[0] and "ch3" in p.ambiguous[0]
    assert p.new_stories == []  # ambiguous items are not planned as new

    ovr = pi.Overrides(match={"ch2": "legends-s1-e02"}, ignore={"ch3"})
    p = plan(content, items, ovr=ovr)
    assert not p.ambiguous and not p.new_stories
    assert ("ch2", "override") in [(m.item.key, m.how) for m in p.matching.matches]


def test_override_naming_an_unknown_episode_is_an_error(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha"]}})
    with pytest.raises(pi.PatreonError, match="names nothing known"):
        plan(content, [item(1, "Alpha")], ovr=pi.Overrides(match={"ch1": "legends-s9-e99"}))


def test_one_feed_item_can_cover_two_library_stories(tmp_path: Path) -> None:
    content = make_content(
        tmp_path,
        {"legends": {1: ["Alpha", "Disappearing Lake", "The Zabribulator", "Omega"]}},
    )
    items = [
        item(1, "Alpha"),
        item(2, "Disappearing Lake / The Zabribulator"),
        item(3, "Omega"),
    ]
    p = plan(content, items)
    assert sorted((m.story.id, m.how) for m in p.matching.matches if m.item.key == "ch2") == [
        ("legends-s1-e02", "split"),
        ("legends-s1-e03", "split"),
    ]
    assert not p.unmatched_lib and not p.new_stories


# --- placement ------------------------------------------------------------------------------


def test_a_gap_goes_after_its_neighbour_without_touching_existing_numbers(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha", "Beta", "Gamma"]}})
    items = [item(1, "Alpha", 1), item(2, "New One", 1), item(3, "Beta", 1), item(4, "Gamma", 1)]
    p = plan(content, items)
    assert placed(p) == [("ch2", 1, 4, 1)]  # file number 4, placed after file 1
    assert p.new_stories[0].filename == "4 New One.mp3"
    assert not p.new_seasons


def test_several_gap_stories_share_the_anchor_in_chapter_order(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha", "Beta"]}})
    items = [item(1, "Alpha"), item(2, "Two"), item(3, "Three"), item(4, "Beta")]
    assert placed(plan(content, items)) == [("ch2", 1, 3, 1), ("ch3", 1, 4, 1)]


def test_a_story_at_the_end_of_a_season_needs_no_anchor(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha", "Beta"], 2: ["Gamma", "Delta"]}})
    items = [
        item(1, "Alpha", 1),
        item(2, "Beta", 1),
        item(3, "Tail", 1),
        item(4, "Gamma", 2),
        item(5, "Delta", 2),
    ]
    assert placed(plan(content, items)) == [("ch3", 1, 3, None)]


def test_the_feed_season_decides_a_story_between_two_seasons(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha", "Beta"], 2: ["Gamma", "Delta"]}})
    base = [item(1, "Alpha", 1), item(2, "Beta", 1), item(4, "Gamma", 2), item(5, "Delta", 2)]
    in_one = plan(content, sorted([*base, item(3, "Boundary", 1)], key=lambda i: i.chapter))
    assert placed(in_one) == [("ch3", 1, 3, None)]
    in_two = plan(content, sorted([*base, item(3, "Boundary", 2)], key=lambda i: i.chapter))
    assert placed(in_two) == [("ch3", 2, 3, 0)]  # first in season 2
    unknown = plan(content, sorted([*base, item(3, "Boundary", None)], key=lambda i: i.chapter))
    assert unknown.ambiguous and "falls between" in unknown.ambiguous[0]
    place = pi.Overrides(place={"ch3": (2, 0)})
    assert placed(plan(content, [*base[:2], item(3, "Boundary"), *base[2:]], ovr=place)) == [
        ("ch3", 2, 3, 0)
    ]


def test_chapters_past_the_end_become_new_seasons_by_feed_season(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha"]}})
    items = [
        item(1, "Alpha", 1),
        item(2, "B", 2),
        item(3, "C", 2),
        item(4, "D", 3),
        item(5, "E", None),  # no season of its own: stays with the previous chapter
    ]
    p = plan(content, items)
    assert placed(p) == [
        ("ch2", 2, 1, None),
        ("ch3", 2, 2, None),
        ("ch4", 3, 1, None),
        ("ch5", 3, 2, None),
    ]
    assert p.new_seasons == {2: "Season 2", 3: "Season 3"}
    assert [n.new_season for n in p.new_stories] == [True] * 4


def test_chapters_past_the_end_without_feed_seasons_group_by_cover_image(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha"]}})
    items = [item(1, "Alpha"), item(2, "B"), item(3, "C"), item(4, "D"), item(5, "E")]
    hashes = {"ch1": "h0", "ch2": "h1", "ch3": "h1", "ch4": "h2", "ch5": "h2"}
    p = plan(content, items, hashes=hashes)
    assert [(n.item.key, n.season, n.number) for n in p.new_stories] == [
        ("ch2", 2, 1),
        ("ch3", 2, 2),
        ("ch4", 3, 1),
        ("ch5", 3, 2),
    ]


def test_new_chapters_in_the_feed_season_of_the_last_season_extend_it(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha"], 2: ["Beta", "Gamma"]}})
    items = [item(1, "Alpha", 1), item(2, "Beta", 2), item(3, "Gamma", 2), item(4, "More", 2)]
    p = plan(content, items)
    assert placed(p) == [("ch4", 2, 3, None)] and not p.new_seasons


def test_bonus_stories_go_to_a_last_season_in_publication_order(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha"], 2: ["Beta"]}})
    items = [
        item(1, "Alpha", 1),
        item(2, "Beta", 2),
        item(None, "Later", bonus=True, pub="2026-03-01"),
        item(None, "Earlier", bonus=True, pub="2026-02-01"),
    ]
    p = plan(content, items)
    assert p.new_seasons == {3: "Bonus Stories"}
    assert placed(p) == [("bonus-earlier", 3, 1, None), ("bonus-later", 3, 2, None)]


def test_new_bonus_stories_slot_into_an_existing_bonus_season_by_date(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha"], 2: ["Mid", "Late"]}})
    meta = yaml.safe_load((content / "metadata.yaml").read_text())
    meta["collections"][0]["seasons"][1]["title"] = "Bonus Stories"
    (content / "metadata.yaml").write_text(pi.dump_metadata(meta))
    items = [
        item(1, "Alpha", 1),
        item(None, "Mid", bonus=True, pub="2026-02-01"),
        item(None, "Late", bonus=True, pub="2026-04-01"),
        item(None, "Early", bonus=True, pub="2026-01-01"),
        item(None, "Between", bonus=True, pub="2026-03-01"),
    ]
    p = plan(content, items)
    assert not p.new_seasons
    assert placed(p) == [("bonus-early", 2, 3, 0), ("bonus-between", 2, 4, 1)]


def test_a_new_collection_numbers_its_single_season_by_title(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha"]}})
    items = [item(2, "Questions #2"), item(1, "Questions #1")]
    p = plan(content, items, spec=QUESTIONS)
    assert p.create_collection
    assert p.new_seasons == {1: "Questions"}
    assert placed(p) == [("ch1", 1, 1, None), ("ch2", 1, 2, None)]
    assert [n.filename for n in p.new_stories] == ["1 Questions #1.mp3", "2 Questions #2.mp3"]

    meta = yaml.safe_load((content / "metadata.yaml").read_text())
    pi.apply_to_meta(meta, [p])
    assert [c["id"] for c in meta["collections"]] == ["legends", "questions"]  # after the others
    q = meta["collections"][1]
    assert (q["title"], q["subtitle"]) == ("Magic Woods Questions", "Author Q&A")
    assert q["seasons"] == [
        {
            "number": 1,
            "title": "Questions",
            "episodes": {1: {"description": "About it."}, 2: {"description": "About it."}},
        }
    ]


# --- descriptions and artwork ---------------------------------------------------------------


def test_descriptions_never_replace_hand_written_ones_without_force(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha", "Beta", "Gamma", "Delta"]}})
    meta = yaml.safe_load((content / "metadata.yaml").read_text())
    meta["collections"][0]["seasons"][0]["episodes"] = {
        1: {"description": "Mine."},
        2: {"description": "Same."},
        3: {"description": "  "},
    }
    (content / "metadata.yaml").write_text(pi.dump_metadata(meta))
    items = [
        item(1, "Alpha", text="Theirs."),
        item(2, "Beta", text="Same."),
        item(3, "Gamma", text="Filled."),
        item(4, "Delta", text="Added."),
    ]
    acts = {d.number: d.action for d in plan(content, items).descs}
    assert acts == {1: "keep", 2: "same", 3: "add", 4: "add"}
    forced = {d.number: d.action for d in plan(content, items, force=True).descs}
    assert forced == {1: "replace", 2: "same", 3: "add", 4: "add"}

    p = plan(content, items)
    pi.apply_to_meta(meta, [p])
    eps = meta["collections"][0]["seasons"][0]["episodes"]
    assert [eps[n]["description"] for n in (1, 2, 3, 4)] == ["Mine.", "Same.", "Filled.", "Added."]


def test_season_image_is_the_most_common_and_odd_ones_get_their_own(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["A", "B", "C", "D"], 2: ["E"]}})
    items = [item(n, t) for n, t in enumerate(["A", "B", "C", "D", "E"], start=1)]
    hashes = {"ch1": "x", "ch2": "y", "ch3": "y", "ch4": "z", "ch5": "q"}
    p = plan(content, items, hashes=hashes)
    assert {s: (a.path, a.key) for s, a in p.season_art.items()} == {
        1: ("art/legends/s01.jpg", "ch2"),
        2: ("art/legends/s02.jpg", "ch5"),
    }
    assert {k: (a.path, a.key) for k, a in p.episode_art.items()} == {
        (1, 1): ("art/legends/s01-e01.jpg", "ch1"),
        (1, 4): ("art/legends/s01-e04.jpg", "ch4"),
    }
    assert p.season_counts == {1: (4, 2), 2: (1, 0)}


def test_a_season_whose_stories_share_one_image_has_no_story_images(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["A", "B"]}})
    p = plan(content, [item(1, "A"), item(2, "B")], hashes={"ch1": "x", "ch2": "x"})
    assert list(p.season_art) == [1] and p.episode_art == {}


def test_existing_artwork_is_kept_unless_forced(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["A"]}})
    meta = yaml.safe_load((content / "metadata.yaml").read_text())
    meta["collections"][0]["artwork"] = "art/mine.jpg"
    meta["collections"][0]["seasons"][0]["artwork"] = "art/mine-s1.jpg"
    (content / "metadata.yaml").write_text(pi.dump_metadata(meta))
    hashes = {"ch1": "x", "channel": "c"}
    kept = plan(content, [item(1, "A")], hashes=hashes)
    assert kept.season_art[1].action == "keep" and kept.collection_art.action == "keep"
    forced = plan(content, [item(1, "A")], hashes=hashes, force=True)
    assert forced.season_art[1].action == "write" and forced.collection_art.action == "write"


# --- metadata file --------------------------------------------------------------------------


def test_metadata_round_trips_in_the_existing_style(tmp_path: Path) -> None:
    text = (
        "collections:\n"
        "  - id: legends\n"
        '    title: "Legends of Magic Woods"\n'
        "    seasons:\n"
        "      - number: 1\n"
        '        title: "Adventures of Aira"\n'
        "        episodes:\n"
        "          3:\n"
        "            description: |-\n"
        "              One.\n"
        "\n"
        "              Two.\n"
    )
    assert pi.dump_metadata(yaml.safe_load(text)) == text


def test_has_comments_ignores_hashes_inside_text_and_block_scalars() -> None:
    assert pi.has_comments("a: 1  # note\n")
    assert pi.has_comments("# top\na: 1\n")
    assert not pi.has_comments('title: "Questions #1"\n')
    assert not pi.has_comments("d: |-\n  line\n  # not a comment\n  more #1\nnext: 1\n")
    assert pi.has_comments("d: |-\n  line\nnext: 1 # yes\n")


# --- end to end -----------------------------------------------------------------------------

LEGENDS_ITEMS = [
    {"title": "Chapter 1: Alpha", "img": "s1", "season": 1},
    {"title": "Chapter 2: Beta", "img": "s1", "season": 1},
    {
        "title": "Chapter 3: A Gap Story",
        "img": "s1b",
        "season": 1,
        "desc": "<p>Gap &amp; more.</p>",
    },
    {"title": "Chapter 4: Gamma", "img": "s1", "season": 1},
    {"title": "Chapter 5: Delta", "img": "s2", "season": 2},
    {"title": "Chapter 6: Newer", "img": "s3", "season": 3, "type": "audio/mp4"},
    {"title": "Chapter 7: Newest", "img": "s3", "season": 3},
    {
        "title": "Bonus Story: Extra",
        "img": "bonus",
        "kind": "bonus",
        "pub": "Fri, 02 Jan 2026 10:00:00 GMT",
    },
]
QUESTION_ITEMS = [
    {"title": "Questions #2", "img": "q", "pub": "Fri, 02 Jan 2026 10:00:00 GMT"},
    {"title": "Questions #1", "img": "q2", "pub": "Thu, 01 Jan 2026 10:00:00 GMT"},
]


class World:
    def __init__(self, tmp: Path, legends_items: list[dict] = LEGENDS_ITEMS) -> None:
        self.content = make_content(tmp, {"legends": {1: ["Alpha", "Beta", "Gamma"], 2: ["Delta"]}})
        self.cache = tmp / "cache"
        self.net = Net()
        self.net.feed(FEED_URLS[0], "Legends of Magic Woods", legends_items)
        self.net.feed(FEED_URLS[1], "Magic Woods Questions", QUESTION_ITEMS)
        self.feeds = tmp / "feeds.url"
        self.feeds.write_text("\n".join(FEED_URLS) + "\n")

    def run(self, *extra: str) -> int:
        args = [str(self.content), "--feeds", str(self.feeds), "--cache-dir", str(self.cache)]
        return pi.run([*args, *extra], fetch=self.net, convert=fake_convert)


@pytest.fixture
def world(tmp_path: Path) -> World:
    return World(tmp_path)


def test_dry_run_writes_nothing_under_content_and_downloads_no_audio(world: World, capsys) -> None:
    before = snapshot(world.content)
    assert world.run() == 0
    assert snapshot(world.content) == before
    assert world.net.audio_calls() == []
    out = capsys.readouterr().out
    assert "DRY RUN" in out and "new stories: 6 in 3 new season(s)" in out
    assert "secret" not in out and "https://" not in out


def test_apply_adds_stories_descriptions_and_art_and_keeps_every_id(world: World) -> None:
    before = build_catalog(world.content, version=1)
    assert world.run("--apply") == 0
    after = build_catalog(world.content, version=1)

    old = {e["id"]: e for e in before["episodes"]}
    new = {e["id"]: e for e in after["episodes"]}
    assert set(old) < set(new)
    for eid, e in old.items():
        assert new[eid]["audioPath"] == e["audioPath"]
        assert new[eid]["sha256"] == e["sha256"]
        assert new[eid]["seasonId"] == e["seasonId"]
    assert {s["id"] for s in before["seasons"]} < {s["id"] for s in after["seasons"]}
    assert {c["id"] for c in before["collections"]} < {c["id"] for c in after["collections"]}

    ids = [e["id"] for e in after["episodes"]]
    # The gap story is file 4 of season 1, placed after file 2 (chapter 2, "Beta").
    assert ids[:5] == [
        "legends-s1-e01",
        "legends-s1-e02",
        "legends-s1-e04",
        "legends-s1-e03",
        "legends-s2-e01",
    ]
    gap = new["legends-s1-e04"]
    assert gap["title"] == "A Gap Story" and gap["description"] == "Gap & more."
    assert (gap["number"], gap["order"]) == (3, 3)  # position in the season
    assert gap["artwork"] == "art/legends/s01-e04.jpg"
    # Newer chapters form season 3; the bonus story gets its own last season.
    assert [(s["id"], s["title"]) for s in after["seasons"] if s["collectionId"] == "legends"] == [
        ("legends-s1", "Season 1 title"),
        ("legends-s2", "Season 2 title"),
        ("legends-s3", "Season 3"),
        ("legends-s4", "Bonus Stories"),
    ]
    assert new["legends-s3-e01"]["format"] == "m4a" and new["legends-s3-e02"]["format"] == "mp3"
    assert new["legends-s4-e01"]["title"] == "Extra"
    seasons = {s["id"]: s for s in after["seasons"]}
    assert seasons["legends-s1"]["artwork"] == "art/legends/s01.jpg"
    # The new collection comes last, with its channel image, in number order.
    q = [c for c in after["collections"] if c["id"] == "questions"][0]
    assert (
        q["order"] == len(after["collections"]) and q["artwork"] == "art/questions/collection.jpg"
    )
    assert [e["title"] for e in after["episodes"] if e["id"].startswith("questions")] == [
        "Questions #1",
        "Questions #2",
    ]
    assert not (world.content / pi.STAGING).exists()


def test_second_apply_changes_nothing_and_downloads_nothing(world: World) -> None:
    assert world.run("--apply") == 0
    before = snapshot(world.content)
    world.net.calls.clear()
    assert world.run("--apply") == 0
    assert snapshot(world.content) == before
    assert set(world.net.calls) == set(FEED_URLS)  # only the feeds themselves


def test_a_bad_download_stops_before_anything_is_written(world: World) -> None:
    world.net.files["https://media.invalid/legends-of-magic-woods/5?token=secret"] = (
        b"<html>" + b"x" * (len(M4A) - 6)  # the right size, the wrong type
    )
    before = snapshot(world.content)
    with pytest.raises(pi.PatreonError, match="not an MP3 or M4A"):
        world.run("--apply")
    after = snapshot(world.content)
    assert {k: v for k, v in after.items() if not k.startswith(pi.STAGING)} == before


def test_ambiguity_exits_non_zero_and_writes_nothing(world: World, tmp_path: Path) -> None:
    d = world.content / "legends/season-02"
    (d / "2 The Wizards Tale.m4a").write_bytes(M4A)
    items = LEGENDS_ITEMS + [
        {"title": "Chapter 8: The Wizards Tale (Part I)", "img": "s3"},
        {"title": "Chapter 9: The Wizards Tale (Part II)", "img": "s3"},
    ]
    world.net.feed(FEED_URLS[0], "Legends of Magic Woods", items)
    before = snapshot(world.content)
    assert world.run("--apply") == 1
    assert snapshot(world.content) == before


def test_main_prints_errors_without_any_url(world: World, capsys, monkeypatch) -> None:
    del world.net.files[FEED_URLS[1]]
    run = pi.run
    monkeypatch.setattr(pi, "run", lambda argv: run(argv, fetch=world.net, convert=fake_convert))
    code = pi.main(
        [str(world.content), "--feeds", str(world.feeds), "--cache-dir", str(world.cache)]
    )
    err = capsys.readouterr().err
    assert code == 2 and err.startswith("error: feed 2:")
    assert "feeds.invalid" not in err and "secret" not in err


def test_a_failed_fetch_is_reported_without_its_url(world: World) -> None:
    del world.net.files[FEED_URLS[1]]
    with pytest.raises(pi.PatreonError) as exc:
        world.run()
    assert "<url>" in str(exc.value)
    assert "secret" not in str(exc.value) and "feeds.invalid" not in str(exc.value)


def test_unknown_channel_is_an_error(world: World) -> None:
    world.net.files[FEED_URLS[1]] = feed_xml("Some Other Show", QUESTION_ITEMS).encode()
    with pytest.raises(pi.PatreonError, match="no collection"):
        world.run()


def test_metadata_with_comments_is_refused(world: World) -> None:
    meta = world.content / "metadata.yaml"
    meta.write_text("# keep me\n" + meta.read_text())
    before = snapshot(world.content)
    with pytest.raises(pi.PatreonError, match="comments"):
        world.run("--apply")
    assert snapshot(world.content) == before


def test_overrides_file_is_read_from_the_content_dir(world: World) -> None:
    (world.content / "patreon-overrides.yaml").write_text(
        "legends:\n  ignore: [ch6, ch7]\n  place:\n    ch3: {season: 2, after: 0}\n"
    )
    assert world.run("--apply") == 0
    cat = build_catalog(world.content, version=1)
    ids = [e["id"] for e in cat["episodes"] if e["id"].startswith("legends")]
    assert ids[:5] == [
        "legends-s1-e01",
        "legends-s1-e02",
        "legends-s1-e03",
        "legends-s2-e02",
        "legends-s2-e01",
    ]
    assert [i for i in ids if i.startswith("legends-s3")] == ["legends-s3-e01"]  # only the bonus


# --- downloads ------------------------------------------------------------------------------


def test_sniffing_by_magic_bytes(tmp_path: Path) -> None:
    for name, data, fn, expect in [
        ("a.jpg", b"\xff\xd8\xff\xe0xx", pi.sniff_image, "jpeg"),
        ("a.png", b"\x89PNG\r\n\x1a\nxx", pi.sniff_image, "png"),
        ("a.m4a", M4A, pi.sniff_audio, "m4a"),
        ("a.mp3", MP3, pi.sniff_audio, "mp3"),
    ]:
        f = tmp_path / name
        f.write_bytes(data)
        assert fn(f) == expect
    bad = tmp_path / "bad"
    bad.write_bytes(b"<!doctype html><html>")
    for fn in (pi.sniff_image, pi.sniff_audio):
        with pytest.raises(pi.PatreonError):
            fn(bad)


def test_check_audio_rejects_wrong_size_and_unreadable_audio(tmp_path: Path) -> None:
    ok = tmp_path / "ok.mp3"
    ok.write_bytes(MP3)
    assert pi.check_audio(ok, len(MP3)) == "mp3"
    with pytest.raises(pi.PatreonError, match="does not match"):
        pi.check_audio(ok, len(MP3) * 3)
    junk = tmp_path / "junk.mp3"
    junk.write_bytes(b"ID3" + b"\x00" * 200)
    with pytest.raises(pi.PatreonError, match="unreadable|duration"):
        pi.check_audio(junk, None)


def test_curl_fetch_hides_the_url_from_argv_and_errors(tmp_path: Path, monkeypatch) -> None:
    seen: dict = {}

    def fake_run(cmd, input, capture_output, text):
        seen.update(cmd=cmd, input=input)
        return subprocess.CompletedProcess(
            cmd, 22, "", "curl: (22) The requested URL returned error: 403 https://h.invalid/x?t=s"
        )

    monkeypatch.setattr(pi.subprocess, "run", fake_run)
    with pytest.raises(pi.PatreonError) as exc:
        pi.curl_fetch("https://h.invalid/x?t=s", tmp_path / "out", 10)
    assert "h.invalid" not in " ".join(seen["cmd"]) and "h.invalid" in seen["input"]
    assert "h.invalid" not in str(exc.value) and "403" in str(exc.value)
    assert pi.USER_AGENT in seen["cmd"] and "--fail" in seen["cmd"] and "--location" in seen["cmd"]


@pytest.mark.skipif(shutil.which("sips") is None, reason="sips is macOS only")
def test_sips_downscales_and_reencodes_as_jpeg(tmp_path: Path) -> None:
    w, h = 2000, 1500
    raw = b"".join(
        b"\x00" + bytes((x * 7 + y * 3) % 256 for x in range(w) for _ in range(3)) for y in range(h)
    )
    png = b"\x89PNG\r\n\x1a\n"
    for kind, body in (
        (b"IHDR", w.to_bytes(4, "big") + h.to_bytes(4, "big") + b"\x08\x02\x00\x00\x00"),
        (b"IDAT", zlib.compress(raw)),
        (b"IEND", b""),
    ):
        png += (
            len(body).to_bytes(4, "big") + kind + body + zlib.crc32(kind + body).to_bytes(4, "big")
        )
    src, dst = tmp_path / "in.png", tmp_path / "out.jpg"
    src.write_bytes(png)
    pi.sips_convert(src, dst)
    assert pi.sniff_image(dst) == "jpeg" and dst.stat().st_size < 1_000_000
    info = subprocess.run(["sips", "-g", "pixelWidth", dst], capture_output=True, text=True).stdout
    assert int(info.split("pixelWidth:")[1]) == 1400


@pytest.mark.parametrize(
    "url",
    [
        "https://h.invalid/a\noutput = /tmp/pwned",
        "https://h.invalid/a\r\nurl = https://evil.invalid/",
        "https://h.invalid/a b",
        "https://h.invalid/a\x00b",
        "https://h.invalid/a\x7fb",
        "https://h.invalid/a\tb",
        "http://h.invalid/a",
        "ftp://h.invalid/a",
        "file:///etc/passwd",
        "https:///nohost",
        "//h.invalid/a",
        "",
    ],
)
def test_curl_fetch_refuses_injection_and_non_https_urls(
    url: str, tmp_path: Path, monkeypatch
) -> None:
    def no_curl(*args, **kwargs):
        raise AssertionError("curl must not run for a refused URL")

    monkeypatch.setattr(pi.subprocess, "run", no_curl)
    with pytest.raises(pi.PatreonError, match="refusing") as exc:
        pi.curl_fetch(url, tmp_path / "out", 10)
    assert "h.invalid" not in str(exc.value) and "pwned" not in str(exc.value)
    assert not (tmp_path / "out").exists()


def test_safe_url_percent_encodes_what_would_break_the_config_line() -> None:
    assert pi.safe_url("https://h.invalid/p?a=1&b=%20") == "https://h.invalid/p?a=1&b=%20"
    assert pi.safe_url('https://h.invalid/a"b\\c') == "https://h.invalid/a%22b%5Cc"
    assert pi.safe_url("https://h.invalid/café") == "https://h.invalid/caf%C3%A9"


# --- re-runs and later imports (review findings) -------------------------------------------

MP3_ITEMS = [
    {"title": "Chapter 1: Alpha", "img": "s1", "season": 1},
    {"title": "Chapter 2: Beta", "img": "s1", "season": 1},
    {"title": "Chapter 3: A Gap Story", "img": "s1", "season": 1},
    {"title": "Chapter 4: Gamma", "img": "s1", "season": 1},
    {"title": "Chapter 5: Delta", "img": "s2", "season": 2},
    {"title": "Chapter 6: Newer", "img": "s3", "season": 3},
    {"title": "Chapter 7: Newest", "img": "s3", "season": 3},
]


def audio_of(content: Path, rel: str) -> bytes:
    return (content / rel).read_bytes()


def test_a_failed_apply_then_a_changed_plan_never_puts_audio_under_the_wrong_story(
    tmp_path: Path, monkeypatch
) -> None:
    w = World(tmp_path, MP3_ITEMS)
    original_meta = (w.content / "metadata.yaml").read_bytes()
    before = build_catalog(w.content, version=1)
    real_replace = pi.os.replace

    def failing_replace(src, dst, *a, **k):
        if "season-03" in str(dst):  # the move of the first story of the new season
            raise OSError("disk full")
        return real_replace(src, dst, *a, **k)

    monkeypatch.setattr(pi.os, "replace", failing_replace)
    with pytest.raises(pi.PatreonError, match="disk full"):
        w.run("--apply")
    monkeypatch.setattr(pi.os, "replace", real_replace)
    # Everything is back as it was (moves undone, metadata untouched), so the catalog builds;
    # the audio already downloaded stays staged, named for its item.
    assert (w.content / "metadata.yaml").read_bytes() == original_meta
    assert not (w.content / "legends/season-01/4 A Gap Story.mp3").exists()
    assert not (w.content / "legends/season-03").exists()
    url = "https://media.invalid/legends-of-magic-woods/{}?token=secret"
    for n in (2, 5, 6):  # the gap story, "Newer", "Newest"
        name = pi.stage_name("legends", f"ch{n + 1}", url.format(n))
        assert (w.content / pi.STAGING / name).is_file()
    build_catalog(w.content, version=1)
    w.net.calls.clear()

    # The plan changes: "Newer" is now ignored, so "Newest" becomes number 1 of season 3.
    (w.content / "patreon-overrides.yaml").write_text("legends:\n  ignore: [ch6]\n")
    assert w.run("--apply") == 0
    after = build_catalog(w.content, version=1)
    by_id = {e["id"]: e for e in after["episodes"]}
    assert by_id["legends-s3-e01"]["title"] == "Newest"
    assert by_id["legends-s3-e01"]["sha256"] == (
        hashlib.sha256(w.net.files[url.format(6)]).hexdigest()
    )
    assert "legends-s3-e02" not in by_id
    # Audio staged by the failed run is reused by item: nothing is fetched again.
    assert w.net.audio_calls() == []
    # The gap story keeps its place.
    assert [e["id"] for e in after["episodes"]][:4] == [
        "legends-s1-e01",
        "legends-s1-e02",
        "legends-s1-e04",
        "legends-s1-e03",
    ]
    assert {e["id"] for e in before["episodes"]} <= set(by_id)
    assert not (w.content / pi.STAGING).exists()


def test_staged_audio_is_keyed_by_item_not_by_number(tmp_path: Path) -> None:
    a = pi.stage_name("legends", "ch6", "https://x.invalid/a/1?token=1")
    assert a == pi.stage_name("legends", "ch6", "https://x.invalid/a/1?token=2")  # token rotates
    assert a != pi.stage_name("legends", "ch7", "https://x.invalid/a/1")
    assert a != pi.stage_name("magic-woods", "ch6", "https://x.invalid/a/1")
    assert a != pi.stage_name("legends", "ch6", "https://x.invalid/a/2")


def test_metadata_entries_for_numbers_without_a_file_are_dropped_on_apply(world: World) -> None:
    meta = yaml.safe_load((world.content / "metadata.yaml").read_text())
    meta["collections"][0]["seasons"][0]["episodes"] = {9: {"after": 1, "description": "stale"}}
    (world.content / "metadata.yaml").write_text(pi.dump_metadata(meta))
    assert world.run("--apply") == 0
    eps = yaml.safe_load((world.content / "metadata.yaml").read_text())["collections"][0][
        "seasons"
    ][0]["episodes"]
    assert 9 not in eps
    build_catalog(world.content, version=1)


def test_bonus_season_is_kept_last_by_an_order_override(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha"], 2: ["Extra"]}})
    meta = yaml.safe_load((content / "metadata.yaml").read_text())
    meta["collections"][0]["seasons"][1]["title"] = "Bonus Stories"
    (content / "metadata.yaml").write_text(pi.dump_metadata(meta))
    items = [item(1, "Alpha", 1), item(None, "Extra", bonus=True), item(2, "Next", 2)]
    p = plan(content, items)
    assert p.new_seasons == {3: "Season 3"}  # existing ids never move
    assert p.season_orders == {2: 4}  # but Bonus sorts after every chapter season
    pi.apply_to_meta(meta, [p])
    assert [s.get("order") for s in meta["collections"][0]["seasons"]] == [None, 4, None]
    # Stable: once recorded, a re-run plans nothing new.
    again = plan(content, [item(1, "Alpha", 1), item(None, "Extra", bonus=True)])
    assert again.season_orders == {}


def test_a_bonus_season_already_last_needs_no_order(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha"], 2: ["Extra"]}})
    meta = yaml.safe_load((content / "metadata.yaml").read_text())
    meta["collections"][0]["seasons"][1]["title"] = "Bonus Stories"
    (content / "metadata.yaml").write_text(pi.dump_metadata(meta))
    p = plan(content, [item(1, "Alpha", 1), item(None, "Extra", bonus=True)])
    assert p.season_orders == {} and not p.new_stories


def test_episode_art_is_relative_to_the_season_art_already_in_use(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["A", "B"]}})
    meta = yaml.safe_load((content / "metadata.yaml").read_text())
    meta["collections"][0]["seasons"][0]["artwork"] = "art/legends/s01.jpg"
    (content / "metadata.yaml").write_text(pi.dump_metadata(meta))
    items = [item(n, t, 1) for n, t in enumerate(["A", "B", "C", "D", "E"], start=1)]
    hashes = {"ch1": "x", "ch2": "x", "ch3": "y", "ch4": "y", "ch5": "y"}
    p = plan(content, items, hashes=hashes)
    # "y" is now the most common image, but the season art (and A, B) is "x".
    assert p.season_art[1].action == "keep"
    assert sorted(p.episode_art) == [(1, 3), (1, 4), (1, 5)]


def test_a_new_story_beside_an_unmatched_library_story_is_ambiguous(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha", "Bravo", "Charlie"]}})
    mid = [item(1, "Alpha"), item(2, "Qqq Different"), item(3, "Charlie")]
    p = plan(content, mid)
    assert p.new_stories == [] and "legends-s1-e02" in p.ambiguous[0] and "ch2" in p.ambiguous[0]
    assert not plan(content, mid, ovr=pi.Overrides(ignore={"ch2"})).ambiguous


def test_the_trailing_window_counts_too(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["Alpha", "Bravo"]}})
    tail = [item(1, "Alpha", 1), item(2, "Qqq Newer", 1)]
    p = plan(content, tail)
    assert p.new_stories == [] and "legends-s1-e02" in p.ambiguous[0]
    matched = plan(content, tail, ovr=pi.Overrides(match={"ch2": "legends-s1-e02"}))
    assert not matched.ambiguous and not matched.new_stories


def test_a_new_story_goes_after_every_lower_chapter_despite_an_old_inversion(
    tmp_path: Path,
) -> None:
    # Files: A=ch10, B=ch51, C=ch50 (an inversion in the original files), D=ch60.
    content = make_content(tmp_path, {"legends": {1: ["A", "B", "C", "D"]}})
    items = [item(10, "A"), item(51, "B"), item(50, "C"), item(52, "X New"), item(60, "D")]
    p = plan(content, items)
    assert not p.ambiguous
    assert placed(p) == [("ch52", 1, 5, 3)]  # after C (the last story below ch52), not after B


def test_a_placement_that_breaks_chapter_order_is_flagged(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["A", "B", "C"]}})
    items = [item(1, "A"), item(2, "X New"), item(3, "B"), item(4, "C")]
    p = plan(content, items, ovr=pi.Overrides(place={"ch2": (1, 3)}))  # after C: ch2 after ch4
    assert p.ambiguous and "chapter order" in p.ambiguous[0]
    assert not plan(content, items).ambiguous


def test_place_after_must_be_zero_or_an_existing_or_planned_number(tmp_path: Path) -> None:
    content = make_content(tmp_path, {"legends": {1: ["A"]}})
    items = [item(1, "A"), item(2, "B"), item(3, "C")]
    bad = plan(content, items, ovr=pi.Overrides(place={"ch2": (1, 99)}))
    assert any("after 99" in a for a in bad.ambiguous) and "ch2" not in [
        n.item.key for n in bad.new_stories
    ]
    nope = plan(content, items, ovr=pi.Overrides(place={"ch2": (2, 5)}))  # new season, no such #5
    assert any("after 5" in a for a in nope.ambiguous)
    chain = plan(
        content, items, ovr=pi.Overrides(place={"ch2": (2, None), "ch3": (2, 1)})
    )  # after the story planned as #1
    assert not chain.ambiguous
    assert placed(chain) == [("ch2", 2, 1, None), ("ch3", 2, 2, 1)]
    first = plan(content, items, ovr=pi.Overrides(place={"ch2": (2, 0)}))
    assert not first.ambiguous


def test_curl_gets_globoff(tmp_path: Path, monkeypatch) -> None:
    seen = {}

    def fake_run(cmd, **kw):
        seen["cmd"] = cmd
        return subprocess.CompletedProcess(cmd, 0, "", "")

    monkeypatch.setattr(pi.subprocess, "run", fake_run)
    pi.curl_fetch("https://h.invalid/a[1]{2}", tmp_path / "o", 10)
    assert "--globoff" in seen["cmd"]


def test_filenames_are_cut_by_utf8_bytes() -> None:
    t = pi.filename_title("é" * 300)
    assert len(t.encode()) <= 200 and t == "é" * (len(t)) and len(t) == 100
    t = pi.filename_title("日本語" * 100)
    assert len(t.encode()) <= 200
    t.encode().decode()  # still valid UTF-8


def test_episode_type_decides_bonus_and_a_bool_is_not_an_after_number(tmp_path: Path) -> None:
    xml = feed_xml(
        "Legends of Magic Woods",
        [
            {"title": "Chapter 5: Odd One", "img": "a", "kind": "bonus"},
            {"title": "Bonus Story: Labelled Full", "img": "a"},
        ],
    )
    a, b = pi.parse_feed(xml.encode()).items
    assert (a.bonus, a.chapter, a.title, a.key) == (True, None, "Odd One", "bonus-odd-one")
    assert (b.bonus, b.chapter, b.title) == (True, None, "Labelled Full")

    content = make_content(tmp_path, {"legends": {1: ["A", "B"]}})
    meta = yaml.safe_load((content / "metadata.yaml").read_text())
    meta["collections"][0]["seasons"][0]["episodes"] = {1: {"after": True}}  # not "after 1"
    lib = pi.Library(content, "legends", meta["collections"][0])
    assert [s.number for s in lib.stories] == [1, 2]


def test_a_doctype_anywhere_in_the_document_is_rejected() -> None:
    pad = "<!-- " + "x" * 6000 + " -->"
    doc = f'<rss>{pad}<!DOCTYPE x [<!ENTITY a "b">]><channel><title>t</title></channel></rss>'
    with pytest.raises(pi.PatreonError, match="DOCTYPE"):
        pi.parse_feed(doc.encode())
    with pytest.raises(pi.PatreonError, match="DOCTYPE"):
        pi.parse_feed('<?xml version="1.0" encoding="UTF-16"?><!DOCTYPE x>'.encode("utf-16"))


def test_duplicate_feed_keys_keep_the_first_item_and_leave_a_note() -> None:
    xml = feed_xml(
        "Legends of Magic Woods",
        [
            {"title": "Chapter 5: First", "img": "a"},
            {"title": "Chapter 5: Second", "img": "a"},
            {"title": "Chapter 6: Other", "img": "a"},
        ],
    )
    feed = pi.parse_feed(xml.encode())
    assert [i.title for i in feed.items] == ["First", "Other"]
    assert len(feed.notes) == 1 and "ch5" in feed.notes[0] and "later" in feed.notes[0]
