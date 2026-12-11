#!/usr/bin/env bash
# Tests for restack-children.sh.
#
# Usage: test-restack-children.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESTACK="${SCRIPT_DIR}/../restack-children.sh"
FACTS="${SCRIPT_DIR}/../sync-branch-facts.sh"

TESTTMP="$(mktemp -d)"
TESTTMP="$(cd "${TESTTMP}" && pwd -P)"
trap 'rm -rf "${TESTTMP}"' EXIT

# shellcheck source=ai/skills/sync-branch/scripts/tests/lib.sh
source "${SCRIPT_DIR}/lib.sh"
# shellcheck source=ai/skills/sync-branch/scripts/stacked-branch-state.sh
source "${SCRIPT_DIR}/../stacked-branch-state.sh"

# new_repo -> creates a clone of a fresh bare origin and cd's into it. The
# clone's feature branch has two commits over main and is pushed. Settings
# live in the repo config because the scripts under test run their own git.
new_repo() {
    local dir
    dir=$(mktemp -d "${TESTTMP}/repo.XXXXXX")
    git init -q --bare -b main "$dir/origin.git"
    git clone -q "$dir/origin.git" "$dir/work" 2>/dev/null
    cd "$dir/work"
    git config user.name "Me Myself"
    git config user.email "me@example.com"
    git config commit.gpgsign false
    commit_file README.md
    git_quiet push origin HEAD:main
    git_quiet fetch origin
    git checkout -q -b feature
    commit_file shared.txt base
    commit_file feature.txt
    git_quiet push origin feature
    : >"$GITHUB_ACCOUNTS_FILE"
    export STUB_CHILDREN_DIR="$dir/children"
    FACTS_FILE=$(git rev-parse --path-format=absolute --git-path sync-branch-facts)
    RESTACK_TMP="$dir/tmp"
    OLD_TIP=$(git rev-parse HEAD)
}

local_sha() {
    git rev-parse -q --verify "refs/heads/$1" || true
}

# row <level> <pr> <head> <parent> <parent_sha> [eligible] [reason] [worktree] [cross_repo]
# -> one STACKED row in the facts script's column order, with the lease read from origin.
row() {
    local head="$3" lease local_state cross_repo="${9:-false}"
    lease=$(origin_sha "$head")
    [[ "$cross_repo" == true ]] && lease=-
    local_state=$(local_branch_state "$head" "$lease")
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
        "$1" "$2" "$head" "$4" "$5" me "$cross_repo" "$lease" "$local_state" "${8:--}" "${6:-yes}" "${7:--}"
}

# write_facts <row>... -> writes FACTS_FILE as the facts script prints it, with
# REMOTE_SHA read from origin now.
write_facts() {
    local prs="" r
    for r in "$@"; do
        prs+="${prs:+, }#$(cut -f2 <<<"$r")"
    done
    {
        printf 'BRANCH=%q\n' feature
        printf 'REMOTE_SHA=%q\n' "$(origin_sha feature)"
        printf 'HEAD_SHA=%q\n' "$(git rev-parse HEAD)"
        printf 'STACKED_PRS=%q\n' "$prs"
        printf 'STACKED=%q\n' "$(printf '%s\n' "$@")"
        printf 'PROTECTED=%q\n' main
    } >"$FACTS_FILE"
}

# rewrite_feature [push] -> squashes feature into one commit that also changes
# shared.txt, and pushes it with a lease unless the argument is "no-push". It sets NEW_TIP.
rewrite_feature() {
    git_quiet reset --soft origin/main
    echo rewritten >shared.txt
    git add shared.txt
    git_quiet commit -m "feature, squashed"
    NEW_TIP=$(git rev-parse HEAD)
    [[ "${1:-}" == no-push ]] || git_quiet push --force-with-lease="refs/heads/feature:$OLD_TIP" origin feature
}

# restack [args...] -> runs the script with TMPDIR inside the fixture. It sets rc and out.
restack() {
    rc=0
    rm -rf "$RESTACK_TMP"
    mkdir -p "$RESTACK_TMP"
    config_before=$(git config --local --list)
    out=$(TMPDIR="$RESTACK_TMP" "$RESTACK" "$@" 2>&1) || rc=$?
}

worktree_count() {
    git worktree list --porcelain | grep -c '^worktree ' || true
}

