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

# Sets repo, owner, and parent from `gh repo view [<name>]`. parent is "-" when
# the repository is not a fork.
read_repo() {
  local json fields url
  json=$(gh_json repo view "$@" --json nameWithOwner,isFork,parent,owner,url) ||
    finish 1 "${1:-$dir}: could not read the repository from GitHub"
  # The type check stops a missing field from reading as "not a fork".
  # An array leaves out an empty value, so the length check catches a missing name.
  fields=$(jq -er '
    def text: strings | select(. != "");
    select((.isFork | type) == "boolean")
    | [(.nameWithOwner | text), (.owner.login | text), (.url | text),
       (if .isFork then (.parent.owner.login | text) + "/" + (.parent.name | text) else "-" end)]
    | select(length == 4) | join(" ")' <<<"$json" 2>/dev/null) ||
    finish 1 "${1:-$dir}: GitHub's answer about the repository is incomplete"
  read -r repo owner url parent <<<"$fields"
  [[ "$url" == https://github.com/* ]] || finish 1 "$repo: not on github.com"
}

# Returns when the user owns the repository or belongs to its organization, and
# sets reason. Exits otherwise.
require_member() {
  local json status=0 answer is_owner
  json=$(gh_json api user)
  # GitHub's isInOrganization is also true for a user's private fork of an
  # organization's repository, so the owner's login decides.
  is_owner=$(jq -r --arg owner "$owner" '
    .login | strings | select(. != "")
    | ascii_downcase == ($owner | ascii_downcase)' <<<"$json" 2>/dev/null)
  if [[ "$is_owner" == true ]]; then
    reason="owned by you"
    return
  fi

  json=$(gh_json api "user/memberships/orgs/$owner") || status=$?
  if [[ $status -eq 0 ]]; then
    answer=$(jq -r '.state | strings' <<<"$json" 2>/dev/null)
  else
    answer="failed $(jq -r '.status | strings' <<<"$json" 2>/dev/null)"
  fi
  case "$answer" in
    active) reason="active member of the $owner organization" ;;
    pending) finish 3 "$repo: membership in the $owner organization is pending" ;;
    "failed 404")
      # GitHub answers 404 for the user's own login too.
      [[ "$is_owner" == false ]] || finish 1 "$repo: could not read the signed-in GitHub user"
      finish 3 "$repo: $owner is neither you nor an organization you are a member of"
      ;;
    *) finish 1 "$repo: could not read the membership in the $owner organization" ;;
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
