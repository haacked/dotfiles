#!/usr/bin/env bash
# Tests for sync-check.sh.
#
# Usage: test-sync-check.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="${SCRIPT_DIR}/../sync-check.sh"

TESTTMP="$(mktemp -d)"
TESTTMP="$(cd "${TESTTMP}" && pwd -P)"
trap 'rm -rf "${TESTTMP}"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

# shellcheck source=ai/skills/sync-branch/scripts/tests/lib.sh
source "${SCRIPT_DIR}/../../../sync-branch/scripts/tests/lib.sh"

# The shared stub knows no `gh pr view`, and git-pr-base.sh reads other fields
# of `gh pr list` than it prints. This wrapper answers both and passes the rest on.
mv "${TESTTMP}/bin/gh" "${TESTTMP}/bin/gh-shared"
cat >"${TESTTMP}/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [[ "$1 $2" == "pr view" ]]; then
    [[ -n "${STUB_VIEW-OPEN true}" ]] || exit 1
    echo "${STUB_VIEW-OPEN true}"
    exit 0
fi
if [[ "$1 $2" == "pr list" && " $* " == *" --head "* && " $* " == *" --jq "* ]]; then
    [[ -z "${STUB_FAIL_PR_BASE:-}" ]] || exit 1
    printf '%s\t%s\t\n' "${STUB_BASE-main}" 7
    exit 0
fi
exec "$(dirname "$0")/gh-shared" "$@"
STUB
chmod +x "${TESTTMP}/bin/gh"

pr_json() {
    printf '[{"number":%s,"author":{"login":"me"},"baseRefName":"%s"}]' "$1" "${2:-main}"
}

build_template() {
    local dir="${TESTTMP}/template"
    mkdir -p "$dir/github.com/acme"
    git init -q --bare -b main "$dir/github.com/acme/origin.git"
    git clone -q "$dir/github.com/acme/origin.git" "$dir/work" 2>/dev/null
    cd "$dir/work"
    git config user.name "Me Myself"
    git config user.email "me@example.com"
    git config commit.gpgsign false
    commit_file app.txt "$(seq 30)"
    git_quiet push origin HEAD:main
    git_quiet remote set-head origin main
    git_quiet fetch origin
    git checkout -q -b feature
    sed_commit 's/^20$/twenty/' "one"
    sed_commit 's/^21$/    twenty-one/' "two"
    git_quiet push -u origin feature
}

# new_repo -> a pushed feature branch two commits ahead of main, with a 30-line file on main.
new_repo() {
    local dir
    dir=$(mktemp -d "${TESTTMP}/repo.XXXXXX")
    cp -R "${TESTTMP}/template/." "$dir"
    cd "$dir/work"
    git remote set-url origin "$dir/github.com/acme/origin.git"
    before=$(git rev-parse HEAD)
    : >"$GITHUB_ACCOUNTS_FILE"
    export STUB_CHILDREN_DIR="$dir/children"
    STUB_PR_JSON=$(pr_json 7)
    export STUB_PR_JSON
}

sed_commit() {
    sed "$1" app.txt >app.new
    mv app.new app.txt
    git add app.txt
    git_quiet commit -m "$2"
}

# advance_main <sed-script> -> pushes a commit to main from another checkout state.
advance_main() {
    git checkout -q main
    sed_commit "$1" "base work"
    git_quiet push origin main
    git checkout -q feature
}

squash() {
    git reset -q --soft "$(git merge-base HEAD origin/main)"
    git_quiet commit -m "squashed"
}

check() {
    rc=0
    out=$("$CHECK" "$@" 2>"${TESTTMP}/err") || rc=$?
}

field() {
    jq -r "$1" <<<"$out"
}

assert_ineligible() {
    check eligible 7
    assert_eq "$1: exit code" 0 "$rc"
    assert_eq "$1: eligible" false "$(field .eligible)"
    assert_contains "$1: reason" "$2" "$(field '.reasons | join("; ")')"
    assert_eq "$1: one reason" 1 "$(field '.reasons | length')"
}

build_template
echo "== eligible =="
new_repo
check eligible 7
assert_eq "draft with two commits: eligible" true "$(field .eligible)"
assert_eq "draft with two commits: ref" origin/main "$(field .ref)"
assert_eq "draft with two commits: head" "$before" "$(field .head)"

STUB_VIEW="OPEN false" assert_ineligible "ready PR" "already ready for review"
STUB_VIEW="CLOSED true" assert_ineligible "closed PR" "not open"
STUB_VIEW="" assert_ineligible "unreadable PR" "could not read PR #7"
STUB_PR_JSON=$(pr_json 8) assert_ineligible "another PR" "is #8, not #7"
STUB_REVIEWS_JSON='[{"state":"COMMENTED","user":{"login":"alice","type":"User"}}]' assert_ineligible "human review" "reviews from alice"
STUB_FAIL=api assert_ineligible "unreadable reviews" "could not read the reviews"
STUB_FAIL_PR_BASE=1 assert_ineligible "uncertain base" "the base branch is uncertain"

new_repo
stub_children feature "[$(pr_row 9 child)]"
assert_ineligible "stacked child" "#9"

new_repo
git_quiet commit --allow-empty -m "theirs" --author "Alice <alice>"
assert_ineligible "another author" "commits from alice"

new_repo
echo dirty >>app.txt
assert_ineligible "dirty tree" "uncommitted changes"

new_repo
git_quiet push origin main:parent
git_quiet fetch origin
STUB_BASE=parent STUB_PR_JSON=$(pr_json 7 parent) assert_ineligible "stacked on another branch" "stacked on parent"