# assert_restacked <label> <head> <new parent tip> <old parent tip> <lease> -> origin's
# <head> holds the same patch and commit count, now on top of the new parent tip.
assert_restacked() {
    local label="$1" head="$2" new_parent="$3" old_parent="$4" lease="$5" new count
    new=$(origin_sha "$head")
    count=$(git rev-list --count "$old_parent..$lease")
    assert_not_contains "$label: origin moved" "$lease" "$new"
    assert_eq "$label: commit count" "$count" "$(git rev-list --count "$new_parent..$new" 2>/dev/null || true)"
    assert_eq "$label: built on the new parent tip" "$new_parent" "$(git rev-parse -q --verify "$new~$count" || true)"
    assert_eq "$label: same patch" \
        "$(git diff "$old_parent" "$lease" | git patch-id --stable | cut -d' ' -f1)" \
        "$(git diff "$new_parent" "$new" 2>/dev/null | git patch-id --stable | cut -d' ' -f1)"
}

# assert_intact <label> <worktree count before> -> the run left the current
# worktree, the worktree list, and TMPDIR as they were.
assert_intact() {
    assert_eq "$1: still on feature" feature "$(git symbolic-ref --short HEAD)"
    assert_eq "$1: HEAD unchanged" "$NEW_TIP" "$(git rev-parse HEAD)"
    assert_eq "$1: clean tree" "" "$(git status --porcelain)"
    assert_eq "$1: worktree count" "$2" "$(worktree_count)"
    assert_eq "$1: no rebase in the current worktree" "" "$(ls -d "$(git rev-parse --absolute-git-dir)/rebase-merge" 2>/dev/null || true)"
    assert_eq "$1: temp directory removed" "" "$(ls -A "$RESTACK_TMP" 2>/dev/null || true)"
    assert_eq "$1: repo config unchanged" "$config_before" "$(git config --local --list)"
}

# manual_rebase <new parent tip> <old parent tip>
manual_rebase() {
    echo "rebase --no-update-refs --onto $1 $2"
}

# manual_push <head> <lease>
manual_push() {
    echo "git push --force-with-lease=refs/heads/$1:$2 origin $1"
}

test_restacks_child_and_grandchild() {
    new_repo
    child_branch child feature 2
    child_branch grandchild child 2
    local child_lease gc_lease
    child_lease=$(origin_sha child)
    gc_lease=$(origin_sha grandchild)
    write_facts "$(row 1 12 child feature "$OLD_TIP")" "$(row 2 15 grandchild child "$child_lease")"
    rewrite_feature
    local before
    before=$(worktree_count)
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "restack: exit 0" 0 "$rc"
    assert_restacked "restack child" child "$NEW_TIP" "$OLD_TIP" "$child_lease"
    assert_restacked "restack grandchild" grandchild "$(origin_sha child)" "$child_lease" "$gc_lease"
    assert_contains "restack: report names the child's old sha" "${child_lease:0:7}" "$out"
    assert_contains "restack: report names the child's new sha" "$(origin_sha child | cut -c1-7)" "$out"
    assert_contains "restack: report names the grandchild" "#15" "$out"
    assert_intact "restack" "$before"
}

test_local_branch_stays_and_move_is_printed() {
    new_repo
    local name='x;touch${IFS}pwned' lease new
    child_branch "$name" feature
    lease=$(origin_sha "$name")
    write_facts "$(row 1 12 "$name" feature "$OLD_TIP")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    new=$(origin_sha "$name")
    assert_restacked "local same" "$name" "$NEW_TIP" "$OLD_TIP" "$lease"
    assert_eq "local same: local branch stays at the lease" "$lease" "$(local_sha "$name")"
    assert_contains "local same: move command" "    git branch --force x\;touch\\\$\\{IFS\\}pwned $new" "$out"
    run_printed_commands
    assert_eq "local same: nothing ran from the name" "" "$(ls pwned 2>/dev/null || true)"
    assert_eq "local same: the printed command moves it" "$new" "$(local_sha "$name")"
}

test_absent_local_branch_stays_absent() {
    new_repo
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    git_quiet branch -D child
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_restacked "local absent" child "$NEW_TIP" "$OLD_TIP" "$lease"
    assert_eq "local absent: no local branch created" "" "$(local_sha child)"
}

# Restacking origin under a local branch with new commits would leave that
# branch diverged from origin, so the row is skipped instead.
test_skips_local_branch_that_moved() {
    new_repo
    child_branch child feature
    local lease moved
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    git checkout -q child
    commit_file local-work.txt
    git checkout -q feature
    moved=$(local_sha child)
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "moved local: local branch untouched" "$moved" "$(local_sha child)"
    assert_eq "moved local: origin untouched" "$lease" "$(origin_sha child)"
    assert_contains "moved local: reason" "since the facts were read, the local branch is ahead of origin" "$out"
    assert_contains "moved local: rebase command" "$(manual_rebase "$NEW_TIP" "$OLD_TIP")" "$out"
}

