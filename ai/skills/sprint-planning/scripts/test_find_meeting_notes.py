"""Tests for find-meeting-notes.py's frontmatter match and date window."""

import importlib.util
import os
import subprocess
import sys
import time
from pathlib import Path

import pytest

_SCRIPT = Path(__file__).resolve().parent / "find-meeting-notes.py"
_spec = importlib.util.spec_from_file_location("find_meeting_notes", _SCRIPT)
assert _spec is not None and _spec.loader is not None
_mod = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_mod)
find_notes = _mod.find_notes

TITLE = "Flags Sprint Planning"


@pytest.fixture(autouse=True)
def _pacific_time():
    original = os.environ.get("TZ")
    os.environ["TZ"] = "America/Los_Angeles"
    time.tzset()
    yield
    if original is None:
        os.environ.pop("TZ", None)
    else:
        os.environ["TZ"] = original
    time.tzset()


def note(root, relpath, title, created, body="### Sprint Updates\n"):
    path = root / relpath
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        f"---\ngranola_id: not_x\ntitle: {title}\ntype: note\ncreated: {created}\n"
        f"attendees:\n  - Phil Haack\n---\n{body}",
        encoding="utf-8",
    )
    return path.resolve()


def test_finds_the_meeting_on_the_sprint_start(tmp_path):
    want = note(tmp_path, "2026/11/2026-11-30 Flags Sprint Planning.md", TITLE, "2026-11-30T17:29:14.114Z")
    note(tmp_path, "2026/11/2026-11-16 Flags Sprint Planning.md", TITLE, "2026-11-16T17:30:03.152Z")
    assert find_notes(tmp_path, TITLE, "2026-11-30") == want


def test_matches_on_frontmatter_title_not_file_name(tmp_path):
    want = note(tmp_path, "2026/11/renamed.md", TITLE, "2026-11-30T17:29:14Z")
    note(tmp_path, "2026/11/2026-11-30 Flags Sprint Planning.md", "Sprint planning refactor with leadership", "2026-11-30T18:00:00Z")
    assert find_notes(tmp_path, TITLE, "2026-11-30") == want


def test_title_match_ignores_case_and_quotes(tmp_path):
    want = note(tmp_path, "a.md", '"flags sprint planning"', "2026-11-30T17:29:14Z")
    assert find_notes(tmp_path, TITLE, "2026-11-30") == want


def test_finds_a_meeting_moved_to_later_in_the_first_week(tmp_path):
    want = note(tmp_path, "a.md", TITLE, "2026-12-04T17:00:00Z")
    assert find_notes(tmp_path, TITLE, "2026-11-30") == want


def test_ignores_meetings_outside_the_window(tmp_path):
    note(tmp_path, "before.md", TITLE, "2026-11-26T17:00:00Z")
    note(tmp_path, "after.md", TITLE, "2026-12-07T17:00:00Z")
    assert find_notes(tmp_path, TITLE, "2026-11-30") is None


def test_window_includes_the_friday_before_and_excludes_the_saturday_after(tmp_path):
    # 2026-11-27T20:00Z is Friday 11/27 at noon in Los Angeles.
    want = note(tmp_path, "friday.md", TITLE, "2026-11-27T20:00:00Z")
    # 2026-12-05T20:00Z is Saturday 12/05 at noon in Los Angeles. It is newer, so it would win if it matched.
    note(tmp_path, "saturday.md", TITLE, "2026-12-05T20:00:00Z")
    assert find_notes(tmp_path, TITLE, "2026-11-30") == want


def test_uses_the_local_date_of_a_utc_timestamp(tmp_path):
    # 2026-12-05T02:00Z is Friday 12/04 at 6 PM in Los Angeles, inside the window.
    want = note(tmp_path, "late.md", TITLE, "2026-12-05T02:00:00Z")
    # 2026-11-27T07:00Z is Thursday 11/26 at 11 PM in Los Angeles, before the window.
    note(tmp_path, "early.md", TITLE, "2026-11-27T07:00:00Z")
    assert find_notes(tmp_path, TITLE, "2026-11-30") == want


def test_ranks_matches_by_time_across_timestamp_formats(tmp_path):
    # As strings, "2026-11-30T18:00:00+00:00" sorts after "2026-11-30T18:30:00Z".
    note(tmp_path, "first.md", TITLE, "2026-11-30T18:00:00+00:00")
    want = note(tmp_path, "second.md", TITLE, "2026-11-30T18:30:00Z")
    assert find_notes(tmp_path, TITLE, "2026-11-30") == want


def test_picks_the_most_recently_created_match(tmp_path):
    note(tmp_path, "first.md", TITLE, "2026-11-30T17:00:00Z")
    want = note(tmp_path, "second.md", TITLE, "2026-12-01T17:00:00Z")
    assert find_notes(tmp_path, TITLE, "2026-11-30") == want


def test_skips_files_without_frontmatter_or_created(tmp_path):
    (tmp_path / "plain.md").write_text(f"title: {TITLE}\ncreated: 2026-11-30T17:00:00Z\n", encoding="utf-8")
    (tmp_path / "nodate.md").write_text(f"---\ntitle: {TITLE}\n---\n", encoding="utf-8")
    (tmp_path / "baddate.md").write_text(f"---\ntitle: {TITLE}\ncreated: yesterday\n---\n", encoding="utf-8")
    assert find_notes(tmp_path, TITLE, "2026-11-30") is None


def test_ignores_title_lines_in_the_body(tmp_path):
    note(tmp_path, "a.md", "Standup", "2026-11-30T17:00:00Z", body=f"title: {TITLE}\n")
    assert find_notes(tmp_path, TITLE, "2026-11-30") is None


def run(*args):
    return subprocess.run(
        [sys.executable, "-I", str(_SCRIPT), *args],
        env={"PATH": os.environ["PATH"], "TZ": "America/Los_Angeles"},
        capture_output=True,
        text=True,
    )


def test_cli_prints_the_path(tmp_path):
    want = note(tmp_path, "a.md", TITLE, "2026-11-30T17:00:00Z")
    out = run(str(tmp_path), TITLE, "2026-11-30")
    assert out.returncode == 0
    assert out.stdout.strip() == str(want)


def test_cli_prints_not_found(tmp_path):
    out = run(str(tmp_path), TITLE, "2026-11-30")
    assert out.stdout.strip() == "NOT_FOUND"


@pytest.mark.parametrize(
    "notes_dir, title",
    [("", TITLE), ("/nonexistent/notes", TITLE), ("TMP", "  ")],
)
def test_cli_prints_not_configured(tmp_path, notes_dir, title):
    out = run(str(tmp_path) if notes_dir == "TMP" else notes_dir, title, "2026-11-30")
    assert out.returncode == 0
    assert out.stdout.strip() == "NOT_CONFIGURED"
