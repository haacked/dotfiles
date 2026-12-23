#!/bin/bash
# Tests for repo-membership.sh: whether the repo that a PR targets belongs to
# the user or to an organization the user is an active member of.
#
# Usage: test-repo-membership.sh
#
# Runs the script against throwaway clones and a gh shim, so every case is
# offline. The shim answers from fixture files that each case writes, and logs
# its working directory and arguments. Cleans up on exit.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=bin/lib/test-helpers.sh
source "$SCRIPT_DIR/test-helpers.sh"

BIN="$SCRIPT_DIR/repo-membership.sh"

# ── Fixture: system tools without gh, gh shim, clones ───────────────────────

TESTTMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TESTTMP"' EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset GH_REPO GH_HOST REPO_MEMBERSHIP_TIMEOUT

SYS_BIN="$TESTTMP/sysbin"
mkdir -p "$TESTTMP/bin"
link_system_tools_without_gh "$SYS_BIN"
SHIM_PATH="$TESTTMP/bin:$SYS_BIN"

case_number=0
export GH_FIXTURES
export GH_LOG="$TESTTMP/gh-calls"
export GH_ALL_LOG="$TESTTMP/gh-all-calls"
export GH_UNEXPECTED="$TESTTMP/gh-unexpected"
touch "$GH_ALL_LOG" "$GH_UNEXPECTED"

# A fixture is <key>.out, with optional <key>.rc and <key>.sleep. The key is the
# call's positional arguments with each / and space as _. Like the real gh, the
# shim returns only the requested --json fields.
cat > "$TESTTMP/bin/gh" <<'SHIM'
#!/bin/bash
cd -P . || exit 1
printf '%s|%s\n' "$PWD" "$*" >> "$GH_LOG"
printf '%s\n' "$*" >> "$GH_ALL_LOG"
key="" fields=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --json) fields="$2"; shift ;;
    *) key="${key:+$key }$1" ;;
  esac
  shift
done
fixture="$GH_FIXTURES/${key//[\/ ]/_}"
if [ ! -e "$fixture.out" ]; then
  printf '%s\n' "$key" >> "$GH_UNEXPECTED"
  exit 1
fi
[ -e "$fixture.sleep" ] && exec sleep "$(<"$fixture.sleep")"
body=$(<"$fixture.out")
if [ -n "$fields" ] && selected=$(jq -ce --arg fields "$fields" \
  '. as $all | $fields | split(",") | map({key: ., value: $all[.]}) | from_entries' <<<"$body" 2>/dev/null); then
  body=$selected
fi
printf '%s' "$body"
[ ! -e "$fixture.rc" ] || exit "$(<"$fixture.rc")"
SHIM
chmod +x "$TESTTMP/bin/gh"

WORK="$TESTTMP/work"
OTHER="$TESTTMP/other repo"
git init -q "$WORK"
git init -q "$OTHER"

# ── Fixture writers ─────────────────────────────────────────────────────────

fixture_path() { # $1 = gh positional arguments
  printf '%s/%s' "$GH_FIXTURES" "${1//[\/ ]/_}"
}

respond() { # $1 = gh positional arguments, $2 = stdout
  printf '%s' "$2" > "$(fixture_path "$1").out"
}

respond_failure() { # $1 = gh positional arguments, $2 = stdout
  respond "$1" "$2"
  echo 1 > "$(fixture_path "$1").rc"
}

respond_http_error() { # $1 = gh positional arguments, $2 = status, $3 = message
  respond_failure "$1" "{\"message\":\"$3\",\"status\":\"$2\"}"
}

hang() { # $1 = gh positional arguments
  respond "$1" ''
  echo 30 > "$(fixture_path "$1").sleep"
}

repo_json() { # $1 = owner/name, $2 = in an organization, $3 = parent or "", $4 = URL prefix
  jq -nc --arg repo "$1" --argjson org "$2" --arg parent "${3-}" \
    --arg prefix "${4:-https://github.com}" '
    ($repo | split("/")) as $r | ($parent | split("/")) as $p |
    {nameWithOwner: $repo, name: $r[1], isFork: ($parent != ""),
     parent: (if $parent == "" then null else {name: $p[1], owner: {login: $p[0]}} end),
     isInOrganization: $org, owner: {login: $r[0]},
     url: "\($prefix)/\($repo)", viewerPermission: "ADMIN"}'
}

