#!/bin/bash
# Fetch the quarter goals from the newest sprint before the previous one that
# has the configured team's sprint comment.
#
# Step 3 calls this only when the previous sprint has no team comment, so it
# starts one sprint further back. It checks up to four sprints.
#
# Usage: fetch-quarter-goals.sh
#
# Output: a "Sprint: #<number> <title>" line naming the sprint the comment came
# from, followed by the comment's ## Quarter goals and ## Plan sections.
# Prints "NOT_FOUND" when none of the four sprints has a team comment.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

older=$("$script_dir/detect-sprint.sh" --older 4)

while IFS=$'\t' read -r number title; do
  [[ -n "$number" ]] || continue
  sections=$("$script_dir/fetch-previous-comment.sh" --sections "$number")
  if [[ "$sections" != "NOT_FOUND" ]]; then
    echo "Sprint: #$number $title"
    echo "$sections"
    exit 0
  fi
done <<< "$older"

echo "NOT_FOUND"
