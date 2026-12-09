"""Tests for scripts/import-content.py: duplicate detection across zips, nothing written on a
bad library, a clean error for a missing source folder. Zips are built in a temp dir."""

import importlib.util
import pathlib
import zipfile

import pytest

SPEC = importlib.util.spec_from_file_location(
    "import_content", pathlib.Path(__file__).resolve().parents[1] / "import-content.py"
)
import_content = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(import_content)


def make_zip(src: pathlib.Path, season: int, title: str, episodes: list[str]) -> None:
    folder = src / "1 - Magic Woods"
    folder.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(folder / f"Season {season} - {title}.zip", "w") as zf:
        for name in episodes:
            zf.writestr(name, b"audio")


def run(src, dest, capsys):
    code = import_content.main([str(src), str(dest)])
    return code, capsys.readouterr().err


def test_good_library_is_imported(tmp_path, capsys):
    make_zip(tmp_path / "src", 1, "The Beginning", ["1 One.m4a", "2 Bobcat_s Tale.m4a"])
    code, _ = run(tmp_path / "src", tmp_path / "dest", capsys)
    assert code == 0
    assert (tmp_path / "dest/magic-woods/season-01/2 Bobcat’s Tale.m4a").exists()
    assert "The Beginning" in (tmp_path / "dest/metadata.yaml").read_text()


def test_duplicate_season_number_across_zips_is_reported_and_nothing_is_written(tmp_path, capsys):
    make_zip(tmp_path / "src", 1, "First", ["1 One.m4a"])
    make_zip(tmp_path / "src", 1, "Again", ["2 Two.m4a"])
    code, err = run(tmp_path / "src", tmp_path / "dest", capsys)
    assert code == 1
    assert "duplicate season 1 in magic-woods" in err
    assert not (tmp_path / "dest").exists()


def test_duplicate_episode_number_across_zips_of_one_season_is_reported(tmp_path, capsys):
    make_zip(tmp_path / "src", 2, "Same", ["1 One.m4a", "2 Two.m4a"])
    # A second zip for the same season (different title, so a different file name).
    make_zip(tmp_path / "src", 2, "Other", ["2 Dup.m4a"])
    code, err = run(tmp_path / "src", tmp_path / "dest", capsys)
    assert code == 1
    assert "duplicate season 2" in err
    assert "duplicate episode 2 in magic-woods season 2" in err


def test_duplicate_episode_inside_one_zip_is_reported(tmp_path, capsys):
    make_zip(tmp_path / "src", 1, "S", ["1 One.m4a", "1 Uno.mp3"])
    code, err = run(tmp_path / "src", tmp_path / "dest", capsys)
    assert code == 1
    assert "duplicate episode 1 in magic-woods season 1" in err


def test_missing_source_is_a_clean_error(tmp_path, capsys):
    code, err = run(tmp_path / "nope", tmp_path / "dest", capsys)
    assert code == 2
    assert "source folder not found" in err
    assert "Traceback" not in err


@pytest.mark.parametrize("bad", ["Season x - Y.zip"])
def test_unparseable_zip_name_is_reported(tmp_path, capsys, bad):
    folder = tmp_path / "src" / "1 - Magic Woods"
    folder.mkdir(parents=True)
    with zipfile.ZipFile(folder / bad, "w") as zf:
        zf.writestr("1 A.m4a", b"x")
    code, err = run(tmp_path / "src", tmp_path / "dest", capsys)
    assert code == 1
    assert "unparseable season zip" in err