test_conflict_aborts_and_skips_descendants() {
    new_repo
    git checkout -q -b conflicted feature
    commit_file shared.txt "child edit"
    git_quiet push origin conflicted
    git checkout -q feature
    child_branch conflicted-kid conflicted
    child_branch sibling feature
    local c_lease kid_lease s_lease
    c_lease=$(origin_sha conflicted)
    kid_lease=$(origin_sha conflicted-kid)
    s_lease=$(origin_sha sibling)
    write_facts \
        "$(row 1 12 conflicted feature "$OLD_TIP")" \
        "$(row 1 13 sibling feature "$OLD_TIP")" \
        "$(row 2 15 conflicted-kid conflicted "$c_lease")"
    rewrite_feature
    local before
    before=$(worktree_count)
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "conflict: origin unchanged" "$c_lease" "$(origin_sha conflicted)"
    assert_eq "conflict: local branch unchanged" "$c_lease" "$(local_sha conflicted)"
    assert_eq "conflict: descendant unchanged" "$kid_lease" "$(origin_sha conflicted-kid)"
    assert_restacked "conflict: sibling" sibling "$NEW_TIP" "$OLD_TIP" "$s_lease"
    assert_eq "conflict: exit 0" 0 "$rc"
    assert_contains "conflict: reported" "#12 conflicted: not restacked: the rebase onto ${NEW_TIP:0:7} conflicts" "$out"
    assert_contains "conflict: rebase command" "$(manual_rebase "$NEW_TIP" "$OLD_TIP")" "$out"
    assert_contains "conflict: push command" "$(manual_push conflicted "$c_lease")" "$out"
    assert_contains "conflict: descendant waits for its parent" "after restacking #12" "$out"
    assert_contains "conflict: descendant rebase command" "$(manual_rebase origin/conflicted "$c_lease")" "$out"
    assert_contains "conflict: descendant push command" "$(manual_push conflicted-kid "$kid_lease")" "$out"
    assert_intact "conflict" "$before"
}

test_lease_rejection_skips_descendants() {
    new_repo
    child_branch child feature
    child_branch grandchild child
    local lease gc_lease other pushed
    lease=$(origin_sha child)
    gc_lease=$(origin_sha grandchild)
    write_facts "$(row 1 12 child feature "$OLD_TIP")" "$(row 2 15 grandchild child "$lease")"
    other=$(mktemp -d "${TESTTMP}/other.XXXXXX")
    git clone -q -b child "$(git remote get-url origin)" "$other" 2>/dev/null
    git -C "$other" -c user.name=Bob -c user.email=bob@example.com -c commit.gpgsign=false \
        commit -q --allow-empty -m "remote work"
    git -C "$other" push -q origin child 2>/dev/null
    pushed=$(origin_sha child)
    rewrite_feature
    local before
    before=$(worktree_count)
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "lease rejection: origin keeps the other push" "$pushed" "$(origin_sha child)"
    assert_eq "lease rejection: local branch unchanged" "$lease" "$(local_sha child)"
    assert_eq "lease rejection: descendant unchanged" "$gc_lease" "$(origin_sha grandchild)"
    assert_eq "lease rejection: exit 0" 0 "$rc"
    assert_contains "lease rejection: reason" "origin/child moved to ${pushed:0:7} after the facts were read" "$out"
    assert_contains "lease rejection: push leases on origin's new sha" "$(manual_push child "$pushed")" "$out"
    assert_contains "lease rejection: descendant waits for its parent" "after restacking #12" "$out"
    assert_intact "lease rejection" "$before"
    run_printed_commands
    assert_restacked "lease rejection: by hand, with the other push" child "$NEW_TIP" "$OLD_TIP" "$pushed"
}

test_skips_rows_not_eligible() {
    new_repo
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP" no "its author is alice")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "not eligible: origin unchanged" "$lease" "$(origin_sha child)"
    assert_eq "not eligible: local branch unchanged" "$lease" "$(local_sha child)"
    assert_contains "not eligible: reason relayed" "its author is alice" "$out"
    assert_contains "not eligible: rebase command" "$(manual_rebase "$NEW_TIP" "$OLD_TIP")" "$out"
    assert_contains "not eligible: push command" "$(manual_push child "$lease")" "$out"
}

test_in_use_row_command_runs_in_its_worktree() {
    new_repo
    child_branch child feature
    local wt
    wt="$(dirname "$PWD")/child-wt"
    git worktree add -q "$wt" child
    write_facts "$(row 1 12 child feature "$OLD_TIP" no "it is in use in $wt" "$wt")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_contains "in use: command runs in its worktree" "git -C $wt $(manual_rebase "$NEW_TIP" "$OLD_TIP")" "$out"
    assert_not_contains "in use: no abort for a checked-out branch" "is rebasing or bisecting" "$out"
}

