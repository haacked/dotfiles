#!/usr/bin/env python3
"""Find the notes file for a sprint's planning meeting.

Granola exports each meeting into SPRINT_MEETING_NOTES_DIR as a markdown file
whose YAML frontmatter has a `title:` and an ISO 8601 `created:` timestamp.
The export can rename files after the fact, so this matches on the
frontmatter instead of the file name. A file matches when its title equals
SPRINT_MEETING_TITLE (case-insensitive) and its `created` date, in local
time, falls between the Friday before the sprint start and the Friday of the
sprint's first week. The window covers a meeting that moves off the sprint's
first Monday. When several files match, the most recently created one wins.

Usage: find-meeting-notes.py <notes_dir> <title> <sprint_start>
  <notes_dir>:    SPRINT_MEETING_NOTES_DIR from config.sh
  <title>:        SPRINT_MEETING_TITLE from config.sh
  <sprint_start>: YYYY-MM-DD, the sprint's first Monday (from detect-sprint.sh)

Output (single line):
  the absolute path of the matching file,
  NOT_FOUND when no file matches,
  or NOT_CONFIGURED when the title is empty or the directory does not exist.
"""

import os
import sys
from datetime import date, datetime, timedelta
from pathlib import Path


def frontmatter(path):
    """Return the frontmatter's top-level scalar keys, or {} without frontmatter."""
    try:
        with open(path, encoding="utf-8") as f:
            if f.readline().strip() != "---":
                return {}
            fields = {}
            for line in f:
                if line.strip() == "---":
                    return fields
                if line[:1].isspace() or ":" not in line:
                    continue
                key, _, value = line.partition(":")
                fields[key.strip()] = value.strip().strip("\"'")
    except (OSError, UnicodeDecodeError):
        return {}
    return {}


def created_local(value):
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone()
    except ValueError:
        return None


def find_notes(notes_dir, title, sprint_start):
    start = date.fromisoformat(sprint_start)
    earliest = start - timedelta(days=3)
    latest = start + timedelta(days=4)
    wanted = title.strip().casefold()
    best = None
    for path in Path(notes_dir).rglob("*.md"):
        fields = frontmatter(path)
        if fields.get("title", "").casefold() != wanted:
            continue
        created = created_local(fields.get("created", ""))
        if created is None or not earliest <= created.date() <= latest:
            continue
        if best is None or created > best[0]:
            best = (created, path)
    return None if best is None else best[1].resolve()


def main():
    if len(sys.argv) != 4:
        print("Usage: find-meeting-notes.py <notes_dir> <title> <sprint_start>", file=sys.stderr)
        sys.exit(1)

    notes_dir, title, sprint_start = sys.argv[1:]
    if not title.strip() or not notes_dir or not os.path.isdir(notes_dir):
        print("NOT_CONFIGURED")
        return

    found = find_notes(notes_dir, title, sprint_start)
    print(found if found else "NOT_FOUND")


if __name__ == "__main__":
    main()
