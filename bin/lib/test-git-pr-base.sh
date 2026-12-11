#!/bin/bash
# Tests for git-pr-base.sh: stack-aware resolution of the base branch a PR
# from HEAD targets.
#
# Usage: test-git-pr-base.sh
#
# Builds a throwaway upstream repo with a stacked topology (main: m1,m2 →
# parent: p1,p2 → child: c1,c2), clones it so origin/* refs exist, and drives
# git-pr-base.sh as a subprocess from the clone with `child` checked out. The
# helper's gh calls hit a PATH shim whose answers are driven by env vars
# (GH_TSV/GH_RC/GH_SLEEP), so every case is fully offline; the controlled
# PATH keeps system git visible and the real gh invisible.
# Cleans up on exit.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=bin/lib/test-helpers.sh
source "$SCRIPT_DIR/test-helpers.sh"

BIN="$SCRIPT_DIR/git-pr-base.sh"

# ── Fixture: stacked upstream, work clone, gh shim ──────────────────────────

# Resolve through symlinks (macOS /var -> /private/var) so paths stay stable.
TESTTMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TESTTMP"' EXIT

UPSTREAM="$TESTTMP/upstream"
WORK="$TESTTMP/work"

mkdir -p "$UPSTREAM"
git -C "$UPSTREAM" init -q
git -C "$UPSTREAM" config user.email test@example.com
git -C "$UPSTREAM" config user.name "Test"
git -C "$UPSTREAM" config commit.gpgsign false
# A stable default branch name regardless of the host's init.defaultBranch.
git -C "$UPSTREAM" checkout -q -b main

up_commit() {  # $1 = file name, doubles as the commit message
  echo "$1" > "$UPSTREAM/$1"
  git -C "$UPSTREAM" add "$1"
  git -C "$UPSTREAM" commit -qm "$1"
}

up_commit m1
up_commit m2
git -C "$UPSTREAM" checkout -q -b parent
up_commit p1
up_commit p2
git -C "$UPSTREAM" checkout -q -b child
up_commit c1
up_commit c2
# Checked out last so the clone's origin/HEAD points at main.
git -C "$UPSTREAM" checkout -q main

git clone -q "$UPSTREAM" "$WORK"
git -C "$WORK" config user.email test@example.com
git -C "$WORK" config user.name "Test"
git -C "$WORK" config commit.gpgsign false
git -C "$WORK" checkout -q child
M1_SHA=$(git -C "$WORK" rev-parse origin/main~1)

# gh shim: canned answers driven by env vars, so each invocation controls
# what the "network" says. GH_TSV is the post-jq TSV line the helper parses
# (<baseRefName>\t<prNumber>). The shim gives it for every head. Without
# GH_TSV, the shim answers from the file that GH_PRS names, whose lines are
# <head>\t<baseRefName>\t<prNumber>. With GH_JSON, a JSON array of PRs that each
# carry headRefName, the shim keeps the PRs of the queried head and runs the
# helper's own --jq filter over them. The shim appends each --head it gets to
# $GH_LOG.
# Some images, such as GitHub's Ubuntu runner, install the real gh in /usr/bin.
# The test therefore links the system tools into a directory that leaves gh out.
SYS_BIN="$TESTTMP/sysbin"
mkdir -p "$TESTTMP/bin" "$SYS_BIN"
for tool in /usr/bin/* /bin/*; do
  name=${tool##*/}
  [[ $name == gh || -e $SYS_BIN/$name || -L $SYS_BIN/$name ]] || ln -s "$tool" "$SYS_BIN/$name"
done
SHIM_PATH="$TESTTMP/bin:$SYS_BIN"
GH_LOG="$TESTTMP/gh-heads"
export GH_LOG

make_shim() {
  cat > "$TESTTMP/bin/gh" <<'SHIM'
#!/bin/bash
[ -n "${GH_SLEEP-}" ] && sleep "$GH_SLEEP"
head="" jq_filter=""
while [ "$#" -gt 0 ]; do
  [ "$1" = --head ] && head="$2"
  [ "$1" = --jq ] && jq_filter="$2"
  shift
done
printf '%s\n' "$head" >> "$GH_LOG"
[ -n "${GH_RC-}" ] && exit "$GH_RC"
[ -n "${GH_RC_HEAD-}" ] && [ "$head" = "$GH_RC_HEAD" ] && exit 1
if [ -n "${GH_JSON-}" ]; then
  jq --arg head "$head" 'map(select(.headRefName == $head))' <<<"$GH_JSON" | jq -r "$jq_filter"
elif [ -n "${GH_TSV-}" ]; then
  printf '%s\n' "$GH_TSV"
elif [ -n "${GH_PRS-}" ] && line=$(grep -m1 "^$head"$'\t' "$GH_PRS"); then
  printf '%s\n' "${line#*$'\t'}"
else
  printf '\t\n'
fi
SHIM
  chmod +x "$TESTTMP/bin/gh"
}
make_shim

