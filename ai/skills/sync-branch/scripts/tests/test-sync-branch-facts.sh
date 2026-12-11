#!/usr/bin/env bash
# Tests for sync-branch-facts.sh.
#
# Usage: test-sync-branch-facts.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FACTS="${SCRIPT_DIR}/../sync-branch-facts.sh"

TESTTMP="$(mktemp -d)"
TESTTMP="$(cd "${TESTTMP}" && pwd -P)"
trap 'rm -rf "${TESTTMP}"' EXIT

# shellcheck source=ai/skills/sync-branch/scripts/tests/lib.sh
source "${SCRIPT_DIR}/lib.sh"

# new_repo -> creates a clone of a fresh bare origin whose main has one
# commit, checks out a feature branch, and cd's into the clone. Each repo gets
# its own STUB_CHILDREN_DIR, so stubbed PRs never leak into the next test.
new_repo() {
    local dir
    dir=$(mktemp -d "${TESTTMP}/repo.XXXXXX")
    git init -q --bare -b main "$dir/origin.git"
    git clone -q "$dir/origin.git" "$dir/work" 2>/dev/null
    cd "$dir/work"
    git config user.name "Me Myself"
    git config user.email "me@example.com"
    git_quiet commit --allow-empty -m "init"
    git_quiet push origin HEAD:main
    git_quiet fetch origin
    git checkout -q -b feature
    : >"$GITHUB_ACCOUNTS_FILE"
    export STUB_CHILDREN_DIR="$dir/children"
}

# commit_as <email> <name> [count]
commit_as() {
    local i
    for ((i = 0; i < ${3:-1}; i++)); do
        git_quiet commit --allow-empty -m "work $i" --author "$2 <$1>"
    done
}

# stacked_repo -> new_repo with one pushed commit on feature, so REMOTE_SHA is set.
stacked_repo() {
    new_repo
    commit_as me@example.com "Me Myself"
    git_quiet push origin feature
}

# stacked_field <head> <column> -> prints one column of the STACKED row for <head>.
stacked_field() {
    local columns=(level pr head parent parent_sha author cross_repo lease local worktree eligible reason) i
    for i in "${!columns[@]}"; do
        [[ "${columns[i]}" == "$2" ]] && break
    done
    awk -F'\t' -v head="$1" -v col=$((i + 1)) '$3 == head { print $col }' <<<"$STACKED"
}

stacked_rows_for() {
    awk -F'\t' -v head="$1" '$3 == head' <<<"$STACKED" | grep -c . || true
}

# assert_refused <label> <head> <keyword> -> the row is ineligible for exactly
# one reason, and that reason contains <keyword>.
assert_refused() {
    local reason
    reason=$(stacked_field "$2" reason)
    assert_eq "$1: ineligible" no "$(stacked_field "$2" eligible)"
    assert_contains "$1: reason names the condition" "$3" "$reason"
    assert_not_contains "$1: no other condition fails" "; " "$reason"
}

# new_worktree -> prints a fresh directory path for git worktree add.
new_worktree() {
    local dir
    dir=$(mktemp -d "${TESTTMP}/wt.XXXXXX")
    rmdir "$dir"
    echo "$dir"
}