target() { # same arguments as repo_json; the repo that gh resolves for the clone
  respond "repo view" "$(repo_json "$@")"
}

parent() { # same arguments as repo_json
  respond "repo view $1" "$(repo_json "$@")"
}

membership() { # $1 = organization, $2 = state
  respond "api user/memberships/orgs/$1" "{\"state\":\"$2\",\"role\":\"member\"}"
}

not_in_org() { # $1 = organization
  respond_http_error "api user/memberships/orgs/$1" 404 "Not Found"
}

# Starts a case: signed in as haacked, active in PostHog, pending in
# pending-org, and not in stranger-org.
reset() {
  case_number=$((case_number + 1))
  GH_FIXTURES="$TESTTMP/fixtures/$case_number"
  mkdir -p "$GH_FIXTURES"
  : > "$GH_LOG"
  respond "api user" '{"login":"haacked","id":1}'
  membership PostHog active
  membership pending-org pending
  not_in_org stranger-org
  # GitHub answers 404 for a user's login too.
  local login
  for login in haacked someone haacked-evil; do
    not_in_org "$login"
  done
}

# ── Runner ──────────────────────────────────────────────────────────────────

OUT="$TESTTMP/stdout"

# Asserts the exit status, that stdout is exactly one line, and that the line
# matches the extended regex $3 and holds more than the repo's name.
expect() { # expect <description> <status> <regex or ""> [VAR=value ...] [-- <script arguments>]
  local description="$1" status="$2" pattern="$3" rc=0
  shift 3
  local vars=(PATH="$SHIM_PATH")
  while [[ $# -gt 0 && "$1" != -- ]]; do
    vars+=("$1")
    shift
  done
  [[ $# -gt 0 ]] && shift
  run_bounded 8 env "${vars[@]}" bash "$BIN" "$@" > "$OUT" || rc=$?
  check_eq "$description: exit status" "$rc" "$status"
  check_eq "$description: one line on stdout" "$(wc -l < "$OUT" | tr -d ' ')" 1
  assert "$description: the line gives a reason" grep -Eq '[^ ]+ +[^ ]+' "$OUT"
  if [[ -n "$pattern" ]]; then
    assert "$description: the line names the repo" grep -Eq "$pattern" "$OUT"
  fi
}

cd "$WORK" || exit 1

assert "the script is executable" test -x "$BIN"

# ── Personal repos ──────────────────────────────────────────────────────────

reset; target haacked/x false
expect "own repo" 0 '^haacked/x: owned by you$'

reset; target Haacked/x false
expect "own repo, owner in different case" 0 Haacked/x

reset; target haacked/x false; respond "api user" '{"login":"HAACKED"}'
expect "own repo, login in different case" 0 haacked/x

reset; target someone/x false
expect "collaborator with admin on another user's repo" 3 '^someone/x: someone is neither you nor an organization you are a member of$'

reset; target haacked-evil/x false
expect "owner whose login starts with his" 3 haacked-evil/x

# ── Organization repos ──────────────────────────────────────────────────────

reset; target PostHog/posthog true
expect "active organization member" 0 PostHog/posthog

reset; target pending-org/x true
expect "pending organization member" 3 '^pending-org/x: membership in the pending-org organization is pending$'

reset; target stranger-org/x true
expect "404 on the membership with admin on the repo" 3 '^stranger-org/x: stranger-org is neither you nor an organization you are a member of$'

reset; target sso-org/x true
respond_http_error "api user/memberships/orgs/sso-org" 403 "Resource protected by organization SAML enforcement"
expect "403 on the membership" 1 sso-org/x

reset; target sso-org/x true
respond_http_error "api user/memberships/orgs/sso-org" 403 "API rate limit exceeded, request ID 0404:404"
expect "403 whose message contains 404" 1 sso-org/x

reset; target down-org/x true
respond_http_error "api user/memberships/orgs/down-org" 500 "Server Error"
expect "500 on the membership" 1 down-org/x

reset; target down-org/x true
respond_failure "api user/memberships/orgs/down-org" ''
expect "network failure on the membership" 1 down-org/x

reset; target haacked/x false; parent someone/x false
expect "GH_REPO names another user's repo" 3 someone/x GH_REPO=someone/x

# ── Forks ───────────────────────────────────────────────────────────────────

git -C "$WORK" remote add origin https://github.com/haacked/x.git

reset; target haacked/x false someone/x; parent someone/x false
expect "own fork, parent owned by another user" 3 '(haacked|someone)/x'

reset; target haacked/x false stranger-org/x; parent stranger-org/x true
expect "own fork, parent in a non-member organization" 3 '(haacked|stranger-org)/x'

reset; target haacked/x false pending-org/x; parent pending-org/x true
expect "own fork, parent in a pending organization" 3 '(haacked|pending-org)/x'

reset; target haacked/x false PostHog/x; parent PostHog/x true
expect "own fork, parent in a member organization" 0 '^PostHog/x: active member of the PostHog organization \(parent of haacked/x, which passes too\)$'

reset; target PostHog/x true stranger-org/x; parent stranger-org/x true
expect "member-organization fork, parent in a non-member organization" 3 '(PostHog|stranger-org)/x'

reset; target someone/x false haacked/x; parent haacked/x false
expect "another user's fork of his repo" 3 '(someone|haacked)/x'

reset; target haacked/x false PostHog/x
respond_failure "repo view PostHog/x" ''
expect "parent lookup fails" 1 '(haacked|PostHog)/x'

reset; target haacked/x false PostHog/x; respond "repo view PostHog/x" 'not json'
expect "parent lookup returns invalid JSON" 1 '(haacked|PostHog)/x'

reset; respond "repo view" "$(repo_json haacked/x false | jq -c '.isFork = true')"
expect "fork without a parent in the response" 1 ''

for field in nameWithOwner owner url isFork; do
  reset; respond "repo view" "$(repo_json haacked/x false | jq -c "del(.$field)")"
  expect "$field missing from the response" 1 ''
done

reset; target haacked/x true PostHog/x; parent PostHog/x true
expect "own private fork of a member organization's repo" 0 '^PostHog/x: active member of the PostHog organization \(parent of haacked/x, which passes too\)$'

reset; target haacked/x true stranger-org/x; parent stranger-org/x true
expect "own private fork of a non-member organization's repo" 3 '^stranger-org/x'

reset; target someone/x true PostHog/x; parent PostHog/x true
expect "another user's private fork of a member organization's repo" 3 '^someone/x'

# ── Explicit gh-resolved default ────────────────────────────────────────────

git -C "$WORK" config remote.origin.gh-resolved base

reset; target haacked/x false stranger-org/x; parent stranger-org/x true
expect "own fork as the explicit default" 0 haacked/x

reset; target PostHog/x true stranger-org/x; parent stranger-org/x true
expect "member-organization fork as the explicit default" 0 PostHog/x

reset; target stranger-org/x true haacked/x; parent haacked/x false
expect "non-member fork as the explicit default" 3 stranger-org/x

reset; target haacked/x false stranger-org/x; parent stranger-org/x true
expect "explicit default in the current directory, not in the repo dir" 3 '(haacked|stranger-org)/x' -- "$OTHER"

git -C "$WORK" config --unset remote.origin.gh-resolved
git -C "$WORK" config remote.my.fork.gh-resolved base

reset; target haacked/x false stranger-org/x; parent stranger-org/x true
expect "explicit default on a remote with a dot in its name" 0 haacked/x

git -C "$WORK" config --remove-section remote.my.fork
git -C "$WORK" remote set-url origin https://github.com/haacked/remote.x.gh-resolved.git

reset; target haacked/x false stranger-org/x; parent stranger-org/x true
expect "remote URL that contains gh-resolved" 3 '(haacked|stranger-org)/x'

git -C "$WORK" remote set-url origin https://github.com/haacked/x.git

# ── Hosts other than github.com ─────────────────────────────────────────────

for prefix in https://github.example.com https://github.com.example.com \
  https://notgithub.com https://example.com/github.com; do
  reset; target haacked/x false "" "$prefix"
  expect "repo at $prefix" 1 ''
done

# ── Repo dir argument ───────────────────────────────────────────────────────

repo_view_dirs() {
  grep -E '\|repo view( --.*)?$' "$GH_LOG" | cut -d'|' -f1 | sort -u
}

reset; target haacked/x false
expect "no repo dir" 0 haacked/x
check_eq "no repo dir: gh runs in the current directory" "$(repo_view_dirs)" "$WORK"

reset; target haacked/x false
expect "absolute repo dir" 0 haacked/x -- "$OTHER"
check_eq "absolute repo dir: gh runs in it" "$(repo_view_dirs)" "$OTHER"

reset; target haacked/x false
expect "relative repo dir" 0 haacked/x -- "../other repo"
check_eq "relative repo dir: gh runs in it" "$(repo_view_dirs)" "$OTHER"

mkdir -p "$TESTTMP/cdpath/sub" "$WORK/sub"
reset; target haacked/x false
expect "relative repo dir with CDPATH set" 0 haacked/x CDPATH="$TESTTMP/cdpath" -- sub
check_eq "relative repo dir with CDPATH set: gh runs in it" "$(repo_view_dirs)" "$WORK/sub"

reset; target haacked/x false
expect "missing repo dir" 1 '' -- "$TESTTMP/missing"

# ── gh missing, failing, or returning bad output ────────────────────────────

reset; target haacked/x false
expect "gh missing" 1 '' PATH="$SYS_BIN"

reset; respond_failure "repo view" ''
expect "repo lookup fails" 1 ''

reset; target haacked/x false
respond_http_error "api user" 401 "Bad credentials"
expect "user lookup fails" 1 haacked/x

reset; target PostHog/x true
respond_http_error "api user" 401 "Bad credentials"
expect "user lookup fails for an active organization member" 0 '^PostHog/x: active member'

reset; target stranger-org/x true
respond_http_error "api user" 401 "Bad credentials"
expect "user lookup fails for an owner without a membership" 1 stranger-org/x

for body in '' 'not json' '{}'; do
  reset; respond "repo view" "$body"
  expect "repo lookup returns [$body]" 1 ''

  reset; target haacked/x false; respond "api user" "$body"
  expect "user lookup returns [$body]" 1 haacked/x
done

for body in '' 'not json'; do
  reset; target PostHog/x true; respond "api user/memberships/orgs/PostHog" "$body"
  expect "membership lookup returns [$body]" 1 PostHog/x
done

# ── REPO_MEMBERSHIP_TIMEOUT bounds each gh call ─────────────────────────────

reset; hang "repo view"
expect "repo lookup hangs" 1 '' REPO_MEMBERSHIP_TIMEOUT=1

reset; target haacked/x false; hang "api user"
expect "user lookup hangs" 1 haacked/x REPO_MEMBERSHIP_TIMEOUT=1

reset; target PostHog/x true; hang "api user"
expect "user lookup hangs for an active organization member" 0 PostHog/x REPO_MEMBERSHIP_TIMEOUT=1

reset; target PostHog/x true; hang "api user/memberships/orgs/PostHog"
expect "membership lookup hangs" 1 PostHog/x REPO_MEMBERSHIP_TIMEOUT=1

reset; target haacked/x false PostHog/x; hang "repo view PostHog/x"
expect "parent lookup hangs" 1 '(haacked|PostHog)/x' REPO_MEMBERSHIP_TIMEOUT=1

# ── Across every case ───────────────────────────────────────────────────────

assert "the gh shim was called" test -s "$GH_ALL_LOG"
assert_not "viewerPermission is never requested" grep -q viewerPermission "$GH_ALL_LOG"
check_eq "gh gets only calls that the case has a response for" "$(sort -u "$GH_UNEXPECTED")" ""

# ── Results ──────────────────────────────────────────────────────────────────

print_results