test_cross_repo_row_gets_rebase_only() {
    new_repo
    child_branch forkchild feature
    local lease
    lease=$(origin_sha forkchild)
    write_facts "$(row 1 12 forkchild feature "$OLD_TIP" no "its branch lives in a fork" - true)"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "cross repo: origin's same-named branch unchanged" "$lease" "$(origin_sha forkchild)"
    assert_contains "cross repo: rebase command" "$(manual_rebase "$NEW_TIP" "$OLD_TIP")" "$out"
    assert_not_contains "cross repo: no push command" "refs/heads/forkchild:" "$out"
    assert_contains "cross repo: the author pushes it" fork "$out"
}

test_skips_child_checked_out_after_facts() {
    new_repo
    child_branch child feature
    local lease wt
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    wt="$(dirname "$PWD")/child-wt"
    git worktree add -q "$wt" child
    rewrite_feature
    local before
    before=$(worktree_count)
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "checked out after facts: origin unchanged" "$lease" "$(origin_sha child)"
    assert_eq "checked out after facts: local branch unchanged" "$lease" "$(local_sha child)"
    assert_contains "checked out after facts: rebase runs in its worktree" "git -C $wt $(manual_rebase "$NEW_TIP" "$OLD_TIP")" "$out"
    assert_contains "checked out after facts: push command" "$(manual_push child "$lease")" "$out"
    assert_intact "checked out after facts" "$before"
}

test_skips_child_bisected_after_facts() {
    new_repo
    child_branch child feature
    local lease wt
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    wt="$(dirname "$PWD")/child-wt"
    git worktree add -q --detach "$wt" child
    echo child >"$(git -C "$wt" rev-parse --absolute-git-dir)/BISECT_START"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "bisected after facts: origin unchanged" "$lease" "$(origin_sha child)"
    assert_eq "bisected after facts: local branch unchanged" "$lease" "$(local_sha child)"
    assert_contains "bisected after facts: ends the bisect first" "$(printf '%q' "$wt") is rebasing or bisecting child. Run git -C $(printf '%q' "$wt") rebase --abort or git -C $(printf '%q' "$wt") bisect reset first." "$out"
}

test_skips_child_rebasing_after_facts() {
    new_repo
    child_branch child feature
    local lease wt git_dir
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    wt="$(dirname "$PWD")/child-wt"
    git worktree add -q --detach "$wt" child
    git_dir=$(git -C "$wt" rev-parse --absolute-git-dir)
    mkdir -p "$git_dir/rebase-merge"
    echo refs/heads/child >"$git_dir/rebase-merge/head-name"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    rm -rf "$git_dir/rebase-merge"
    assert_eq "rebasing after facts: origin unchanged" "$lease" "$(origin_sha child)"
    assert_eq "rebasing after facts: local branch unchanged" "$lease" "$(local_sha child)"
    assert_contains "rebasing after facts: aborts the rebase first" "$(printf '%q' "$wt") is rebasing or bisecting child. Run git -C $(printf '%q' "$wt") rebase --abort" "$out"
}

test_grandchild_of_skipped_child_untouched() {
    new_repo
    child_branch child feature
    child_branch grandchild child
    local lease gc_lease
    lease=$(origin_sha child)
    gc_lease=$(origin_sha grandchild)
    write_facts \
        "$(row 1 12 child feature "$OLD_TIP" no "its author is alice")" \
        "$(row 2 15 grandchild child "$lease")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "grandchild of skipped child: origin unchanged" "$gc_lease" "$(origin_sha grandchild)"
    assert_contains "grandchild of skipped child: waits for its parent" "after restacking #12" "$out"
    assert_contains "grandchild of skipped child: rebase command" "$(manual_rebase origin/child "$lease")" "$out"
    assert_contains "grandchild of skipped child: push command" "$(manual_push grandchild "$gc_lease")" "$out"
}