new_repo
git config branch.feature.merge refs/heads/other
git_quiet push origin feature:other
check eligible 7
assert_eq "another remote branch: eligible" false "$(field .eligible)"
assert_contains "another remote branch: reason" "pushes to origin/other" "$(field '.reasons | join("; ")')"

new_repo
git remote set-url origin "${TESTTMP}/missing/acme/origin.git"
check eligible 7
assert_eq "unreachable origin: eligible" false "$(field .eligible)"
assert_contains "unreachable origin: reason" "could not fetch main" "$(field '.reasons | join("; ")')"
check compare origin/main "$before"
assert_eq "unreachable origin: compare exit code" 1 "$rc"

new_repo
squash
git_quiet push --force-with-lease origin feature
assert_ineligible "one commit on the current base" "already at most one commit"
# The base moves in another clone, because a push from this one would update origin/main here.
git clone -q "$(git remote get-url origin)" ../upstream
(
    cd ../upstream
    git config user.name "Me Myself"
    git config user.email "me@example.com"
    commit_file base.txt
    git_quiet push origin main
)
check eligible 7
assert_eq "one commit behind the base: eligible" true "$(field .eligible)"

echo "== compare =="
new_repo
squash
check compare origin/main "$before"
assert_eq "squash: same" true "$(field .same)"
assert_eq "squash before the push: pushed" false "$(field .pushed)"
git_quiet push --force-with-lease origin feature
check compare origin/main "$before"
assert_eq "squash after the push: pushed" true "$(field .pushed)"
git clone -q --branch feature "$(git remote get-url origin)" ../other
(
    cd ../other
    git config user.name bot
    git config user.email "bot[bot]@example.com"
    commit_file snapshot.txt
    git_quiet push origin feature
)
check compare origin/main "$before"
assert_eq "bot commit on top of the push: pushed" true "$(field .pushed)"
assert_eq "bot commit on top of the push: same" true "$(field .same)"

new_repo
squash
git_quiet push --force-with-lease origin feature
git_quiet commit --amend -m "reworded"
check compare origin/main "$before"
assert_eq "reworded after the push: same" true "$(field .same)"
assert_eq "reworded after the push: pushed" false "$(field .pushed)"
assert_eq "reworded after the push: undoable" false "$(field .undoable)"

new_repo
sed_commit 's/^22$/twenty-two/' "unpushed fix"
before=$(git rev-parse HEAD)
advance_main 's/^20$/conflict/'
squash
rebase_rc=0
git_quiet rebase origin/main || rebase_rc=1
assert_eq "conflicting rebase stops" 1 "$rebase_rc"
git_quiet rebase --abort
check compare origin/main "$before"
assert_eq "aborted rebase: same" true "$(field .same)"
assert_eq "aborted rebase: pushed" false "$(field .pushed)"
assert_eq "aborted rebase: undoable" true "$(field .undoable)"
git_quiet reset --keep "$before"
push_rc=0
git_quiet push || push_rc=1
assert_eq "plain push after the undo" 0 "$push_rc"
assert_eq "origin holds the unsquashed commits" "$before" "$(origin_sha feature)"

new_repo
git reset -q --soft "$(git merge-base HEAD origin/main)"
check compare origin/main "$before"
assert_eq "squash without its commit: pushed" false "$(field .pushed)"
assert_eq "squash without its commit: undoable" true "$(field .undoable)"
echo stray >stray.txt
check compare origin/main "$before"
assert_eq "untracked file: undoable" false "$(field .undoable)"
rm stray.txt
echo edit >>app.txt
check compare origin/main "$before"
assert_eq "unstaged edit: undoable" false "$(field .undoable)"
git add app.txt
check compare origin/main "$before"
assert_eq "staged edit: undoable" false "$(field .undoable)"
git_quiet restore --source "$before" --staged --worktree app.txt
git_quiet reset --keep "$before"
assert_eq "undo restores HEAD" "$before" "$(git rev-parse HEAD)"
assert_eq "undo leaves a clean tree" "" "$(git status --porcelain)"

new_repo
squash
sed_commit 's/^25$/other/' "another change"
check compare origin/main "$before"
assert_eq "another commit: undoable" false "$(field .undoable)"

new_repo
advance_main '18s/.*/eighteen/
1i\
zero
'
squash
git_quiet rebase origin/main
check compare origin/main "$before"
assert_eq "clean rebase that shifts lines: same" true "$(field .same)"
sed_commit 's/^    twenty-one$/  twenty-one/' "reindent"
check compare origin/main "$before"
assert_eq "indentation change: same" false "$(field .same)"

new_repo
advance_main 's/^20$/twenty/'
git_quiet rebase origin/main
check compare origin/main "$before"
assert_eq "base already has part of the change: same" false "$(field .same)"

new_repo
printf 'a\0b' >blob.bin
git add blob.bin
git_quiet commit -m "binary"
before=$(git rev-parse HEAD)
squash
check compare origin/main "$before"
assert_eq "same binary: same" true "$(field .same)"
printf 'a\0c' >blob.bin
git add blob.bin
git_quiet commit -m "binary edit"
check compare origin/main "$before"
assert_eq "changed binary: same" false "$(field .same)"

new_repo
chmod +x app.txt
git add app.txt
git_quiet commit -m "mode"
check compare origin/main "$before"
assert_eq "mode change: same" false "$(field .same)"

check compare origin/main 0123456789012345678901234567890123456789
assert_eq "unknown commit: exit code" 1 "$rc"
check compare origin/nope "$before"
assert_eq "unknown base: exit code" 1 "$rc"
git checkout -q --detach
check compare origin/main "$before"
assert_eq "detached HEAD: exit code" 1 "$rc"
check eligible
assert_eq "missing argument: exit code" 1 "$rc"

echo
echo "$passes passed, $failures failed"
((failures == 0))