# The helper resolves the repo from the working directory.
cd "$WORK" || exit 1

# ── Runners ──────────────────────────────────────────────────────────────────

# Runs the helper bounded, captures stdout, and evals it into fresh
# BASE/REF/SOURCE/PR/PR_HEAD/DEFAULT/NOTES variables. Returns the helper's exit
# status (124 if run_bounded had to kill it). Callers pass the full command
# tail: env assignments first, then `bash "$BIN"` and any arguments.
resolve() {  # resolve [VAR=value ...] bash "$BIN" [--parent <ref>]
  local out rc=0
  BASE='' REF='' SOURCE='' PR='' PR_HEAD='' DEFAULT='' NOTES=''
  out=$(run_bounded 10 env PATH="$SHIM_PATH" "$@") || rc=$?
  [ -n "$out" ] && eval "$out"
  return "$rc"
}

# Prints the heads the shim was asked about since the last call, comma-joined.
queried_heads() {
  paste -sd, - < "$GH_LOG" 2>/dev/null || true
  : > "$GH_LOG"
}

# True when the last resolve()'s NOTES contains the given substring.
notes_contain() {
  case "$NOTES" in
    *"$1"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Runs the helper directly and captures only its stderr into $ERR. Direct
# because run_bounded discards stderr; the helper bounds its own gh calls,
# so these invocations cannot block on the shims.
ERR="$TESTTMP/stderr"
helper_stderr() {  # helper_stderr [VAR=value ...] bash "$BIN" [--parent <ref>]
  env PATH="$SHIM_PATH" "$@" >/dev/null 2>"$ERR" || true
}

# ── Test: no PR, no config → default branch ─────────────────────────────────

rc=0; resolve bash "$BIN" || rc=$?
assert "default fallback exits 0" test "$rc" -eq 0
assert "default fallback: BASE is the default branch" test "$BASE" = main
assert "default fallback: REF prefers the remote-tracking ref" test "$REF" = origin/main
assert "default fallback: SOURCE" test "$SOURCE" = default
assert "default fallback: PR is empty" test -z "$PR"
assert "default fallback: DEFAULT" test "$DEFAULT" = main
assert "default fallback: NOTES is empty" test -z "$NOTES"

# ── Test: the open PR's baseRefName wins (the incident signal) ───────────────

rc=0; resolve GH_TSV=$'parent\t42' bash "$BIN" || rc=$?
assert "PR tier exits 0" test "$rc" -eq 0
assert "PR tier: SOURCE" test "$SOURCE" = pr
assert "PR tier: BASE is bare" test "$BASE" = parent
assert "PR tier: REF is the remote-tracking ref" test "$REF" = origin/parent
assert "PR tier: PR carries the number" test "$PR" = 42
assert "PR tier: PR_HEAD is the local branch" test "$PR_HEAD" = child
assert "PR tier: DEFAULT still reports the default branch" test "$DEFAULT" = main
assert "PR tier: NOTES is empty on a clean resolution" test -z "$NOTES"

helper_stderr GH_TSV=$'parent\t42' bash "$BIN"
assert "PR tier: resolution note on stderr names the base" grep -q parent "$ERR"

# ── Test: a PR targeting the default branch stays SOURCE=pr ─────────────────

rc=0; resolve GH_TSV=$'main\t43' bash "$BIN" || rc=$?
assert "PR-to-default exits 0" test "$rc" -eq 0
assert "PR-to-default: SOURCE stays pr" test "$SOURCE" = pr
assert "PR-to-default: BASE is the default branch" test "$BASE" = main
assert "PR-to-default: PR carries the number" test "$PR" = 43
assert "PR-to-default: callers compute stacked=false" test "$BASE" = "$DEFAULT"

# ── Test: PR base with no local ref falls through with a fetch hint ─────────

rc=0; resolve GH_TSV=$'nosuchbase\t44' bash "$BIN" || rc=$?
assert "unresolvable PR base exits 0" test "$rc" -eq 0
assert "unresolvable PR base falls through to default" test "$SOURCE" = default
assert "unresolvable PR base: BASE is the default branch" test "$BASE" = main
assert "unresolvable PR base: PR stays empty" test -z "$PR"
assert "unresolvable PR base: PR_HEAD stays empty" test -z "$PR_HEAD"
HINT='git fetch origin "+refs/heads/*:refs/remotes/origin/*"'
assert "unresolvable PR base: NOTES carries the fetch hint" notes_contain "run '$HINT' and retry"

helper_stderr GH_TSV=$'nosuchbase\t44' bash "$BIN"
assert "unresolvable PR base: fetch hint on stderr" grep -qF "run '$HINT'" "$ERR"

# ── Test: the fetch command in NOTES fetches only origin's branch ─────────────

git config branch.child.parent nosuchbase
rc=0; resolve bash "$BIN" || rc=$?
assert "unresolvable recorded parent: NOTES carries the fetch hint" notes_contain "(no such ref; try '$HINT')"
git config --unset branch.child.parent

# A full-ref source such as refs/heads/release also matches origin's
# refs/heads/refs/heads/release when refs/heads/release is absent. Git reads a
# "+" at the start of a refspec as its force flag. origin also has the branch
# that the rest of +plus names. The clone's remote.origin.fetch names only
# main, as a --single-branch clone's does.
PARENT_SHA=$(git -C "$UPSTREAM" rev-parse refs/heads/parent)
git -C "$UPSTREAM" update-ref refs/heads/refs/heads/release "$M1_SHA"
git -C "$UPSTREAM" update-ref refs/heads/plus "$M1_SHA"
git -C "$UPSTREAM" update-ref refs/heads/+plus "$PARENT_SHA"
git config remote.origin.fetch +refs/heads/main:refs/remotes/origin/main
hint_shells=(bash)
command -v zsh >/dev/null 2>&1 && hint_shells+=(zsh)
for sh in "${hint_shells[@]}"; do
  git update-ref -d refs/remotes/origin/+plus 2>/dev/null || true
  "$sh" -c "$HINT" >/dev/null 2>&1 || true
  check_eq "fetch hint in $sh: a branch absent on origin gets no tracking ref" \
    "$(git rev-parse --verify --quiet refs/remotes/origin/release || true)" ""
  check_eq "fetch hint in $sh: a branch whose name starts with + gets its own commit" \
    "$(git rev-parse --verify --quiet refs/remotes/origin/+plus || true)" "$PARENT_SHA"
done
git config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
git -C "$UPSTREAM" update-ref -d refs/heads/refs/heads/release
git -C "$UPSTREAM" update-ref -d refs/heads/plus
git -C "$UPSTREAM" update-ref -d refs/heads/+plus
git fetch -q --prune origin

# ── Test: gh failing warns; gh absent is silent ──────────────────────────────

rc=0; resolve GH_RC=1 bash "$BIN" || rc=$?
assert "failing gh exits 0" test "$rc" -eq 0
assert "failing gh degrades to default" test "$SOURCE" = default
assert "failing gh: NOTES carries the warning" notes_contain 'could not check GitHub'

rm -f "$TESTTMP/bin/gh"
rc=0; resolve bash "$BIN" || rc=$?
assert "absent gh exits 0" test "$rc" -eq 0
assert "absent gh resolves to default" test "$SOURCE" = default
assert "absent gh: NOTES is empty" test -z "$NOTES"

helper_stderr bash "$BIN"
assert "absent gh stays silent on stderr" test ! -s "$ERR"
make_shim

# ── Test: two degradations accumulate in NOTES ────────────────────────────────

git config branch.child.parent child
rc=0; resolve GH_RC=1 bash "$BIN" || rc=$?
assert "two degradations: exits 0" test "$rc" -eq 0
assert "two degradations: gh warning present" notes_contain 'could not check GitHub'
assert "two degradations: config rejection present" notes_contain 'it is the current branch'
git config --unset branch.child.parent

# ── Test: git config branch.<name>.parent tier ───────────────────────────────

git config branch.child.parent parent

rc=0; resolve bash "$BIN" || rc=$?
assert "config tier exits 0" test "$rc" -eq 0
assert "config tier: SOURCE" test "$SOURCE" = config
assert "config tier: BASE is bare" test "$BASE" = parent
assert "config tier: REF is the remote-tracking ref" test "$REF" = origin/parent
git config --unset branch.child.parent

# ── Test: origin/-prefixed candidates vet by their bare name ─────────────────

git config branch.child.parent origin/parent
rc=0; resolve bash "$BIN" || rc=$?
assert "origin-prefixed parent is accepted" test "$SOURCE" = config
assert "origin-prefixed parent: BASE is bare" test "$BASE" = parent
assert "origin-prefixed parent: REF" test "$REF" = origin/parent
git config --unset branch.child.parent

git config branch.child.parent origin/child
rc=0; resolve bash "$BIN" || rc=$?
assert "origin-prefixed self-parent is rejected" test "$SOURCE" = default
assert "origin-prefixed self-parent: NOTES records the rejection" notes_contain 'it is the current branch'
git config --unset branch.child.parent

# ── Test: rewritten parent (merge-base collapses to the default's) ───────────

# A "rewritten" parent shares no history with child beyond origin/main's tip,
# so merge-base(HEAD, it) equals merge-base(HEAD, origin/main) and the
# candidate must be rejected as not narrowing.
git checkout -q -b rewritten-parent origin/main
echo r1 > r1
git add r1
git commit -qm r1
git checkout -q child
git config branch.child.parent rewritten-parent

rc=0; resolve bash "$BIN" || rc=$?
assert "rewritten parent exits 0" test "$rc" -eq 0
assert "rewritten parent is rejected: SOURCE=default" test "$SOURCE" = default
assert "rewritten parent is rejected: BASE is the default branch" test "$BASE" = main
assert "rewritten parent: NOTES records the rejection" notes_contain 'does not narrow'
git config --unset branch.child.parent

# ── Test: parent forked from older trunk (wider than trunk) ──────────────────

# merge-base(HEAD, stale-fork) = m1 sits behind merge-base(HEAD, origin/main)
# = m2: the merge-bases differ, so a bare equality check would accept it, yet
# the candidate widens the range to include trunk commits.
git branch stale-fork "$M1_SHA"
git config branch.child.parent stale-fork

rc=0; resolve bash "$BIN" || rc=$?
assert "older-trunk fork exits 0" test "$rc" -eq 0
assert "older-trunk fork is rejected: SOURCE=default" test "$SOURCE" = default
assert "older-trunk fork: NOTES records the rejection" notes_contain 'does not narrow'
git config --unset branch.child.parent

# ── Test: parent advanced beyond the fork point → accepted, with a note ──────

# New commit on the upstream parent (review feedback the child has not rebased
# onto): tip-ancestry now fails, but the merge-base still strictly narrows, so
# the candidate must be accepted and the fact reported via NOTES.
git -C "$UPSTREAM" checkout -q parent
up_commit p3
git -C "$UPSTREAM" checkout -q main
git fetch -q origin

git config branch.child.parent parent
rc=0; resolve bash "$BIN" || rc=$?
assert "advanced parent exits 0" test "$rc" -eq 0
assert "advanced parent is still accepted" test "$SOURCE" = config
assert "advanced parent: BASE" test "$BASE" = parent
assert "advanced parent: REF" test "$REF" = origin/parent
assert "advanced parent: NOTES flags the non-ancestor base" notes_contain 'not an ancestor'
git config --unset branch.child.parent

# ── Test: --parent override ───────────────────────────────────────────────────

# The override outranks an available PR answer.
rc=0; resolve GH_TSV=$'main\t45' bash "$BIN" --parent origin/parent || rc=$?
assert "override exits 0" test "$rc" -eq 0
assert "override beats the PR tier" test "$SOURCE" = override
assert "override: BASE is bare" test "$BASE" = parent
assert "override: REF keeps the remote-tracking form" test "$REF" = origin/parent
assert "override: PR is empty" test -z "$PR"

# A bare spelling that names an existing local branch stays local, even when a
# remote-tracking ref of the same name exists.
git branch parent origin/parent~1
rc=0; resolve bash "$BIN" --parent parent || rc=$?
assert "local-branch override exits 0" test "$rc" -eq 0
assert "local-branch override is honored as spelled" test "$REF" = parent
assert "local-branch override: BASE" test "$BASE" = parent
git branch -D parent >/dev/null

# Unresolvable override: exit 1 with empty stdout, so eval'ing it is a no-op.
rc=0
out=$(run_bounded 10 env PATH="$SHIM_PATH" bash "$BIN" --parent nonexistent) || rc=$?
assert "unresolvable override exits 1" test "$rc" -eq 1
assert "unresolvable override prints nothing" test -z "$out"

# ── Test: bad arguments exit 2 with empty stdout ──────────────────────────────

rc=0
out=$(run_bounded 10 env PATH="$SHIM_PATH" bash "$BIN" --bogus) || rc=$?
assert "unknown argument exits 2" test "$rc" -eq 2
assert "unknown argument prints nothing" test -z "$out"

rc=0
out=$(run_bounded 10 env PATH="$SHIM_PATH" bash "$BIN" --parent) || rc=$?
assert "valueless --parent exits 2" test "$rc" -eq 2
assert "valueless --parent prints nothing" test -z "$out"

# A non-narrowing override is honored (the human said so), with a note.
rc=0; resolve bash "$BIN" --parent stale-fork || rc=$?
assert "non-narrowing override exits 0" test "$rc" -eq 0
assert "non-narrowing override is honored" test "$SOURCE" = override
assert "non-narrowing override: BASE" test "$BASE" = stale-fork
assert "non-narrowing override: NOTES stays empty (explicit override)" test -z "$NOTES"

helper_stderr bash "$BIN" --parent stale-fork
assert "non-narrowing override: note on stderr" grep -q proceeding "$ERR"

# ── Test: the PR lookup falls back to the upstream name on origin ───────────

# The clone's child tracks origin/child. Each case points the upstream
# somewhere else and restores it afterwards.
PRS="$TESTTMP/prs"
printf '%s\t%s\t%s\n' security/foo parent 50 parent main 10 main parent 60 > "$PRS.nolocal"
{ printf 'child\tparent\t42\n'; cat "$PRS.nolocal"; } > "$PRS"
set_upstream() {  # $1 = remote, $2 = merge ref
  git config branch.child.remote "$1"
  git config branch.child.merge "$2"
}
queried_heads >/dev/null

set_upstream origin refs/heads/security/foo
rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
assert "renamed branch: exits 0" test "$rc" -eq 0
check_eq "renamed branch: queries the local name, then the upstream" "$(queried_heads)" child,security/foo
assert "renamed branch: SOURCE" test "$SOURCE" = pr
assert "renamed branch: BASE comes from the upstream's PR" test "$BASE" = parent
assert "renamed branch: PR" test "$PR" = 50
assert "renamed branch: PR_HEAD is the upstream name" test "$PR_HEAD" = security/foo
assert "renamed branch: NOTES names the upstream" notes_contain "through the upstream branch 'security/foo'"

rc=0; resolve GH_PRS="$PRS" bash "$BIN" || rc=$?
assert "both names have a PR: the local name wins" test "$PR" = 42
check_eq "both names have a PR: only the local name is queried" "$(queried_heads)" child
assert_not "both names have a PR: no upstream note" notes_contain 'through the upstream'

rc=0; resolve GH_RC=1 bash "$BIN" || rc=$?
check_eq "failing gh with an upstream: one query" "$(queried_heads)" child
assert "failing gh with an upstream: NOTES carries the warning" notes_contain 'could not check GitHub'
assert_not "failing gh with an upstream: no upstream note" notes_contain 'through the upstream'

rc=0; resolve GH_RC_HEAD=security/foo GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
check_eq "failing upstream lookup: both names are queried" "$(queried_heads)" child,security/foo
assert "failing upstream lookup: NOTES carries the warning" notes_contain 'could not check GitHub'
assert "failing upstream lookup: falls back to default" test "$SOURCE" = default
assert "failing upstream lookup: PR_HEAD is empty" test -z "$PR_HEAD"

rc=0; resolve bash "$BIN" || rc=$?
check_eq "neither name has a PR: both are queried" "$(queried_heads)" child,security/foo
assert "neither name has a PR: falls back to default" test "$SOURCE" = default
assert "neither name has a PR: NOTES is empty" test -z "$NOTES"
assert "neither name has a PR: PR_HEAD is empty" test -z "$PR_HEAD"

# `gh pr list --head` also returns a fork's PR from a branch of the same name.
# The clone's origin is $UPSTREAM, so its owner is the directory above it.
ORIGIN_OWNER=$(basename "$TESTTMP")
pr_json() {  # $1 = head, $2 = head owner, $3 = base, $4 = number, $5 = head repository name
  printf '{"headRefName":"%s","headRepositoryOwner":{"login":"%s"},"baseRefName":"%s","number":%s,"headRepository":{"name":"%s"}}' \
    "$1" "$2" "$3" "$4" "${5:-upstream}"
}
rc=0; resolve GH_JSON="[$(pr_json security/foo someone-else main 99),$(pr_json security/foo "$ORIGIN_OWNER" parent 50)]" bash "$BIN" || rc=$?
assert "fork PR listed first: PR is origin's" test "$PR" = 50
assert "fork PR listed first: BASE is origin's PR base" test "$BASE" = parent
assert "fork PR listed first: PR_HEAD" test "$PR_HEAD" = security/foo

rc=0; resolve GH_JSON="[$(pr_json security/foo someone-else parent 99)]" bash "$BIN" || rc=$?
assert "only a fork has the upstream name: no PR" test -z "$PR"
assert "only a fork has the upstream name: falls back to default" test "$SOURCE" = default
assert "only a fork has the upstream name: PR_HEAD is empty" test -z "$PR_HEAD"

rc=0; resolve GH_JSON="[$(pr_json security/foo "$(tr '[:lower:]' '[:upper:]' <<<"$ORIGIN_OWNER")" parent 50)]" bash "$BIN" || rc=$?
assert "origin's owner in another case: PR" test "$PR" = 50
queried_heads >/dev/null

# A fork's PR from a branch with the local name does not hide origin's PR.
rc=0; resolve GH_JSON="[$(pr_json child someone-else main 99),$(pr_json security/foo "$ORIGIN_OWNER" parent 50)]" bash "$BIN" || rc=$?
check_eq "fork has the local name: the upstream is queried" "$(queried_heads)" child,security/foo
assert "fork has the local name: PR is origin's upstream PR" test "$PR" = 50
assert "fork has the local name: PR_HEAD" test "$PR_HEAD" = security/foo
assert "fork has the local name: NOTES names the upstream" notes_contain "through the upstream branch 'security/foo'"

rc=0; resolve GH_JSON="[$(pr_json child someone-else main 99),$(pr_json child "$ORIGIN_OWNER" parent 51),$(pr_json security/foo "$ORIGIN_OWNER" main 50)]" bash "$BIN" || rc=$?
check_eq "fork and origin have the local name: only the local name is queried" "$(queried_heads)" child
assert "fork and origin have the local name: PR is origin's" test "$PR" = 51
assert "fork and origin have the local name: PR_HEAD" test "$PR_HEAD" = child

rc=0; resolve GH_JSON="[$(pr_json child someone-else main 99),$(pr_json security/foo someone-else main 98)]" bash "$BIN" || rc=$?
assert "only forks have either name: the local name's PR is taken" test "$PR" = 99
assert "only forks have either name: PR_HEAD" test "$PR_HEAD" = child
assert "only forks have either name: NOTES is empty" test -z "$NOTES"

rc=0; resolve GH_RC_HEAD=security/foo GH_JSON="[$(pr_json child someone-else parent 99)]" bash "$BIN" || rc=$?
assert "fork has the local name, upstream lookup fails: no PR" test -z "$PR"
assert "fork has the local name, upstream lookup fails: NOTES carries the warning" notes_contain 'could not check GitHub'

# A push goes to origin's push URL, so that URL names the owner of the PR's
# head repository.
git remote set-url --push origin "$TESTTMP/pusher/repo.git"
rc=0; resolve GH_JSON="[$(pr_json security/foo "$ORIGIN_OWNER" main 99),$(pr_json security/foo pusher parent 50 repo)]" bash "$BIN" || rc=$?
assert "push URL has another owner: PR is the push owner's" test "$PR" = 50
rc=0; resolve GH_JSON="[$(pr_json security/foo "$ORIGIN_OWNER" main 99)]" bash "$BIN" || rc=$?
assert "push URL has another owner: the fetch owner's PR is not taken" test -z "$PR"
git config --unset remote.origin.pushurl
queried_heads >/dev/null

# The fetch and push URLs name two repositories of one owner.
git remote set-url --push origin "$TESTTMP/destination.git"
rc=0; resolve GH_JSON="[$(pr_json security/foo "$ORIGIN_OWNER" main 99),$(pr_json security/foo "$ORIGIN_OWNER" parent 50 destination)]" bash "$BIN" || rc=$?
assert "push URL names another repository: PR is in the push repository" test "$PR" = 50
rc=0; resolve GH_JSON="[$(pr_json security/foo "$ORIGIN_OWNER" main 99)]" bash "$BIN" || rc=$?
assert "push URL names another repository: the fetch repository's PR is not taken" test -z "$PR"
git config --unset remote.origin.pushurl
queried_heads >/dev/null

git remote set-url --push origin "git@github.com:$ORIGIN_OWNER/upstream.git"
rc=0; resolve GH_JSON="[$(pr_json security/foo "$ORIGIN_OWNER" parent 50)]" bash "$BIN" || rc=$?
assert "scp push URL: PR is origin's upstream PR" test "$PR" = 50
git config --unset remote.origin.pushurl
queried_heads >/dev/null

git remote set-url origin 'https://example.com/no owner/repo.git'
rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
check_eq "origin's URL shows no owner: only the local name is queried" "$(queried_heads)" child
assert "origin's URL shows no owner: falls back to default" test "$SOURCE" = default
git remote set-url origin "$UPSTREAM"

set_upstream fork refs/heads/security/foo
rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
check_eq "upstream on another remote: only the local name is queried" "$(queried_heads)" child
assert "upstream on another remote: falls back to default" test "$SOURCE" = default

set_upstream origin refs/heads/main
rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
check_eq "upstream is the default branch: only the local name is queried" "$(queried_heads)" child
assert "upstream is the default branch: falls back to default" test "$SOURCE" = default
assert "upstream is the default branch: NOTES is empty" test -z "$NOTES"

# Git shortens the target of origin/HEAD to remotes/origin/main when a local
# branch is named origin/main.
git update-ref refs/heads/origin/main refs/remotes/origin/main
rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
check_eq "upstream is the default branch, local origin/main exists: only the local name is queried" "$(queried_heads)" child
assert "upstream is the default branch, local origin/main exists: its PR is not taken" test -z "$PR"
git update-ref -d refs/heads/origin/main

# The default branch is itself named remotes/origin/main, and main is another
# branch that has a PR.
git update-ref refs/remotes/origin/remotes/origin/main refs/remotes/origin/main
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/remotes/origin/main
rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
check_eq "default is named remotes/origin/main, upstream is main: the upstream is queried" "$(queried_heads)" child,main
assert "default is named remotes/origin/main, upstream is main: PR" test "$PR" = 60
set_upstream origin refs/heads/remotes/origin/main
rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
check_eq "default is named remotes/origin/main, upstream is the default: only the local name is queried" "$(queried_heads)" child
git update-ref -d refs/remotes/origin/remotes/origin/main

set_upstream origin refs/heads/main
git symbolic-ref --delete refs/remotes/origin/HEAD
rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
check_eq "upstream is the default branch, origin/HEAD is unset: only the local name is queried" "$(queried_heads)" child
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main

# A tag has the branch's name. Git then shortens HEAD to heads/child.
git tag child origin/main
set_upstream origin refs/heads/child
rc=0; resolve GH_PRS="$PRS" bash "$BIN" || rc=$?
check_eq "tag named like the branch: the branch name is queried" "$(queried_heads)" child
assert "tag named like the branch: PR" test "$PR" = 42
assert "tag named like the branch: PR_HEAD" test "$PR_HEAD" = child
set_upstream origin refs/heads/security/foo
rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
check_eq "tag named like the branch: the upstream is read from the branch's config" "$(queried_heads)" child,security/foo
assert "tag named like the branch: the upstream's PR" test "$PR" = 50
git config branch.child.parent parent
rc=0; resolve bash "$BIN" || rc=$?
assert "tag named like the branch: the recorded parent is read" test "$SOURCE" = config
git config --unset branch.child.parent
git tag -d child >/dev/null
queried_heads >/dev/null

# A child created with --track from a stacked parent: the parent's PR answers.
set_upstream origin refs/heads/parent
rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
check_eq "tracked stacked parent: queries the parent's name" "$(queried_heads)" child,parent
assert "tracked stacked parent: takes the parent PR's base" test "$BASE" = main
assert "tracked stacked parent: PR" test "$PR" = 10
assert "tracked stacked parent: NOTES asks to confirm" notes_contain "confirm origin/parent is this branch's PR branch"

# tree-me records the parent, and git sets the parent as the upstream. The
# upstream lookup skips it, so the config tier answers.
for recorded in parent origin/parent; do
  git config branch.child.parent "$recorded"
  rc=0; resolve GH_PRS="$PRS.nolocal" bash "$BIN" || rc=$?
  check_eq "upstream is the recorded parent ($recorded): only the local name is queried" "$(queried_heads)" child
  assert "upstream is the recorded parent ($recorded): SOURCE" test "$SOURCE" = config
  assert "upstream is the recorded parent ($recorded): BASE" test "$BASE" = parent
  assert_not "upstream is the recorded parent ($recorded): no upstream note" notes_contain 'through the upstream'
  git config --unset branch.child.parent
done

# tree-me records a parent branch that is itself named origin/topic under that
# full name.
git update-ref refs/remotes/origin/origin/topic origin/parent
set_upstream origin refs/heads/origin/topic
git config branch.child.parent origin/topic
printf 'origin/topic\tmain\t77\n' > "$PRS.prefixed"
rc=0; resolve GH_PRS="$PRS.prefixed" bash "$BIN" || rc=$?
check_eq "recorded parent named origin/topic: only the local name is queried" "$(queried_heads)" child
assert "recorded parent named origin/topic: its PR is not taken" test -z "$PR"
git config --unset branch.child.parent
git update-ref -d refs/remotes/origin/origin/topic

set_upstream origin refs/heads/child

# ── Test: detached HEAD skips every branch-keyed tier ─────────────────────────

git checkout -q --detach
rc=0; resolve GH_TSV=$'parent\t99' bash "$BIN" || rc=$?
assert "detached HEAD exits 0" test "$rc" -eq 0
assert "detached HEAD ignores the PR answer" test "$SOURCE" = default
assert "detached HEAD: BASE is the default branch" test "$BASE" = main
git checkout -q child

# ── Test: --branch resolves the named branch, not the checked-out one ────────

# child-base is an ancestor of child and not of rewritten-parent. Each check
# below gives another answer when the helper reads HEAD in place of child.
git branch child-base child~1
git checkout -q rewritten-parent
queried_heads >/dev/null

printf 'child\tchild-base\t42\n' > "$PRS.branch"
rc=0; resolve GH_PRS="$PRS.branch" bash "$BIN" --branch child || rc=$?
assert "--branch: exits 0" test "$rc" -eq 0
check_eq "--branch: the named branch is queried" "$(queried_heads)" child
assert "--branch: PR" test "$PR" = 42
assert "--branch: PR_HEAD" test "$PR_HEAD" = child
assert "--branch: BASE" test "$BASE" = child-base
assert "--branch: the ancestor check reads the named branch" test -z "$NOTES"

git config branch.child.parent child-base
rc=0; resolve bash "$BIN" --branch=child || rc=$?
assert "--branch=: exits 0" test "$rc" -eq 0
assert "--branch=: the recorded parent narrows against the named branch" test "$SOURCE" = config
assert "--branch=: BASE" test "$BASE" = child-base
git config --unset branch.child.parent

rc=0; resolve bash "$BIN" --branch child --parent child-base || rc=$?
assert "--branch with --parent: exits 0" test "$rc" -eq 0
assert "--branch with --parent: SOURCE" test "$SOURCE" = override
helper_stderr bash "$BIN" --branch child --parent child-base
assert_not "--branch with --parent: the override narrows against the named branch" grep -q proceeding "$ERR"

queried_heads >/dev/null
git checkout -q --detach
rc=0; resolve GH_PRS="$PRS.branch" bash "$BIN" --branch child || rc=$?
check_eq "--branch on a detached HEAD: the named branch is queried" "$(queried_heads)" child
assert "--branch on a detached HEAD: PR" test "$PR" = 42

# A tag is not a branch.
git tag only-a-tag child
for bad in nosuch only-a-tag 'child~1'; do
  rc=0
  out=$(run_bounded 10 env PATH="$SHIM_PATH" bash "$BIN" --branch "$bad") || rc=$?
  assert "--branch $bad: exits 1" test "$rc" -eq 1
  assert "--branch $bad: prints nothing" test -z "$out"
done
git tag -d only-a-tag >/dev/null

rc=0
out=$(run_bounded 10 env PATH="$SHIM_PATH" bash "$BIN" --branch) || rc=$?
assert "valueless --branch exits 2" test "$rc" -eq 2
assert "valueless --branch prints nothing" test -z "$out"

rc=0
out=$(run_bounded 10 env PATH="$SHIM_PATH" bash "$BIN" --branch '') || rc=$?
assert "empty --branch exits 2" test "$rc" -eq 2
assert "empty --branch prints nothing" test -z "$out"

git checkout -q child
git branch -D child-base >/dev/null
queried_heads >/dev/null

# ── Test: stdout is exactly the seven contract keys, in order ────────────────

# On a stacked resolution the notes go to stderr and NOTES; stdout must stay
# exactly the seven eval-safe assignments.
out=$(run_bounded 10 env PATH="$SHIM_PATH" GH_TSV=$'parent\t42' bash "$BIN") || true
assert "stdout has exactly seven lines" \
  test "$(printf '%s\n' "$out" | wc -l | tr -d '[:space:]')" -eq 7
assert "stdout keys and order match the contract" \
  test "$(printf '%s\n' "$out" | cut -d= -f1 | paste -sd, -)" = "BASE,REF,SOURCE,PR,PR_HEAD,DEFAULT,NOTES"

# ── Test: GIT_PR_BASE_TIMEOUT bounds a hung gh ───────────────────────────────

rc=0; resolve GIT_PR_BASE_TIMEOUT=1 GH_SLEEP=3 bash "$BIN" || rc=$?
assert "hung gh exits 0" test "$rc" -eq 0
assert "hung gh degrades to default" test "$SOURCE" = default
assert "hung gh: NOTES carries the warning" notes_contain 'could not check GitHub'

# ── Results ──────────────────────────────────────────────────────────────────

print_results