test_print_only_pushes_nothing() {
    new_repo
    child_branch child feature
    child_branch grandchild child
    child_branch other feature
    local lease gc_lease o_lease
    lease=$(origin_sha child)
    gc_lease=$(origin_sha grandchild)
    o_lease=$(origin_sha other)
    write_facts \
        "$(row 1 12 child feature "$OLD_TIP")" \
        "$(row 1 13 other feature "$OLD_TIP" no "its author is alice")" \
        "$(row 2 15 grandchild child "$lease")"
    rewrite_feature
    local before
    before=$(worktree_count)
    restack --print-only "$FACTS_FILE" "$NEW_TIP"
    assert_eq "print only: exit 0" 0 "$rc"
    assert_eq "print only: child unchanged" "$lease" "$(origin_sha child)"
    assert_eq "print only: grandchild unchanged" "$gc_lease" "$(origin_sha grandchild)"
    assert_eq "print only: other unchanged" "$o_lease" "$(origin_sha other)"
    assert_eq "print only: local child unchanged" "$lease" "$(local_sha child)"
    assert_contains "print only: child rebase" "$(manual_rebase "$NEW_TIP" "$OLD_TIP")" "$out"
    assert_contains "print only: child push" "$(manual_push child "$lease")" "$out"
    assert_contains "print only: other push" "$(manual_push other "$o_lease")" "$out"
    assert_contains "print only: grandchild waits for its parent" "after restacking #12" "$out"
    assert_contains "print only: grandchild rebase" "$(manual_rebase origin/child "$lease")" "$out"
    assert_contains "print only: grandchild push" "$(manual_push grandchild "$gc_lease")" "$out"
    assert_intact "print only" "$before"
}

test_refuses_when_branch_not_pushed() {
    new_repo
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    rewrite_feature no-push
    local before
    before=$(worktree_count)
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "unpushed parent: exit 1" 1 "$rc"
    assert_eq "unpushed parent: origin unchanged" "$lease" "$(origin_sha child)"
    assert_eq "unpushed parent: local branch unchanged" "$lease" "$(local_sha child)"
    assert_intact "unpushed parent" "$before"
}

test_refuses_on_other_branch() {
    new_repo
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    rewrite_feature
    git checkout -q main
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "other branch: exit 1" 1 "$rc"
    assert_eq "other branch: origin unchanged" "$lease" "$(origin_sha child)"
    assert_eq "other branch: local branch unchanged" "$lease" "$(local_sha child)"
}

test_refuses_missing_facts_file() {
    new_repo
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "missing facts file: exit 1" 1 "$rc"
    assert_eq "missing facts file: origin unchanged" "$lease" "$(origin_sha child)"
}

test_update_refs_config_ignored() {
    new_repo
    child_branch child feature 2
    local lease marker
    lease=$(origin_sha child)
    git branch marker child~1
    marker=$(local_sha marker)
    git config rebase.updateRefs true
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_restacked "update refs" child "$NEW_TIP" "$OLD_TIP" "$lease"
    assert_eq "update refs: branch inside the replayed range does not move" "$marker" "$(local_sha marker)"
}

test_hooks_disabled_in_temp_worktree() {
    new_repo
    child_branch child feature
    local lease hooks
    lease=$(origin_sha child)
    hooks="$(dirname "$PWD")/hooks"
    mkdir -p "$hooks"
    printf '#!/bin/sh\nexit 1\n' >"$hooks/pre-rebase"
    chmod +x "$hooks/pre-rebase"
    git config core.hooksPath "$hooks"
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_restacked "hooks off" child "$NEW_TIP" "$OLD_TIP" "$lease"
}

test_rebase_failure_without_conflict_shows_error() {
    new_repo
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    rewrite_feature
    git config commit.gpgsign true
    git config gpg.format openpgp
    git config gpg.program false
    restack "$FACTS_FILE" "$NEW_TIP"
    git config commit.gpgsign false
    assert_eq "rebase failure: origin unchanged" "$lease" "$(origin_sha child)"
    assert_contains "rebase failure: reason" "the rebase onto ${NEW_TIP:0:7} failed:" "$out"
    assert_not_contains "rebase failure: not called a conflict" conflicts "$out"
}

test_cleanup_after_failure() {
    new_repo
    child_branch child feature
    local lease missing=0123456789abcdef0123456789abcdef01234567
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$missing")"
    rewrite_feature
    local before
    before=$(worktree_count)
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "failure: origin unchanged" "$lease" "$(origin_sha child)"
    assert_eq "failure: local branch unchanged" "$lease" "$(local_sha child)"
    assert_intact "failure" "$before"
}

# run_printed_commands -> runs every printed git command in $out, then checks out feature.
run_printed_commands() {
    local line
    while IFS= read -r line; do
        eval "$line" >/dev/null 2>&1 || true
    done < <(sed -n 's/^    \(git .*\)$/\1/p' <<<"$out")
    git checkout -q feature
}

test_behind_local_branch_keeps_origin_commits() {
    new_repo
    child_branch child feature 2
    local lease
    lease=$(origin_sha child)
    git branch -f child child~1
    write_facts "$(row 1 12 child feature "$OLD_TIP" no "the local branch is behind origin")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_contains "behind: fast-forward before the rebase" \
        "git switch child && git merge --ff-only $lease && git $(manual_rebase "$NEW_TIP" "$OLD_TIP")" "$out"
    run_printed_commands
    assert_restacked "behind: by hand" child "$NEW_TIP" "$OLD_TIP" "$lease"
}

