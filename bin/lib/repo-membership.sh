#!/usr/bin/env bash
# repo-membership.sh - Say whether the repository that a PR from a checkout
# targets belongs to the signed-in GitHub user or to an organization of theirs.
#
# Usage: repo-membership.sh [<repo dir>]
#
# Prints one line that names the repository and the reason. Exit codes:
#   0  the user owns the repository, or is an active member of the
#      organization that owns it
#   3  neither holds
#   1  the script could not tell
# A caller that loosens a rule for the user's own repositories does so only on 0.
#
# Collaborators can have push or admin permission on a repository, so the
# script never reads the user's permission on it.
#
# A PR from a fork can target the fork or its parent. When no
# `gh repo set-default` choice is recorded, both must pass.
#
# Each gh call may take ${REPO_MEMBERSHIP_TIMEOUT:-10} seconds.

set -uo pipefail

lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib/bounded.sh
source "$lib_dir/bounded.sh"

finish() {
  echo "$2"
  exit "$1"
}

gh_json() {
  run_bounded "${REPO_MEMBERSHIP_TIMEOUT:-10}" env GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 gh "$@"
}

# Sets repo, owner, in_org, and parent from `gh repo view [<name>]`. parent is
# "-" when the repository is not a fork.
read_repo() {
  local json fields url
  json=$(gh_json repo view "$@" --json nameWithOwner,isFork,parent,isInOrganization,owner,url) ||
    finish 1 "${1:-$dir}: could not read the repository from GitHub"
  # The type checks stop a missing field from reading as "not a fork" or "not in an organization".
  # An array leaves out an empty value, so the length check catches a missing name.
  fields=$(jq -er '
    def text: strings | select(. != "");
    select((.isFork | type) == "boolean" and (.isInOrganization | type) == "boolean")
    | [(.nameWithOwner | text), (.owner.login | text), (.url | text), .isInOrganization,
       (if .isFork then (.parent.owner.login | text) + "/" + (.parent.name | text) else "-" end)]
    | select(length == 5) | map(tostring) | join(" ")' <<<"$json" 2>/dev/null) ||
    finish 1 "${1:-$dir}: GitHub's answer about the repository is incomplete"
  read -r repo owner url in_org parent <<<"$fields"
  [[ "$url" == https://github.com/* ]] || finish 1 "$repo: not on github.com"
}

# Returns when the user owns the repository or belongs to its organization, and
# sets reason. Exits otherwise.
require_member() {
  local json status=0 answer
  if [[ "$in_org" == true ]]; then
    json=$(gh_json api "user/memberships/orgs/$owner") || status=$?
    if [[ $status -eq 0 ]]; then
      answer=$(jq -r '.state | strings' <<<"$json" 2>/dev/null)
    else
      answer="failed $(jq -r '.status | strings' <<<"$json" 2>/dev/null)"
    fi
    case "$answer" in
      active) reason="active member of the $owner organization" ;;
      pending) finish 3 "$repo: membership in the $owner organization is pending" ;;
      "failed 404") finish 3 "$repo: not a member of the $owner organization" ;;
      *) finish 1 "$repo: could not read the membership in the $owner organization" ;;
    esac
    return
  fi
  json=$(gh_json api user) || finish 1 "$repo: could not read the signed-in GitHub user"
  answer=$(jq -er --arg owner "$owner" '
    .login | strings | select(. != "")
    | ascii_downcase == ($owner | ascii_downcase)' <<<"$json" 2>/dev/null)
  case "$answer" in
    true) reason="owned by you" ;;
    false) finish 3 "$repo: owned by $owner, not by you" ;;
    *) finish 1 "$repo: could not read the signed-in GitHub user" ;;
  esac
}

# With CDPATH set, cd could resolve a relative directory somewhere else.
unset CDPATH
dir="${1:-.}"
cd -- "$dir" 2>/dev/null || finish 1 "$dir: no such directory"
command -v gh >/dev/null 2>&1 || finish 1 "$dir: gh is not installed"
command -v jq >/dev/null 2>&1 || finish 1 "$dir: jq is not installed"

# `gh pr create` targets GH_REPO when it is set, but `gh repo view` ignores it.
read_repo ${GH_REPO:+"$GH_REPO"}
require_member

if [[ "$parent" != - ]] && ! git config --get-regexp '^remote\..*\.gh-resolved$' >/dev/null 2>&1; then
  fork="$repo"
  read_repo "$parent"
  require_member
  reason="$reason (parent of $fork, which passes too)"
fi

finish 0 "$repo: $reason"
