#!/usr/bin/env bash
# github-accounts.sh - Classify a GitHub account in an org as a bot or a human
#
# Source this file to get the functions:
#   source "${SCRIPT_DIR}/lib/github-accounts.sh"
#   kind=$(github_account_kind PostHog stamphog)
#
# Or run directly:
#   github-accounts.sh kind <org> <login-or-email>
#   github-accounts.sh record <org> <login-or-email> <bot|human>
#
# github_account_kind prints bot, human, or unknown. It checks, in order:
#   1. A login or email that contains [bot] is a bot.
#   2. The org's entry in the accounts file decides. It wins over the team
#      check because an admin can add a machine user to a team.
#   3. A login on any of the org's teams is human.
#   An email under users.noreply.github.com is also checked in steps 2 and 3
#   by the login it contains.
#   4. Anything else is unknown. GitHub shows team membership only to org
#      members, so every account in an org you are not in lands here.
#
# The accounts file is $GITHUB_ACCOUNTS_FILE, by default
# ai/config/github-accounts.tsv in this repo. Each line is
# org<TAB>login-or-email<TAB>bot|human, and a line that starts with # is a
# comment. The org and the account compare case-insensitively.
#
# The team lookup is bounded by ${GITHUB_ACCOUNTS_TIMEOUT:-5} seconds.

_github_accounts_dir="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib/bounded.sh
source "$_github_accounts_dir/bounded.sh"

_github_accounts_file() {
  echo "${GITHUB_ACCOUNTS_FILE:-$_github_accounts_dir/../../ai/config/github-accounts.tsv}"
}

_github_accounts_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

# Prints the recorded kind for <org> <account>, or nothing. A kind other than
# bot or human counts as no entry.
_github_accounts_lookup() {
  local file kind
  file=$(_github_accounts_file)
  [ -f "$file" ] || return 0
  kind=$(awk -F'\t' -v org="$1" -v id="$2" \
    '{ sub(/\r$/, "") } /^#/ { next } tolower($1) == org && tolower($2) == id { kind = tolower($3) } END { print kind }' "$file")
  case "$kind" in
    bot | human) echo "$kind" ;;
  esac
}

# Succeeds when <login> is on at least one of <org>'s teams.
_github_accounts_on_team() {
  local out count
  # shellcheck disable=SC2016 # $org and $login are GraphQL variables.
  out=$(run_bounded "${GITHUB_ACCOUNTS_TIMEOUT:-5}" env GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 \
    gh api graphql \
    -f query='query($org: String!, $login: String!) { organization(login: $org) { teams(first: 1, userLogins: [$login]) { totalCount } } }' \
    -f org="$1" -f login="$2" 2>/dev/null) || return 1
  count=$(jq -r '.data.organization.teams.totalCount // 0' <<<"$out" 2>/dev/null) || return 1
  [ "${count:-0}" -gt 0 ]
}

github_account_kind() {
  local org id kind login=""
  org=$(_github_accounts_lower "${1:-}")
  id=$(_github_accounts_lower "${2:-}")
  if [[ "$id" == *"[bot]"* ]]; then
    echo bot
    return 0
  fi
  if [ -z "$org" ] || [ -z "$id" ]; then
    echo unknown
    return 0
  fi
  if [[ "$id" =~ ^([0-9]+\+)?([^@+]+)@users\.noreply\.github\.com$ ]]; then
    login="${BASH_REMATCH[2]}"
  elif [[ "$id" != *@* ]]; then
    login="$id"
  fi
  kind=$(_github_accounts_lookup "$org" "$id")
  if [ -z "$kind" ] && [ -n "$login" ]; then
    kind=$(_github_accounts_lookup "$org" "$login")
  fi
  if [ -n "$kind" ]; then
    echo "$kind"
    return 0
  fi
  if [ -n "$login" ] && _github_accounts_on_team "$org" "$login"; then
    echo human
  else
    echo unknown
  fi
}

# Writes <org> <account> <bot|human> to the accounts file and replaces any
# earlier line for the same org and account.
github_account_record() {
  local org id kind="${3:-}" file tmp
  org=$(_github_accounts_lower "${1:-}")
  id=$(_github_accounts_lower "${2:-}")
  if [ -z "$org" ] || [ -z "$id" ] || [[ "$kind" != bot && "$kind" != human ]]; then
    echo "github-accounts: usage: record <org> <login-or-email> <bot|human>" >&2
    return 2
  fi
  if [[ "$org$id" == *[[:space:]]* ]]; then
    echo "github-accounts: an org or account cannot contain whitespace" >&2
    return 2
  fi
  file=$(_github_accounts_file)
  mkdir -p "$(dirname "$file")"
  touch "$file"
  tmp=$(mktemp)
  {
    grep '^#' "$file" || true
    {
      awk -F'\t' -v org="$org" -v id="$id" '/^#/ { next } !(tolower($1) == org && tolower($2) == id)' "$file"
      printf '%s\t%s\t%s\n' "$org" "$id" "$kind"
    } | sort
  } >"$tmp"
  cat "$tmp" >"$file"
  rm -f "$tmp"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  case "${1:-}" in
    kind)
      shift
      github_account_kind "$@"
      ;;
    record)
      shift
      github_account_record "$@"
      ;;
    *)
      echo "usage: github-accounts.sh kind <org> <login-or-email>" >&2
      echo "       github-accounts.sh record <org> <login-or-email> <bot|human>" >&2
      exit 2
      ;;
  esac
fi