test_diverged_local_branch_warns_first() {
    new_repo
    child_branch child feature 2
    git branch -f child child~1
    git checkout -q child
    commit_file local-work.txt
    git checkout -q feature
    write_facts "$(row 1 12 child feature "$OLD_TIP" no "the local branch has diverged from origin")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_contains "diverged: reconcile warning" "Reconcile the local branch child with $(origin_sha child) first" "$out"
}

test_containment_failure_row_gets_no_commands() {
    new_repo
    local stale lease
    git checkout -q -b elsewhere main
    commit_file elsewhere.txt
    stale=$(git rev-parse HEAD)
    git checkout -q feature
    child_branch child feature
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$stale" no "it does not contain its parent's tip ${stale:0:7}")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_not_contains "containment: no command" "    git " "$out"
    assert_contains "containment: why" "it does not contain its parent's tip ${stale:0:7}" "$(sed -n '2,$p' <<<"$out")"
    assert_contains "containment: shas for a restack by hand" "$stale..$lease" "$out"
    assert_contains "containment: new parent tip" "$NEW_TIP" "$out"
}

test_unpushed_parent_commits_row_gets_no_commands() {
    new_repo
    commit_file unpushed.txt
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP" no "its author is alice")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_not_contains "unpushed parent commits: no command" "    git " "$out"
    assert_contains "unpushed parent commits: why" "commits of its parent branch that origin lacks" "$out"
    assert_contains "unpushed parent commits: shas for a restack by hand" "$OLD_TIP..$lease" "$out"
    assert_eq "unpushed parent commits: origin unchanged" "$lease" "$(origin_sha child)"
}

test_refuses_facts_without_head_sha() {
    new_repo
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    sed -i.bak '/^HEAD_SHA=/d' "$FACTS_FILE"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "no HEAD_SHA: exit 1" 1 "$rc"
    assert_eq "no HEAD_SHA: origin unchanged" "$lease" "$(origin_sha child)"
}

test_printed_commands_quote_branch_names() {
    new_repo
    local name='x;touch${IFS}pwned' lease
    child_branch "$name" feature
    lease=$(origin_sha "$name")
    write_facts "$(row 1 12 "$name" feature "$OLD_TIP" no "its author is alice")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_contains "quoted: switch" 'git switch x\;touch\$\{IFS\}pwned && ' "$out"
    assert_contains "quoted: push" "git push --force-with-lease=refs/heads/x\\;touch\\\$\\{IFS\\}pwned:$lease origin x\\;touch" "$out"
    run_printed_commands
    assert_eq "quoted: nothing ran from the name" "" "$(ls pwned 2>/dev/null || true)"
    assert_restacked "quoted: by hand" "$name" "$NEW_TIP" "$OLD_TIP" "$lease"
}

test_worktree_list_failure_skips_row() {
    new_repo
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    rewrite_feature
    fail_worktree_list
    restack "$FACTS_FILE" "$NEW_TIP"
    restore_git
    assert_eq "worktree list fails: origin unchanged" "$lease" "$(origin_sha child)"
    assert_contains "worktree list fails: reported" "could not list the worktrees" "$out"
}

