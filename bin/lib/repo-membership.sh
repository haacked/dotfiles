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

# Sets repo, owner, in_org, is_fork, and parent from `gh repo view [<name>]`.
read_repo() {
  local json fields host
  json=$(gh_json repo view "$@" --json nameWithOwner,isFork,parent,isInOrganization,owner,url) ||
    finish 1 "${1:-$dir}: could not read the repository from GitHub"
  # The type checks stop a missing field from reading as "not a fork" or "not in an organization".
  fields=$(jq -er '
    select((.isFork | type) == "boolean" and (.isInOrganization | type) == "boolean")
    | [.nameWithOwner, .owner.login, .url, .isInOrganization, .isFork,
       (if .isFork then .parent.owner.login + "/" + .parent.name else "-" end)]
    | select(all(.[]; . != null and . != ""))
    | map(tostring) | join(" ")' <<<"$json" 2>/dev/null) ||
    finish 1 "${1:-$dir}: GitHub's answer about the repository is incomplete"
  read -r repo owner host in_org is_fork parent <<<"$fields"
  [[ "$host" == https://github.com/* ]] || finish 1 "$repo: not on github.com"
}

# Returns when the user owns the repository or belongs to its organization, and
# sets reason. Exits otherwise.
require_member() {
  local json login state status
  if [[ "$in_org" == true ]]; then
    json=$(gh_json api "user/memberships/orgs/$owner")
    status=$?
    if [[ $status -ne 0 ]]; then
      [[ "$(jq -r '.status? // empty' <<<"$json" 2>/dev/null)" == 404 ]] &&
        finish 3 "$repo: not a member of the $owner organization"
      finish 1 "$repo: could not read the membership in the $owner organization"
    fi
    state=$(jq -er '.state | strings' <<<"$json" 2>/dev/null) ||
      finish 1 "$repo: could not read the membership in the $owner organization"
    [[ "$state" == active ]] || finish 3 "$repo: membership in the $owner organization is $state"
    reason="active member of the $owner organization"
    return
  fi
  json=$(gh_json api user) || finish 1 "$repo: could not read the signed-in GitHub user"
  login=$(jq -er '.login | strings | select(. != "")' <<<"$json" 2>/dev/null) ||
    finish 1 "$repo: could not read the signed-in GitHub user"
  [[ "$(tr '[:upper:]' '[:lower:]' <<<"$login")" == "$(tr '[:upper:]' '[:lower:]' <<<"$owner")" ]] ||
    finish 3 "$repo: owned by $owner, not by $login"
  reason="owned by $login"
}

# With CDPATH set, cd could resolve a relative directory somewhere else.
unset CDPATH
dir="${1:-.}"
cd -- "$dir" 2>/dev/null || finish 1 "$dir: no such directory"
command -v gh >/dev/null 2>&1 || finish 1 "$dir: gh is not installed"
command -v jq >/dev/null 2>&1 || finish 1 "$dir: jq is not installed"

read_repo
require_member

if [[ "$is_fork" == true ]] && ! git config --get-regexp '^remote\..*\.gh-resolved$' >/dev/null 2>&1; then
  [[ "$parent" == ?*/?* ]] || finish 1 "$repo: GitHub did not name the repository this fork comes from"
  fork="$repo"
  read_repo "$parent"
  require_member
  reason="$reason (parent of $fork, which passes too)"
fi

finish 0 "$repo: $reason"