# facts [args...] -> runs the script and evals its output. It sets rc and err.
# The arguments default to origin/main main main.
facts() {
    local out args=("$@")
    ((${#args[@]})) || args=(origin/main main main)
    rc=0
    BRANCH="" ORG="" UNKNOWN="" PR="" PR_AUTHOR="" REVIEWERS="" OTHER_AUTHORS="" COMMITS="" BEHIND="" REMOTE_SHA="" STRATEGY="" REASON="" UNCLEAR="" STACKED="" STACKED_PRS="" PROTECTED="" HEAD_SHA=""
    out=$("$FACTS" "${args[@]}" 2>"${TESTTMP}/err") || rc=$?
    err=$(cat "${TESTTMP}/err")
    eval "$out"
}

pr_json='[{"number":7,"author":{"login":"me"}}]'

test_no_pr_one_commit_rebases() {
    new_repo
    commit_as me@example.com "Me Myself"
    facts
    assert_eq "no PR, one commit: exit 0" 0 "$rc"
    assert_eq "no PR, one commit: rebase" rebase "$STRATEGY"
    assert_eq "no PR, one commit: empty PR" "" "$PR"
    assert_eq "no PR, one commit: count" 1 "$COMMITS"
    assert_eq "no PR, one commit: clear" "" "$UNCLEAR"
}

test_threshold_commits_rebase() {
    new_repo
    commit_as me@example.com "Me Myself" 3
    facts
    assert_eq "exactly 3 commits: rebase" rebase "$STRATEGY"
}

test_over_threshold_squashes() {
    new_repo
    commit_as me@example.com "Me Myself" 4
    facts
    assert_eq "4 commits: squash" squash "$STRATEGY"
    assert_eq "4 commits: count" 4 "$COMMITS"
}

test_human_reviewer_merges() {
    new_repo
    commit_as me@example.com "Me Myself" 5
    STUB_PR_JSON="$pr_json" \
        STUB_REVIEWS_JSON='[{"state":"COMMENTED","user":{"login":"alice","type":"User"}}]' facts
    assert_eq "human reviewer: merge" merge "$STRATEGY"
    assert_eq "human reviewer: PR" 7 "$PR"
    assert_eq "human reviewer: listed" alice "$REVIEWERS"
    assert_eq "human reviewer: branch" feature "$BRANCH"
    assert_eq "human reviewer: PR author" me "$PR_AUTHOR"
    assert_contains "human reviewer: reason" "reviews from alice" "$REASON"
    assert_eq "human reviewer: org" acme "$ORG"
    assert_eq "team member reviewer: classified" "" "$UNKNOWN"
}

test_unknown_reviewer_merges_and_is_listed() {
    new_repo
    commit_as me@example.com "Me Myself" 5
    STUB_PR_JSON="$pr_json" \
        STUB_REVIEWS_JSON='[{"state":"COMMENTED","user":{"login":"dave","type":"User"}}]' facts
    assert_eq "unknown reviewer: merge" merge "$STRATEGY"
    assert_eq "unknown reviewer: listed as reviewer" dave "$REVIEWERS"
    assert_eq "unknown reviewer: listed as unknown" dave "$UNKNOWN"
}

test_recorded_bot_reviewer_ignored_even_on_a_team() {
    new_repo
    commit_as me@example.com "Me Myself" 4
    printf 'acme\tcarol\tbot\n' >"$GITHUB_ACCOUNTS_FILE"
    STUB_PR_JSON="$pr_json" \
        STUB_REVIEWS_JSON='[{"state":"APPROVED","user":{"login":"carol","type":"User"}}]' facts
    assert_eq "recorded bot reviewer: squash" squash "$STRATEGY"
    assert_eq "recorded bot reviewer: no reviewers" "" "$REVIEWERS"
    assert_eq "recorded bot reviewer: classified" "" "$UNKNOWN"
}

test_unknown_org_is_unclear() {
    new_repo
    commit_as me@example.com "Me Myself"
    STUB_FAIL=repo-view STUB_PR_JSON="$pr_json" \
        STUB_REVIEWS_JSON='[{"state":"COMMENTED","user":{"login":"alice","type":"User"}}]' facts
    assert_eq "unknown org: empty" "" "$ORG"
    assert_contains "unknown org: unclear" "could not find the repo's owner" "$UNCLEAR"
    assert_eq "unknown org: team member cannot be classified" alice "$UNKNOWN"
    assert_eq "unknown org: merge" merge "$STRATEGY"
}

test_bot_and_author_reviews_ignored() {
    new_repo
    commit_as me@example.com "Me Myself" 4
    STUB_PR_JSON="$pr_json" STUB_REVIEWS_JSON='[
        {"state":"COMMENTED","user":{"login":"Copilot","type":"Bot"}},
        {"state":"APPROVED","user":{"login":"stamphog[bot]","type":"Bot"}},
        {"state":"COMMENTED","user":{"login":"greptile-apps[bot]","type":"User"}},
        {"state":"COMMENTED","user":{"login":"me","type":"User"}},
        {"state":"PENDING","user":{"login":"bob","type":"User"}}]' facts
    assert_eq "bot, author, and pending reviews: squash" squash "$STRATEGY"
    assert_eq "bot, author, and pending reviews: no reviewers" "" "$REVIEWERS"
}

test_paginated_reviews() {
    new_repo
    commit_as me@example.com "Me Myself"
    STUB_PR_JSON="$pr_json" STUB_REVIEWS_JSON='[{"state":"APPROVED","user":{"login":"stamphog[bot]","type":"Bot"}}]
[{"state":"APPROVED","user":{"login":"carol","type":"User"}}]' facts
    assert_eq "second page reviewer: merge" merge "$STRATEGY"
    assert_eq "second page reviewer: listed" carol "$REVIEWERS"
}

test_other_human_author_merges() {
    new_repo
    commit_as me@example.com "Me Myself"
    commit_as bob@example.com "Bob Builder"
    facts
    assert_eq "other human author: merge" merge "$STRATEGY"
    assert_eq "other human author: listed" bob@example.com "$OTHER_AUTHORS"
    assert_eq "other human author: unknown until recorded" bob@example.com "$UNKNOWN"
}

test_recorded_human_author_is_classified() {
    new_repo
    commit_as me@example.com "Me Myself"
    commit_as bob@example.com "Bob Builder" 2
    printf 'acme\tbob@example.com\thuman\n' >"$GITHUB_ACCOUNTS_FILE"
    facts
    assert_eq "recorded human author: merge" merge "$STRATEGY"
    assert_eq "recorded human author: listed once" bob@example.com "$OTHER_AUTHORS"
    assert_eq "recorded human author: classified" "" "$UNKNOWN"
}

test_recorded_bot_author_ignored() {
    new_repo
    commit_as me@example.com "Me Myself"
    commit_as deploys@example.com "Deploy Bot"
    printf 'acme\tdeploys@example.com\tbot\n' >"$GITHUB_ACCOUNTS_FILE"
    facts
    assert_eq "recorded bot author: rebase" rebase "$STRATEGY"
    assert_eq "recorded bot author: no other authors" "" "$OTHER_AUTHORS"
}

test_bot_author_ignored() {
    new_repo
    commit_as me@example.com "Me Myself"
    commit_as "41898282+github-actions[bot]@users.noreply.github.com" "github-actions[bot]"
    facts
    assert_eq "bot author: rebase" rebase "$STRATEGY"
    assert_eq "bot author: no other authors" "" "$OTHER_AUTHORS"
}

test_my_name_other_email_is_unclear() {
    new_repo
    commit_as me@example.com "Me Myself"
    commit_as me@other.example "Me Myself"
    facts
    assert_eq "same name, other email: merge" merge "$STRATEGY"
    assert_contains "same name, other email: unclear" "shares your name" "$UNCLEAR"
}

test_gh_pr_lookup_failure_is_unclear() {
    new_repo
    commit_as me@example.com "Me Myself"
    STUB_FAIL=pr-list facts
    assert_eq "pr lookup failure: exit 0" 0 "$rc"
    assert_contains "pr lookup failure: unclear" "reviewers are unknown" "$UNCLEAR"
}

test_unreadable_reviews_are_unclear() {
    new_repo
    commit_as me@example.com "Me Myself"
    STUB_PR_JSON="$pr_json" \
        STUB_REVIEWS_JSON='garbage [{"state":"APPROVED","user":{"login":"alice","type":"User"}}]' facts
    assert_eq "unreadable reviews: exit 0" 0 "$rc"
    assert_contains "unreadable reviews: unclear" "could not read the reviews of PR #7" "$UNCLEAR"
}

test_gh_reviews_failure_is_unclear() {
    new_repo
    commit_as me@example.com "Me Myself"
    STUB_PR_JSON="$pr_json" STUB_FAIL=api facts
    assert_contains "reviews failure: unclear" "could not read the reviews of PR #7" "$UNCLEAR"
}

test_behind_count() {
    new_repo
    commit_as me@example.com "Me Myself"
    git checkout -q main
    commit_as other@example.com "Other" 2
    git_quiet push origin main
    git_quiet fetch origin
    git checkout -q feature
    facts
    assert_eq "behind count" 2 "$BEHIND"
    assert_eq "base commits are not branch commits" "" "$OTHER_AUTHORS"
}

test_remote_sha_reported() {
    new_repo
    commit_as me@example.com "Me Myself"
    git_quiet push origin feature
    facts
    assert_eq "remote sha" "$(git rev-parse HEAD)" "$REMOTE_SHA"
    assert_eq "pushed branch: clear" "" "$UNCLEAR"
}

test_refuses_remote_ahead() {
    new_repo
    commit_as me@example.com "Me Myself"
    git_quiet push origin feature
    local other
    other=$(mktemp -d "${TESTTMP}/other.XXXXXX")
    git clone -q -b feature "$(git remote get-url origin)" "$other" 2>/dev/null
    git -C "$other" -c user.name=Bob -c user.email=bob@example.com -c commit.gpgsign=false \
        commit -q --allow-empty -m "remote work"
    git -C "$other" push -q origin feature 2>/dev/null
    facts
    assert_eq "remote ahead: exit 1" 1 "$rc"
    assert_contains "remote ahead: message" "has 1 commit(s) that HEAD does not have" "$err"
    assert_eq "remote ahead: no strategy" "" "$STRATEGY"
}

test_refuses_base_branch() {
    new_repo
    git checkout -q main
    facts
    assert_eq "base branch: exit 1" 1 "$rc"
    assert_contains "base branch: message" "is the base branch" "$err"
}

test_refuses_default_branch_when_stacked() {
    new_repo
    git checkout -q main
    local out
    rc=0
    out=$("$FACTS" origin/main parent main 2>"${TESTTMP}/err") || rc=$?
    assert_eq "default branch under a stacked base: exit 1" 1 "$rc"
    assert_eq "default branch under a stacked base: no output" "" "$out"
}

test_refuses_detached_head() {
    new_repo
    commit_as me@example.com "Me Myself"
    git checkout -q --detach
    facts
    assert_eq "detached: exit 1" 1 "$rc"
    assert_contains "detached: message" "detached" "$err"
}

test_refuses_dirty_tree() {
    new_repo
    commit_as me@example.com "Me Myself"
    touch untracked.txt
    facts
    assert_eq "dirty: exit 1" 1 "$rc"
    assert_contains "dirty: message" "uncommitted changes" "$err"
}

test_refuses_operation_in_progress() {
    new_repo
    commit_as me@example.com "Me Myself"
    mkdir "$(git rev-parse --git-dir)/rebase-merge"
    facts
    assert_eq "rebase in progress: exit 1" 1 "$rc"
    assert_contains "rebase in progress: message" "in progress" "$err"
}

test_no_children_leaves_stacked_empty() {
    stacked_repo
    facts
    assert_eq "no children: STACKED empty" "" "$STACKED"
    assert_eq "no children: STACKED_PRS empty" "" "$STACKED_PRS"
    assert_eq "no children: rebase" rebase "$STRATEGY"
}

test_child_pr_picks_merge() {
    new_repo
    commit_as me@example.com "Me Myself" 4
    git_quiet push origin feature
    child_branch child feature
    stub_children feature "[$(pr_row 12 child)]"
    facts
    assert_eq "child PR: exit 0" 0 "$rc"
    assert_eq "child PR: merge" merge "$STRATEGY"
    assert_contains "child PR: reason names the PR" "#12" "$REASON"
    assert_contains "child PR: reason" "a merge does not rewrite the commits they are built on" "$REASON"
    assert_not_contains "child PR: reason makes no claim about diffs" diff "$REASON"
    assert_eq "child PR: STACKED_PRS" "#12" "$STACKED_PRS"
}

test_reviewers_win_over_child() {
    new_repo
    commit_as me@example.com "Me Myself" 5
    git_quiet push origin feature
    child_branch child feature
    stub_children feature "[$(pr_row 12 child)]"
    STUB_PR_JSON="$pr_json" \
        STUB_REVIEWS_JSON='[{"state":"COMMENTED","user":{"login":"alice","type":"User"}}]' facts
    assert_eq "reviewers over child: merge" merge "$STRATEGY"
    assert_eq "reviewers over child: reason unchanged" "PR #7 has reviews from alice" "$REASON"
    assert_eq "reviewers over child: child still listed" "#12" "$STACKED_PRS"
}

test_other_authors_win_over_child() {
    new_repo
    commit_as me@example.com "Me Myself"
    commit_as bob@example.com "Bob Builder"
    git_quiet push origin feature
    child_branch child feature
    stub_children feature "[$(pr_row 12 child)]"
    facts
    assert_eq "other authors over child: merge" merge "$STRATEGY"
    assert_eq "other authors over child: reason unchanged" "the branch has commits from bob@example.com" "$REASON"
}

test_grandchild_listed_at_level_two() {
    stacked_repo
    child_branch child feature
    child_branch grandchild child
    stub_children feature "[$(pr_row 12 child)]"
    stub_children child "[$(pr_row 15 grandchild)]"
    facts
    assert_eq "grandchild: STACKED_PRS in breadth-first order" "#12, #15" "$STACKED_PRS"
    assert_eq "grandchild: child level" 1 "$(stacked_field child level)"
    assert_eq "grandchild: child parent" feature "$(stacked_field child parent)"
    assert_eq "grandchild: child parent_sha is REMOTE_SHA" "$REMOTE_SHA" "$(stacked_field child parent_sha)"
    assert_eq "grandchild: child lease" "$(origin_sha child)" "$(stacked_field child lease)"
    assert_eq "grandchild: level" 2 "$(stacked_field grandchild level)"
    assert_eq "grandchild: parent" child "$(stacked_field grandchild parent)"
    assert_eq "grandchild: parent_sha is the child's lease" "$(origin_sha child)" "$(stacked_field grandchild parent_sha)"
    assert_eq "grandchild: eligible" yes "$(stacked_field grandchild eligible)"
}

test_slash_branch_names_are_followed() {
    stacked_repo
    child_branch me/child feature
    child_branch me/grandchild me/child
    stub_children feature "[$(pr_row 12 me/child)]"
    stub_children me/child "[$(pr_row 15 me/grandchild)]"
    facts
    assert_eq "slash names: both listed" "#12, #15" "$STACKED_PRS"
    assert_eq "slash names: grandchild parent" me/child "$(stacked_field me/grandchild parent)"
    assert_eq "slash names: grandchild eligible" yes "$(stacked_field me/grandchild eligible)"
}

test_cycle_stops() {
    stacked_repo
    child_branch child feature
    stub_children feature "[$(pr_row 12 child)]"
    stub_children child "[$(pr_row 99 feature)]"
    facts
    assert_eq "cycle: exit 0" 0 "$rc"
    assert_eq "cycle: child listed once" 1 "$(stacked_rows_for child)"
    assert_eq "cycle: the current branch is never listed" 0 "$(stacked_rows_for feature)"
    assert_eq "cycle: STACKED_PRS" "#12" "$STACKED_PRS"
}

test_fork_prs_with_shared_head_names_are_listed() {
    stacked_repo
    stub_children feature "[$(pr_row 12 main alice true), $(pr_row 13 main bob true), $(pr_row 14 feature carol true)]"
    facts
    assert_eq "fork heads: exit 0" 0 "$rc"
    assert_eq "fork heads: every PR listed" "#12, #13, #14" "$STACKED_PRS"
    assert_eq "fork heads: merge" merge "$STRATEGY"
}

test_fork_pr_named_like_branch_picks_merge() {
    stacked_repo
    stub_children feature "[$(pr_row 14 feature carol true)]"
    facts
    assert_eq "fork named like the branch: listed" "#14" "$STACKED_PRS"
    assert_eq "fork named like the branch: merge" merge "$STRATEGY"
}

# chain <length> -> pushes b1..b<length>, each stacked on the one before, and stubs their PRs.
chain() {
    local parent=feature i
    for ((i = 1; i <= $1; i++)); do
        child_branch "b$i" "$parent"
        stub_children "$parent" "[$(pr_row $((20 + i)) "b$i")]"
        parent="b$i"
    done
}

test_depth_cap_is_unclear() {
    stacked_repo
    chain 6
    facts
    assert_eq "depth cap: exit 0" 0 "$rc"
    assert_contains "depth cap: unclear" "more than 5 levels" "$UNCLEAR"
    assert_eq "depth cap: sixth level not listed" 0 "$(stacked_rows_for b6)"
    assert_eq "depth cap: first child listed" 1 "$(stacked_field b1 level)"
}

test_chain_at_depth_cap_is_clear() {
    stacked_repo
    chain 5
    facts
    assert_eq "chain of five: clear" "" "$UNCLEAR"
    assert_eq "chain of five: deepest level" 5 "$(stacked_field b5 level)"
}

test_base_lookup_failure_is_unclear() {
    new_repo
    commit_as me@example.com "Me Myself" 4
    git_quiet push origin feature
    child_branch child feature
    stub_children feature "[$(pr_row 12 child)]"
    STUB_FAIL=pr-base facts
    assert_eq "base lookup failure: exit 0" 0 "$rc"
    assert_eq "base lookup failure: STACKED empty" "" "$STACKED"
    assert_contains "base lookup failure: unclear" "could not list the PRs stacked on feature" "$UNCLEAR"
    assert_eq "base lookup failure: strategy from the old cascade" squash "$STRATEGY"
}

test_grandchild_lookup_failure_is_unclear() {
    stacked_repo
    child_branch child feature
    stub_children feature "[$(pr_row 12 child)]"
    STUB_FAIL_BASE=child facts
    assert_eq "grandchild lookup failure: child listed" "#12" "$STACKED_PRS"
    assert_contains "grandchild lookup failure: unclear" "could not list the PRs stacked on child" "$UNCLEAR"
}

test_full_page_is_unclear() {
    stacked_repo
    local rows="" i
    for ((i = 1; i <= 100; i++)); do
        rows+="${rows:+,}$(pr_row $((100 + i)) "ghost-$i")"
    done
    stub_children feature "[$rows]"
    facts
    assert_eq "full page: exit 0" 0 "$rc"
    assert_contains "full page: unclear" "100 or more stacked PRs" "$UNCLEAR"
    assert_eq "full page: missing heads are ineligible" no "$(stacked_field ghost-1 eligible)"
}

test_login_failure_makes_all_ineligible() {
    stacked_repo
    child_branch child feature
    child_branch grandchild child
    stub_children feature "[$(pr_row 12 child)]"
    stub_children child "[$(pr_row 15 grandchild)]"
    STUB_FAIL=api-user facts
    assert_eq "login failure: exit 0" 0 "$rc"
    assert_eq "login failure: child ineligible" no "$(stacked_field child eligible)"
    assert_contains "login failure: child reason" "could not read your GitHub login" "$(stacked_field child reason)"
    assert_eq "login failure: grandchild ineligible" no "$(stacked_field grandchild eligible)"
    assert_contains "login failure: grandchild reason" "could not read your GitHub login" "$(stacked_field grandchild reason)"
    assert_eq "login failure: unclear" set "${UNCLEAR:+set}"
}

test_no_login_call_without_children() {
    stacked_repo
    STUB_FAIL=api-user facts
    assert_eq "no children, login failure: clear" "" "$UNCLEAR"
}

test_other_author_child_is_ineligible() {
    stacked_repo
    local author i=0
    local authors=(alice app/posthog "posthog[bot]")
    local rows=""
    for author in "${authors[@]}"; do
        i=$((i + 1))
        child_branch "c$i" feature
        rows+="${rows:+,}$(pr_row $((30 + i)) "c$i" "$author")"
    done
    stub_children feature "[$rows]"
    facts
    i=0
    for author in "${authors[@]}"; do
        i=$((i + 1))
        assert_eq "author $author: recorded" "$author" "$(stacked_field "c$i" author)"
        assert_refused "author $author" "c$i" "$author"
    done
}

test_author_login_compared_case_insensitively() {
    stacked_repo
    child_branch child feature
    stub_children feature "[$(pr_row 12 child Me)]"
    facts
    assert_eq "author Me, login me: eligible" yes "$(stacked_field child eligible)"
    stub_children feature "[$(pr_row 12 child me)]"
    STUB_USER=Me facts
    assert_eq "author me, login Me: eligible" yes "$(stacked_field child eligible)"
}

test_cross_repo_child_is_ineligible() {
    stacked_repo
    child_branch forkchild feature
    child_branch forkgrandchild forkchild
    stub_children feature "[$(pr_row 12 forkchild me true)]"
    stub_children forkchild "[$(pr_row 13 forkgrandchild)]"
    facts
    assert_eq "cross repo: recorded" true "$(stacked_field forkchild cross_repo)"
    assert_eq "cross repo: ineligible" no "$(stacked_field forkchild eligible)"
    assert_contains "cross repo: reason" fork "$(stacked_field forkchild reason)"
    assert_eq "cross repo: no lease from origin's same-named branch" - "$(stacked_field forkchild lease)"
    assert_eq "cross repo: its children are not listed" 0 "$(stacked_rows_for forkgrandchild)"
    assert_eq "cross repo: STACKED_PRS" "#12" "$STACKED_PRS"
}

# A fork's branch name comes from someone else, and both scripts eval STACKED.
test_fork_head_with_shell_syntax_round_trips() {
    stacked_repo
    local name='x$(touch pwned)`touch pwned2`"q'"'"
    stub_children feature "[$(jq -cn --arg head "$name" '{number: 12, headRefName: $head, author: {login: "alice"}, isCrossRepository: true}')]"
    facts
    assert_eq "shell syntax: exit 0" 0 "$rc"
    assert_eq "shell syntax: head kept literally" "$name" "$(awk -F'\t' '{ print $3 }' <<<"$STACKED")"
    assert_eq "shell syntax: nothing ran" "" "$(ls pwned pwned2 2>/dev/null)"
}

test_null_author_keeps_columns() {
    stacked_repo
    child_branch child feature
    child_branch grandchild child
    stub_children feature '[{"number":12,"headRefName":"child","author":null,"isCrossRepository":false}]'
    stub_children child "[$(pr_row 15 grandchild)]"
    facts
    assert_eq "null author: author" - "$(stacked_field child author)"
    assert_eq "null author: cross_repo" false "$(stacked_field child cross_repo)"
    assert_refused "null author" child "its author is -"
    assert_eq "null author: grandchild listed" 1 "$(stacked_rows_for grandchild)"
}

test_remote_only_child_lease_is_fetched() {
    stacked_repo
    local other
    other=$(mktemp -d "${TESTTMP}/other.XXXXXX")
    git clone -q -b feature "$(git remote get-url origin)" "$other" 2>/dev/null
    git -C "$other" checkout -q -b child
    git -C "$other" -c user.name="Me Myself" -c user.email=me@example.com -c commit.gpgsign=false \
        commit -q --allow-empty -m "child work"
    git -C "$other" push -q origin child 2>/dev/null
    stub_children feature "[$(pr_row 12 child)]"
    facts
    assert_eq "remote-only child: lease fetched" "$(origin_sha child)" "$(stacked_field child lease)"
    assert_eq "remote-only child: eligible" yes "$(stacked_field child eligible)"
}

test_worktree_list_failure_is_ineligible() {
    local_state_repo
    git_quiet branch -D child
    fail_worktree_list
    facts
    restore_git
    assert_eq "worktree list fails: exit 0" 0 "$rc"
    assert_refused "worktree list fails" child "git worktree list failed"
}

# local_state_repo -> a pushed child with two commits, stubbed as PR #12.
local_state_repo() {
    stacked_repo
    child_branch child feature 2
    stub_children feature "[$(pr_row 12 child)]"
}

test_local_absent_is_eligible() {
    local_state_repo
    git_quiet branch -D child
    facts
    assert_eq "local absent: state" absent "$(stacked_field child local)"
    assert_eq "local absent: eligible" yes "$(stacked_field child eligible)"
    assert_eq "local absent: no reason" - "$(stacked_field child reason)"
}

test_local_same_is_eligible() {
    local_state_repo
    facts
    assert_eq "local same: state" same "$(stacked_field child local)"
    assert_eq "local same: eligible" yes "$(stacked_field child eligible)"
    assert_eq "local same: no reason" - "$(stacked_field child reason)"
}

test_local_ahead_is_ineligible() {
    local_state_repo
    git checkout -q child
    commit_file local-work.txt
    git checkout -q feature
    facts
    assert_eq "local ahead: state" ahead "$(stacked_field child local)"
    assert_refused "local ahead" child ahead
}

test_local_behind_is_ineligible() {
    local_state_repo
    git branch -f child child~1
    facts
    assert_eq "local behind: state" behind "$(stacked_field child local)"
    assert_refused "local behind" child behind
}

test_local_diverged_is_ineligible() {
    local_state_repo
    git branch -f child child~1
    git checkout -q child
    commit_file local-work.txt
    git checkout -q feature
    facts
    assert_eq "local diverged: state" diverged "$(stacked_field child local)"
    assert_refused "local diverged" child diverged
}

test_child_checked_out_in_other_worktree() {
    local_state_repo
    local wt
    wt=$(new_worktree)
    git worktree add -q "$wt" child
    facts
    assert_eq "checked out elsewhere: worktree" "$wt" "$(stacked_field child worktree)"
    assert_refused "checked out elsewhere" child "$wt"
}

test_child_mid_rebase_in_other_worktree() {
    local_state_repo
    git checkout -q -b clash feature
    echo clash >child-0.txt
    git add child-0.txt
    git_quiet commit -m clash
    git checkout -q feature
    local wt
    wt=$(new_worktree)
    git worktree add -q "$wt" child
    git -C "$wt" -c commit.gpgsign=false rebase clash >/dev/null 2>&1 || true
    assert_contains "mid rebase: fixture shows a detached worktree" detached "$(git worktree list --porcelain)"
    facts
    assert_eq "mid rebase: worktree" "$wt" "$(stacked_field child worktree)"
    assert_refused "mid rebase" child "$wt"
}

# detached_worktree_git_dir <wt> -> checks out child detached at <wt> and prints its git dir.
detached_worktree_git_dir() {
    git worktree add -q --detach "$1" child
    git -C "$1" rev-parse --absolute-git-dir
}

test_child_rebase_apply_in_other_worktree() {
    local_state_repo
    local wt gd
    wt=$(new_worktree)
    gd=$(detached_worktree_git_dir "$wt")
    mkdir "$gd/rebase-apply"
    echo refs/heads/child >"$gd/rebase-apply/head-name"
    facts
    assert_eq "rebase-apply: worktree" "$wt" "$(stacked_field child worktree)"
    assert_refused "rebase-apply" child "$wt"
}

test_child_bisect_in_other_worktree() {
    local_state_repo
    local wt gd
    wt=$(new_worktree)
    gd=$(detached_worktree_git_dir "$wt")
    echo child >"$gd/BISECT_START"
    facts
    assert_eq "bisect elsewhere: worktree" "$wt" "$(stacked_field child worktree)"
    assert_refused "bisect elsewhere" child "$wt"
}

test_child_bisect_in_current_worktree() {
    local_state_repo
    echo child >"$(git rev-parse --absolute-git-dir)/BISECT_START"
    facts
    assert_eq "bisect here: worktree" "$PWD" "$(stacked_field child worktree)"
    assert_refused "bisect here" child "$PWD"
}

test_child_with_merge_commit_is_ineligible() {
    stacked_repo
    git checkout -q -b child feature
    commit_file child-0.txt
    git checkout -q -b side
    commit_file side.txt
    git checkout -q child
    git_quiet merge --no-ff side -m "merge side"
    git_quiet push origin child
    git checkout -q feature
    stub_children feature "[$(pr_row 12 child)]"
    facts
    assert_refused "merge commit" child "merge commit"
}

test_child_missing_parent_tip_is_ineligible() {
    stacked_repo
    child_branch child feature
    commit_as me@example.com "Me Myself"
    git_quiet push origin feature
    stub_children feature "[$(pr_row 12 child)]"
    facts
    assert_eq "missing parent tip: parent_sha is the new remote tip" "$(git rev-parse HEAD)" "$(stacked_field child parent_sha)"
    assert_refused "missing parent tip" child "does not contain"
}

test_child_head_default_is_ineligible() {
    stacked_repo
    git_quiet push origin feature:main
    git_quiet branch -D main
    child_branch under-main feature
    stub_children feature "[$(pr_row 20 main)]"
    stub_children main "[$(pr_row 21 under-main)]"
    facts
    assert_refused "head is the default branch" main main
    assert_eq "head is the default branch: its children are not listed" 0 "$(stacked_rows_for under-main)"
}

test_child_head_base_is_ineligible() {
    new_repo
    git_quiet push origin main:develop
    git_quiet fetch origin
    commit_as me@example.com "Me Myself"
    git_quiet push origin feature
    git_quiet push origin feature:develop
    stub_children feature "[$(pr_row 20 develop)]"
    facts origin/develop develop main
    assert_eq "head is the base: exit 0" 0 "$rc"
    assert_refused "head is the base" develop develop
}

test_child_missing_on_origin_is_ineligible() {
    stacked_repo
    stub_children feature "[$(pr_row 12 ghost)]"
    facts
    assert_eq "missing on origin: exit 0" 0 "$rc"
    assert_eq "missing on origin: ineligible" no "$(stacked_field ghost eligible)"
    assert_eq "missing on origin: no lease" - "$(stacked_field ghost lease)"
}

test_unknown_parent_tip_is_ineligible() {
    stacked_repo
    child_branch ghostkid feature
    stub_children feature "[$(pr_row 12 ghost)]"
    stub_children ghost "[$(pr_row 15 ghostkid)]"
    facts
    assert_eq "unknown parent tip: exit 0" 0 "$rc"
    assert_refused "unknown parent tip" ghostkid "parent's tip is unknown"
}

test_stacked_round_trips_with_sentinels() {
    local_state_repo
    git_quiet branch -D child
    facts
    local level pr head parent parent_sha author cross_repo lease local_state worktree eligible reason
    IFS=$'\t' read -r level pr head parent parent_sha author cross_repo lease local_state worktree eligible reason <<<"$STACKED"
    assert_eq "round trip: twelve columns" 12 "$(awk -F'\t' '{ print NF }' <<<"$STACKED")"
    assert_eq "round trip: level" 1 "$level"
    assert_eq "round trip: pr" 12 "$pr"
    assert_eq "round trip: head" child "$head"
    assert_eq "round trip: parent" feature "$parent"
    assert_eq "round trip: parent_sha" "$REMOTE_SHA" "$parent_sha"
    assert_eq "round trip: author" me "$author"
    assert_eq "round trip: cross_repo" false "$cross_repo"
    assert_eq "round trip: lease" "$(origin_sha child)" "$lease"
    assert_eq "round trip: local" absent "$local_state"
    assert_eq "round trip: worktree" - "$worktree"
    assert_eq "round trip: eligible" yes "$eligible"
    assert_eq "round trip: reason" - "$reason"
    assert_eq "round trip: HEAD_SHA" "$(git rev-parse HEAD)" "$HEAD_SHA"
}

# origin_git_dir -> prints the path of the bare origin repository.
origin_git_dir() {
    git remote get-url origin
}

test_stale_default_name_is_ineligible() {
    stacked_repo
    child_branch trunk feature
    child_branch under-trunk trunk
    git --git-dir="$(origin_git_dir)" symbolic-ref HEAD refs/heads/trunk
    stub_children feature "[$(pr_row 20 trunk)]"
    stub_children trunk "[$(pr_row 21 under-trunk)]"
    facts
    assert_refused "head is origin's default branch" trunk "trunk, the base or default branch"
    assert_eq "head is origin's default branch: its children are not listed" 0 "$(stacked_rows_for under-trunk)"
    assert_eq "head is origin's default branch: PROTECTED" $'main\nmain\ntrunk' "$PROTECTED"
}

test_unreadable_remote_default_makes_all_ineligible() {
    stacked_repo
    child_branch child feature
    git --git-dir="$(origin_git_dir)" symbolic-ref HEAD refs/heads/unborn
    stub_children feature "[$(pr_row 12 child)]"
    facts
    assert_eq "unreadable default: exit 0" 0 "$rc"
    assert_refused "unreadable default" child "could not read origin's default branch"
    assert_contains "unreadable default: unclear" "could not read origin's default branch" "$UNCLEAR"
}

test_child_with_unpushed_parent_commits_is_ineligible() {
    stacked_repo
    commit_as me@example.com "Me Myself" 2
    child_branch child feature
    stub_children feature "[$(pr_row 12 child)]"
    facts
    assert_eq "unpushed parent commits: exit 0" 0 "$rc"
    assert_refused "unpushed parent commits" child "commits of its parent branch that origin lacks"
}

test_head_with_two_prs_is_ineligible() {
    stacked_repo
    child_branch middle feature
    child_branch top middle
    child_branch above-top top
    stub_children feature "[$(pr_row 12 middle), $(pr_row 13 top)]"
    stub_children middle "[$(pr_row 14 top)]"
    stub_children top "[$(pr_row 16 above-top)]"
    facts
    assert_eq "two PRs from one head: every PR listed" "#12, #13, #14, #16" "$STACKED_PRS"
    assert_eq "two PRs from one head: both rows ineligible" $'no\nno' "$(stacked_field top eligible)"
    assert_contains "two PRs from one head: reason" "more than one open PR in this stack has the branch top" "$(stacked_field top reason)"
    assert_eq "two PRs from one head: the other branch stays eligible" yes "$(stacked_field middle eligible)"
    assert_eq "two PRs from one head: its children are listed once" 1 "$(stacked_rows_for above-top)"
}

test_case_variant_branch_in_other_worktree() {
    stacked_repo
    child_branch topic feature
    git branch -m topic renaming
    git branch -m renaming Topic
    local wt
    wt=$(new_worktree)
    git worktree add -q "$wt" Topic
    stub_children feature "[$(pr_row 12 topic)]"
    facts
    assert_eq "case variant: worktree" "$wt" "$(stacked_field topic worktree)"
    assert_eq "case variant: ineligible" no "$(stacked_field topic eligible)"
    assert_contains "case variant: reason" "it is in use in $wt" "$(stacked_field topic reason)"
}

test_child_bisect_in_missing_worktree() {
    local_state_repo
    local wt gd
    wt=$(new_worktree)
    gd=$(detached_worktree_git_dir "$wt")
    echo child >"$gd/BISECT_START"
    mv "$wt" "$wt.unmounted"
    facts
    assert_eq "bisect in a missing worktree: worktree" "$wt" "$(stacked_field child worktree)"
    assert_refused "bisect in a missing worktree" child "$wt"
}

test_child_in_update_refs_of_other_rebase() {
    local_state_repo
    local wt gd
    wt=$(new_worktree)
    gd=$(detached_worktree_git_dir "$wt")
    mkdir "$gd/rebase-merge"
    echo refs/heads/upper >"$gd/rebase-merge/head-name"
    printf 'refs/heads/child\n%s\n%s\n' "$(git rev-parse child)" "$(git rev-parse child)" >"$gd/rebase-merge/update-refs"
    facts
    assert_eq "update-refs: worktree" "$wt" "$(stacked_field child worktree)"
    assert_refused "update-refs" child "$wt"
}

test_unreadable_local_branch_is_ineligible() {
    local_state_repo
    echo 0123456789abcdef0123456789abcdef01234567 >"$(git rev-parse --absolute-git-dir)/refs/heads/child"
    facts
    assert_eq "unreadable local branch: exit 0" 0 "$rc"
    assert_eq "unreadable local branch: state" diverged "$(stacked_field child local)"
    assert_refused "unreadable local branch" child diverged
}

test_tab_in_worktree_path_keeps_columns() {
    local_state_repo
    local wt
    wt="$(new_worktree)"$'\t'"x"
    git worktree add -q "$wt" child
    facts
    assert_eq "tab in path: twelve columns" 12 "$(awk -F'\t' '{ print NF }' <<<"$STACKED")"
    assert_eq "tab in path: eligible column" no "$(stacked_field child eligible)"
    assert_contains "tab in path: reason column" "it is in use in" "$(stacked_field child reason)"
}

# origin_url_alias <url> -> makes origin's configured URL <url>, which git
# rewrites to the bare origin's path for every fetch and push.
origin_url_alias() {
    git config "url.$(origin_git_dir).insteadOf" "$1"
    git remote set-url origin "$1"
}

test_gh_repo_matches_https_origin() {
    local_state_repo
    origin_url_alias https://github.com/Acme/Widgets.git
    STUB_REPO=acme/widgets facts
    assert_eq "https origin: eligible" yes "$(stacked_field child eligible)"
    assert_eq "https origin: clear" "" "$UNCLEAR"
}

test_gh_repo_matches_ssh_origin() {
    local_state_repo
    origin_url_alias git@github.com:acme/widgets
    STUB_REPO=Acme/Widgets facts
    assert_eq "ssh origin: eligible" yes "$(stacked_field child eligible)"
    assert_eq "ssh origin: clear" "" "$UNCLEAR"
}

test_gh_repo_other_than_origin_is_ineligible() {
    local url
    for url in https://github.com/me/widgets.git git@github.com:me/widgets.git ssh://git@github.com/me/widgets; do
        local_state_repo
        origin_url_alias "$url"
        STUB_REPO=acme/widgets facts
        assert_eq "gh repo differs from $url: exit 0" 0 "$rc"
        assert_refused "gh repo differs from $url" child "gh lists the PRs of acme/widgets, but origin is me/widgets"
        assert_contains "gh repo differs from $url: unclear" "gh lists the PRs of acme/widgets, but origin is me/widgets" "$UNCLEAR"
    done
}

test_unreadable_gh_repo_is_ineligible() {
    local_state_repo
    STUB_FAIL=repo-name facts
    assert_eq "unreadable gh repo: exit 0" 0 "$rc"
    assert_refused "unreadable gh repo" child "could not confirm that gh and origin name the same repository"
    assert_contains "unreadable gh repo: unclear" "could not confirm that gh and origin name the same repository" "$UNCLEAR"
}

test_unreadable_origin_repo_is_ineligible() {
    local_state_repo
    origin_url_alias widgets
    STUB_REPO=acme/widgets facts
    assert_eq "unreadable origin repo: exit 0" 0 "$rc"
    assert_refused "unreadable origin repo" child "could not confirm that gh and origin name the same repository"
}

test_repo_check_runs_without_children() {
    new_repo
    commit_as me@example.com "Me Myself"
    STUB_FAIL=repo-name facts
    assert_eq "no children, repo lookup failure: exit 0" 0 "$rc"
    assert_contains "no children, repo lookup failure: unclear" "could not confirm that gh and origin name the same repository" "$UNCLEAR"
    STUB_REPO=upstream/widgets facts
    assert_contains "no children, other repo: unclear" "gh lists the PRs of upstream/widgets, but origin is " "$UNCLEAR"
    assert_eq "no children, other repo: STACKED empty" "" "$STACKED"
    facts
    assert_eq "no children, same repo: clear" "" "$UNCLEAR"
}

test_no_pr_one_commit_rebases
test_threshold_commits_rebase
test_over_threshold_squashes
test_human_reviewer_merges
test_unknown_reviewer_merges_and_is_listed
test_recorded_bot_reviewer_ignored_even_on_a_team
test_unknown_org_is_unclear
test_recorded_human_author_is_classified
test_recorded_bot_author_ignored
test_bot_and_author_reviews_ignored
test_paginated_reviews
test_other_human_author_merges
test_bot_author_ignored
test_my_name_other_email_is_unclear
test_gh_pr_lookup_failure_is_unclear
test_gh_reviews_failure_is_unclear
test_unreadable_reviews_are_unclear
test_behind_count
test_remote_sha_reported
test_refuses_remote_ahead
test_refuses_base_branch
test_refuses_default_branch_when_stacked
test_refuses_detached_head
test_refuses_dirty_tree
test_refuses_operation_in_progress
test_no_children_leaves_stacked_empty
test_child_pr_picks_merge
test_reviewers_win_over_child
test_other_authors_win_over_child
test_grandchild_listed_at_level_two
test_slash_branch_names_are_followed
test_cycle_stops
test_fork_prs_with_shared_head_names_are_listed
test_fork_pr_named_like_branch_picks_merge
test_depth_cap_is_unclear
test_chain_at_depth_cap_is_clear
test_base_lookup_failure_is_unclear
test_grandchild_lookup_failure_is_unclear
test_full_page_is_unclear
test_login_failure_makes_all_ineligible
test_no_login_call_without_children
test_other_author_child_is_ineligible
test_author_login_compared_case_insensitively
test_cross_repo_child_is_ineligible
test_unknown_parent_tip_is_ineligible
test_fork_head_with_shell_syntax_round_trips
test_null_author_keeps_columns
test_remote_only_child_lease_is_fetched
test_worktree_list_failure_is_ineligible
test_local_absent_is_eligible
test_local_same_is_eligible
test_local_ahead_is_ineligible
test_local_behind_is_ineligible
test_local_diverged_is_ineligible
test_child_checked_out_in_other_worktree
test_child_mid_rebase_in_other_worktree
test_child_rebase_apply_in_other_worktree
test_child_bisect_in_other_worktree
test_child_bisect_in_current_worktree
test_child_with_merge_commit_is_ineligible
test_child_missing_parent_tip_is_ineligible
test_child_head_default_is_ineligible
test_child_head_base_is_ineligible
test_child_missing_on_origin_is_ineligible
test_stacked_round_trips_with_sentinels
test_stale_default_name_is_ineligible
test_unreadable_remote_default_makes_all_ineligible
test_child_with_unpushed_parent_commits_is_ineligible
test_head_with_two_prs_is_ineligible
test_case_variant_branch_in_other_worktree
test_child_bisect_in_missing_worktree
test_child_in_update_refs_of_other_rebase
test_unreadable_local_branch_is_ineligible
test_tab_in_worktree_path_keeps_columns
test_gh_repo_matches_https_origin
test_gh_repo_matches_ssh_origin
test_gh_repo_other_than_origin_is_ineligible
test_unreadable_gh_repo_is_ineligible
test_unreadable_origin_repo_is_ineligible
test_repo_check_runs_without_children

echo ""
echo "Results: $passes passed, $failures failed"
if [[ "$failures" -gt 0 ]]; then
    exit 1
fi