test_unknown_worktree_prints_runnable_commands() {
    new_repo
    child_branch child feature
    local unknown="$WORKTREE_LIST_FAILED"
    write_facts "$(row 1 12 child feature "$OLD_TIP" no "it is in use in $unknown" "$unknown")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_not_contains "unknown worktree: no git -C placeholder" "git -C (unknown" "$out"
    assert_contains "unknown worktree: switch command" "git switch child && git merge --ff-only $(origin_sha child) && git $(manual_rebase "$NEW_TIP" "$OLD_TIP")" "$out"
}

test_facts_file_handoff() {
    new_repo
    child_branch child feature 2
    child_branch grandchild child
    local lease gc_lease
    lease=$(origin_sha child)
    gc_lease=$(origin_sha grandchild)
    stub_children feature "[$(pr_row 12 child)]"
    stub_children child "[$(pr_row 15 grandchild)]"
    local facts_rc=0 STACKED=""
    "$FACTS" origin/main main main >"$FACTS_FILE" 2>/dev/null || facts_rc=$?
    assert_eq "handoff: facts exit 0" 0 "$facts_rc"
    eval "$(cat "$FACTS_FILE")"
    assert_eq "handoff: facts marks both rows eligible" "yes yes" "$(cut -f11 <<<"$STACKED" | paste -sd' ' -)"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "handoff: exit 0" 0 "$rc"
    assert_restacked "handoff child" child "$NEW_TIP" "$OLD_TIP" "$lease"
    assert_restacked "handoff grandchild" grandchild "$(origin_sha child)" "$lease" "$gc_lease"
}

# git switch creates a missing local branch from origin/<head>, which can be
# older than the sha the push leases on.
test_stale_tracking_ref_keeps_origin_commits() {
    new_repo
    child_branch child feature 2
    local lease
    lease=$(origin_sha child)
    git_quiet branch -D child
    git update-ref refs/remotes/origin/child "$lease~1"
    write_facts "$(row 1 12 child feature "$OLD_TIP" no "its author is alice")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    run_printed_commands
    assert_restacked "stale tracking ref: by hand" child "$NEW_TIP" "$OLD_TIP" "$lease"
}

test_merge_commit_row_gets_no_commands() {
    new_repo
    git checkout -q -b child feature
    commit_file child-0.txt
    git checkout -q -b side
    commit_file side.txt
    git checkout -q child
    git_quiet merge --no-ff --no-commit side
    echo resolution >resolution.txt
    git add resolution.txt
    git_quiet commit -m "merge side"
    git_quiet push origin child
    git checkout -q feature
    local lease
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP" no "it has merge commits that a rebase would flatten")"
    rewrite_feature
    restack --print-only "$FACTS_FILE" "$NEW_TIP"
    assert_not_contains "merge commit: no command" "    git " "$out"
    assert_contains "merge commit: shas for a restack by hand" "$OLD_TIP..$lease" "$out"
    assert_contains "merge commit: new parent tip" "$NEW_TIP" "$out"
    run_printed_commands
    assert_eq "merge commit: origin unchanged" "$lease" "$(origin_sha child)"
}

test_missing_unrelated_worktree_survives() {
    new_repo
    child_branch child feature
    local wt
    wt="$(dirname "$PWD")/unrelated-wt"
    git worktree add -q --detach "$wt" main
    mv "$wt" "$wt.unmounted"
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    rewrite_feature
    restack --print-only "$FACTS_FILE" "$NEW_TIP"
    assert_contains "missing worktree: kept after print-only" "worktree $wt" "$(git worktree list --porcelain)"
    local before
    before=$(worktree_count)
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_contains "missing worktree: kept after a restack" "worktree $wt" "$(git worktree list --porcelain)"
    assert_intact "missing worktree" "$before"
}

test_protected_head_is_never_pushed() {
    new_repo
    local main_sha
    main_sha=$(origin_sha main)
    write_facts "$(row 1 12 main feature "$OLD_TIP" yes)"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "protected head: origin unchanged" "$main_sha" "$(origin_sha main)"
    assert_contains "protected head: reason" "main is the base or default branch" "$out"
    assert_not_contains "protected head: no command" "    git " "$out"
    restack --print-only "$FACTS_FILE" "$NEW_TIP"
    assert_not_contains "protected head, print only: no command" "    git " "$out"
}

test_refuses_facts_without_protected() {
    new_repo
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    sed -i.bak '/^PROTECTED=/d' "$FACTS_FILE"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_eq "no PROTECTED: exit 1" 1 "$rc"
    assert_eq "no PROTECTED: origin unchanged" "$lease" "$(origin_sha child)"
}

test_saved_worktree_with_other_branch_is_not_used() {
    new_repo
    child_branch child feature
    local wt lease unrelated
    lease=$(origin_sha child)
    wt="$(dirname "$PWD")/child-wt"
    git worktree add -q "$wt" child
    write_facts "$(row 1 12 child feature "$OLD_TIP" no "it is in use in $wt" "$wt")"
    git -C "$wt" checkout -q -b unrelated
    git -C "$wt" -c commit.gpgsign=false commit -q --allow-empty -m "unrelated work"
    unrelated=$(local_sha unrelated)
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_not_contains "worktree moved on: no command runs there" "git -C" "$out"
    run_printed_commands
    assert_eq "worktree moved on: its branch is untouched" "$unrelated" "$(local_sha unrelated)"
    assert_restacked "worktree moved on: by hand" child "$NEW_TIP" "$OLD_TIP" "$lease"
}

test_skips_child_checked_out_during_rebase() {
    new_repo
    child_branch child feature
    local lease wt
    lease=$(origin_sha child)
    write_facts "$(row 1 12 child feature "$OLD_TIP")"
    rewrite_feature
    wt="$(dirname "$PWD")/child-wt"
    shim_git "$(printf '[[ " $* " == *" rebase --quiet "* && ! -e %q ]] && "$real" worktree add -q %q child' "$wt" "$wt")"
    restack "$FACTS_FILE" "$NEW_TIP"
    restore_git
    assert_eq "checked out during the rebase: fixture checked it out" child "$(git -C "$wt" symbolic-ref --short HEAD)"
    assert_eq "checked out during the rebase: origin unchanged" "$lease" "$(origin_sha child)"
    assert_contains "checked out during the rebase: reason" "it is now in use in $wt" "$out"
}

test_unread_lease_row_gets_no_push() {
    new_repo
    write_facts "$(printf '1\t12\tghost\tfeature\t%s\tme\tfalse\t-\tabsent\t-\tno\tits branch could not be read from origin' "$OLD_TIP")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_contains "unread lease: reason" "could not be read from origin" "$out"
    assert_not_contains "unread lease: no command" "    git " "$out"
}

test_printed_rebase_ignores_update_refs_config() {
    new_repo
    child_branch child feature 2
    local lease marker
    lease=$(origin_sha child)
    git branch marker child~1
    marker=$(local_sha marker)
    git config rebase.updateRefs true
    write_facts "$(row 1 12 child feature "$OLD_TIP" no "its author is alice")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    run_printed_commands
    assert_restacked "printed update refs: by hand" child "$NEW_TIP" "$OLD_TIP" "$lease"
    assert_eq "printed update refs: branch inside the replayed range does not move" "$marker" "$(local_sha marker)"
}

test_fork_grandchild_of_skipped_child_names_no_origin_ref() {
    new_repo
    child_branch child feature
    local lease
    lease=$(origin_sha child)
    write_facts \
        "$(row 1 12 child feature "$OLD_TIP" no "its author is alice")" \
        "$(printf '2\t15\tforkkid\tchild\t%s\talice\ttrue\t-\tabsent\t-\tno\tits branch lives in a fork' "$lease")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    local fork_lines
    fork_lines=$(sed -n '/^#15 /,$p' <<<"$out")
    assert_contains "fork grandchild: waits for its parent" "after restacking #12" "$fork_lines"
    assert_not_contains "fork grandchild: no origin ref" "origin/child" "$fork_lines"
    assert_contains "fork grandchild: names the parent and old tip" "after $lease onto the new tip of child in this repository" "$fork_lines"
}

test_parent_pr_ignores_fork_row_with_same_head() {
    new_repo
    child_branch topic feature
    child_branch grandchild topic
    local lease
    lease=$(origin_sha topic)
    write_facts \
        "$(row 1 10 topic feature "$OLD_TIP" no "its branch lives in a fork" - true)" \
        "$(row 1 11 topic feature "$OLD_TIP" no "its author is alice")" \
        "$(row 2 15 grandchild topic "$lease")"
    rewrite_feature
    restack "$FACTS_FILE" "$NEW_TIP"
    assert_contains "fork with the parent's name: waits for the same-repo PR" "#15 grandchild: not restacked: #11 was not restacked" "$out"
}

test_restacks_child_and_grandchild
test_local_branch_stays_and_move_is_printed
test_absent_local_branch_stays_absent
test_skips_local_branch_that_moved
test_conflict_aborts_and_skips_descendants
test_lease_rejection_skips_descendants
test_skips_rows_not_eligible
test_in_use_row_command_runs_in_its_worktree
test_cross_repo_row_gets_rebase_only
test_skips_child_checked_out_after_facts
test_skips_child_bisected_after_facts
test_skips_child_rebasing_after_facts
test_grandchild_of_skipped_child_untouched
test_print_only_pushes_nothing
test_refuses_when_branch_not_pushed
test_refuses_on_other_branch
test_refuses_missing_facts_file
test_update_refs_config_ignored
test_hooks_disabled_in_temp_worktree
test_rebase_failure_without_conflict_shows_error
test_cleanup_after_failure
test_facts_file_handoff
test_behind_local_branch_keeps_origin_commits
test_diverged_local_branch_warns_first
test_containment_failure_row_gets_no_commands
test_unpushed_parent_commits_row_gets_no_commands
test_refuses_facts_without_head_sha
test_printed_commands_quote_branch_names
test_worktree_list_failure_skips_row
test_unknown_worktree_prints_runnable_commands
test_stale_tracking_ref_keeps_origin_commits
test_merge_commit_row_gets_no_commands
test_missing_unrelated_worktree_survives
test_protected_head_is_never_pushed
test_refuses_facts_without_protected
test_saved_worktree_with_other_branch_is_not_used
test_skips_child_checked_out_during_rebase
test_unread_lease_row_gets_no_push
test_printed_rebase_ignores_update_refs_config
test_fork_grandchild_of_skipped_child_names_no_origin_ref
test_parent_pr_ignores_fork_row_with_same_head

echo ""
echo "Results: $passes passed, $failures failed"
if [[ "$failures" -gt 0 ]]; then
    exit 1
fi
