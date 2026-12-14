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
    mkdir -p "$dir/github.com/acme"
    git init -q --bare -b main "$dir/github.com/acme/origin.git"
    git clone -q "$dir/github.com/acme/origin.git" "$dir/work" 2>/dev/null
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
    local columns=(level pr head parent parent_sha author cross_repo) i
    for i in "${!columns[@]}"; do
        [[ "${columns[i]}" == "$2" ]] && break
    done
    awk -F'\t' -v head="$1" -v col=$((i + 1)) '$3 == head { print $col }' <<<"$STACKED"
}

stacked_rows_for() {
    awk -F'\t' -v head="$1" '$3 == head' <<<"$STACKED" | grep -c . || true
}

# facts [args...] -> runs the script and evals its output. It sets rc and err.
# The arguments default to origin/main main main. facts_env holds arguments
# for env, which change the script's environment.
facts_env=()
facts() {
    local out args=("$@")
    ((${#args[@]})) || args=(origin/main main main)
    rm -f "$STUB_PR_ARGS"
    rc=0
    BRANCH="" REMOTE_BRANCH="" ORG="" UNKNOWN="" PR="" PR_AUTHOR="" REVIEWERS="" OTHER_AUTHORS="" COMMITS="" BEHIND="" REMOTE_SHA="" STRATEGY="" REASON="" UNCLEAR="" STACKED="" STACKED_PRS=""
    out=$(env "${facts_env[@]}" "$FACTS" "${args[@]}" 2>"${TESTTMP}/err") || rc=$?
    err=$(cat "${TESTTMP}/err")
    eval "$out"
}

pr_json='[{"number":7,"author":{"login":"me"},"baseRefName":"main"}]'

# pr_list_arg <flag> -> prints the value `gh pr list` got for <flag>.
pr_list_arg() {
    sed -n "/^$1\$/{n;p;}" "$STUB_PR_ARGS"
}

# track <branch> <merge-ref> [remote] -> sets <branch>'s upstream.
track() {
    git config "branch.$1.remote" "${3:-origin}"
    git config "branch.$1.merge" "$2"
}

test_no_pr_one_commit_rebases() {
    new_repo
    commit_as me@example.com "Me Myself"
    facts
    assert_eq "no PR, one commit: exit 0" 0 "$rc"
    assert_eq "no PR, one commit: rebase" rebase "$STRATEGY"
    assert_eq "no PR, one commit: empty PR" "" "$PR"
    assert_eq "no PR, one commit: count" 1 "$COMMITS"
    assert_eq "no PR, one commit: exit 0" 0 "$rc"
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
    assert_eq "pushed branch: exit 0" 0 "$rc"
    assert_eq "no upstream: remote branch is the local name" feature "$REMOTE_BRANCH"
    assert_eq "no upstream: PR lookup uses the local name" feature "$(pr_list_arg --head)"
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

# renamed_session_repo -> a local branch "session" whose upstream is the pushed
# origin/security/foo.
renamed_session_repo() {
    new_repo
    commit_as me@example.com "Me Myself"
    git_quiet push origin HEAD:refs/heads/security/foo
    git branch -q -m session
    track session refs/heads/security/foo
}

pr_on_p_json='[{"number":7,"author":{"login":"me"},"baseRefName":"p"}]'

test_renamed_upstream_names_the_remote_branch() {
    renamed_session_repo
    STUB_PR_JSON="$pr_json" facts
    assert_eq "renamed upstream: exit 0" 0 "$rc"
    assert_eq "renamed upstream: branch keeps the local name" session "$BRANCH"
    assert_eq "renamed upstream: remote branch" security/foo "$REMOTE_BRANCH"
    assert_eq "renamed upstream: PR lookup uses the remote branch" security/foo "$(pr_list_arg --head)"
    assert_eq "renamed upstream: PR" 7 "$PR"
    assert_eq "renamed upstream: remote sha" "$(git rev-parse HEAD)" "$REMOTE_SHA"
    assert_contains "renamed upstream: unclear asks the user to confirm" \
        "pushes to origin/security/foo, which has another name" "$UNCLEAR"
}

test_renamed_upstream_ahead_refuses() {
    renamed_session_repo
    local other
    other=$(mktemp -d "${TESTTMP}/other.XXXXXX")
    git clone -q -b security/foo "$(git remote get-url origin)" "$other" 2>/dev/null
    git -C "$other" -c user.name=Bob -c user.email=bob@example.com -c commit.gpgsign=false \
        commit -q --allow-empty -m "remote work"
    git -C "$other" push -q origin security/foo 2>/dev/null
    facts
    assert_eq "renamed upstream ahead: exit 1" 1 "$rc"
    assert_contains "renamed upstream ahead: message" "origin/security/foo has 1 commit(s)" "$err"
}

# A child branch created with --track from a stacked parent has the parent as
# its upstream. The script cannot tell it from a renamed PR branch. UNCLEAR
# makes the skill ask before it rewrites history or pushes.
test_upstream_on_stacked_parent_is_unclear() {
    new_repo
    commit_as me@example.com "Me Myself"
    git_quiet push origin HEAD:refs/heads/parent
    git checkout -q -b child
    commit_as me@example.com "Me Myself"
    track child refs/heads/parent
    STUB_PR_JSON="$pr_json" facts
    assert_eq "upstream on stacked parent: remote branch" parent "$REMOTE_BRANCH"
    assert_contains "upstream on stacked parent: unclear" "confirm origin/parent is this branch's PR branch" "$UNCLEAR"
}

test_pr_on_another_base_refuses() {
    renamed_session_repo
    STUB_PR_JSON="$pr_on_p_json" facts
    assert_eq "PR on another base: exit 1" 1 "$rc"
    assert_contains "PR on another base: message" "PR #7 targets 'p', but the base given is 'main'" "$err"
    assert_eq "PR on another base: no strategy" "" "$STRATEGY"
}

test_several_merge_entries_use_the_first() {
    renamed_session_repo
    git config --add branch.session.merge refs/heads/integration
    facts
    assert_eq "several merge entries: remote branch" security/foo "$REMOTE_BRANCH"
}

test_pr_on_given_stacked_base_passes() {
    renamed_session_repo
    git_quiet push origin main:refs/heads/p
    git_quiet fetch origin
    STUB_PR_JSON="$pr_on_p_json" facts origin/p p main
    assert_eq "PR on the given stacked base: exit 0" 0 "$rc"
    assert_eq "PR on the given stacked base: PR" 7 "$PR"
}

test_excluded_or_foreign_upstream_uses_local_name() {
    local case
    for case in "refs/heads/main origin" "refs/heads/security/foo fork"; do
        new_repo
        commit_as me@example.com "Me Myself"
        # shellcheck disable=SC2086 # Splits the case into merge ref and remote.
        track feature $case
        facts
        assert_eq "upstream $case: local name" feature "$REMOTE_BRANCH"
        assert_eq "upstream $case: no remote sha" "" "$REMOTE_SHA"
    done
}

test_upstream_on_default_under_stacked_base_uses_local_name() {
    new_repo
    commit_as me@example.com "Me Myself"
    track feature refs/heads/main
    facts origin/main parent main
    assert_eq "upstream on default under a stacked base: local name" feature "$REMOTE_BRANCH"
}

test_upstream_on_stacked_base_uses_local_name() {
    new_repo
    commit_as me@example.com "Me Myself"
    git_quiet push origin main:refs/heads/parent
    git_quiet fetch origin
    track feature refs/heads/parent
    facts origin/parent parent main
    assert_eq "upstream on the stacked base: local name" feature "$REMOTE_BRANCH"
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

# Child PRs target the branch's name on origin, which a local branch under
# another name does not share.
test_renamed_upstream_roots_the_stack_at_the_remote_branch() {
    new_repo
    commit_as me@example.com "Me Myself"
    git_quiet push origin HEAD:refs/heads/feat
    git branch -q -m feat-local
    track feat-local refs/heads/feat
    stub_children feat "[$(pr_row 12 child), $(pr_row 14 feat)]"
    stub_children feat-local "[$(pr_row 99 stray)]"
    stub_children child "[$(pr_row 15 feat)]"
    facts
    assert_eq "renamed root: exit 0" 0 "$rc"
    assert_eq "renamed root: PRs on the remote branch are listed" "#12" "$STACKED_PRS"
    assert_eq "renamed root: parent" feat "$(stacked_field child parent)"
    assert_eq "renamed root: parent tip" "$(git rev-parse HEAD)" "$(stacked_field child parent_sha)"
    assert_eq "renamed root: level" 1 "$(stacked_field child level)"
    assert_eq "renamed root: a PR from the remote branch is not its own child" 0 "$(stacked_rows_for feat)"
    assert_eq "renamed root: PRs on the local name are not listed" 0 "$(stacked_rows_for stray)"
    assert_eq "renamed root: merge" merge "$STRATEGY"
}

test_pr_from_origins_branch_with_the_local_name_is_listed() {
    new_repo
    commit_as me@example.com "Me Myself"
    git_quiet push origin HEAD:refs/heads/feat
    git branch -q -m feat-local
    track feat-local refs/heads/feat
    stub_children feat "[$(pr_row 13 feat-local)]"
    facts
    assert_eq "head named like the local branch: listed" "#13" "$STACKED_PRS"
    assert_eq "head named like the local branch: parent" feat "$(stacked_field feat-local parent)"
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
    assert_eq "chain of five: exit 0" 0 "$rc"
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

# A fork's branch name comes from someone else. SKILL.md evals the STACKED value.
test_fork_head_with_shell_syntax_round_trips() {
    stacked_repo
    local name='x$(touch pwned)`touch pwned2`"q'"'"
    stub_children feature "[$(jq -cn --arg head "$name" '{number: 12, headRefName: $head, author: {login: "alice"}, isCrossRepository: true}')]"
    facts
    assert_eq "shell syntax: exit 0" 0 "$rc"
    assert_eq "shell syntax: head kept literally" "$name" "$(awk -F'\t' '{ print $3 }' <<<"$STACKED")"
    assert_eq "shell syntax: nothing ran" "" "$(ls pwned pwned2 2>/dev/null)"
}

# one_child_repo -> stacked_repo with a pushed child, stubbed as PR #12.
one_child_repo() {
    stacked_repo
    child_branch child feature
    stub_children feature "[$(pr_row 12 child)]"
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
    assert_eq "grandchild: level" 2 "$(stacked_field grandchild level)"
    assert_eq "grandchild: parent" child "$(stacked_field grandchild parent)"
    assert_eq "grandchild: parent_sha is the child's tip on origin" "$(origin_sha child)" "$(stacked_field grandchild parent_sha)"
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
    assert_eq "full page: heads missing on origin are listed" 1 "$(stacked_rows_for ghost-1)"
}

test_child_authors_are_recorded() {
    stacked_repo
    stub_children feature "[$(pr_row 31 c1 alice), $(pr_row 32 c2 app/posthog), $(pr_row 33 c3 "posthog[bot]")]"
    facts
    assert_eq "authors: human" alice "$(stacked_field c1 author)"
    assert_eq "authors: app" app/posthog "$(stacked_field c2 author)"
    assert_eq "authors: bot" "posthog[bot]" "$(stacked_field c3 author)"
}

test_cross_repo_child_is_listed_without_its_children() {
    stacked_repo
    child_branch forkchild feature
    child_branch forkgrandchild forkchild
    stub_children feature "[$(pr_row 12 forkchild me true)]"
    stub_children forkchild "[$(pr_row 13 forkgrandchild)]"
    facts
    assert_eq "cross repo: recorded" true "$(stacked_field forkchild cross_repo)"
    assert_eq "cross repo: its children are not listed" 0 "$(stacked_rows_for forkgrandchild)"
    assert_eq "cross repo: STACKED_PRS" "#12" "$STACKED_PRS"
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
    assert_eq "null author: grandchild listed" 1 "$(stacked_rows_for grandchild)"
}

test_child_head_default_is_not_searched() {
    stacked_repo
    git_quiet push origin feature:main
    child_branch under-main feature
    stub_children feature "[$(pr_row 20 main)]"
    stub_children main "[$(pr_row 21 under-main)]"
    facts
    assert_eq "head is the default branch: listed" "#20" "$STACKED_PRS"
    assert_eq "head is the default branch: its children are not listed" 0 "$(stacked_rows_for under-main)"
}

test_child_head_base_is_not_searched() {
    new_repo
    git_quiet push origin main:develop
    git_quiet fetch origin
    commit_as me@example.com "Me Myself"
    git_quiet push origin feature
    child_branch under-develop feature
    stub_children feature "[$(pr_row 20 develop)]"
    stub_children develop "[$(pr_row 21 under-develop)]"
    facts origin/develop develop main
    assert_eq "head is the base: exit 0" 0 "$rc"
    assert_eq "head is the base: listed" "#20" "$STACKED_PRS"
    assert_eq "head is the base: its children are not listed" 0 "$(stacked_rows_for under-develop)"
}

test_parent_missing_on_origin_gives_unknown_parent_tip() {
    stacked_repo
    child_branch ghostkid feature
    stub_children feature "[$(pr_row 12 ghost)]"
    stub_children ghost "[$(pr_row 15 ghostkid)]"
    facts
    assert_eq "parent missing on origin: exit 0" 0 "$rc"
    assert_eq "parent missing on origin: both listed" "#12, #15" "$STACKED_PRS"
    assert_eq "parent missing on origin: no parent tip" - "$(stacked_field ghostkid parent_sha)"
}

test_unpushed_branch_gives_unknown_parent_tip() {
    new_repo
    commit_as me@example.com "Me Myself"
    stub_children feature "[$(pr_row 12 child)]"
    facts
    assert_eq "unpushed branch: no parent tip" - "$(stacked_field child parent_sha)"
    assert_eq "unpushed branch: seven columns" 7 "$(awk -F'\t' '{ print NF }' <<<"$STACKED")"
}

test_head_with_two_prs_is_listed_twice_and_searched_once() {
    stacked_repo
    child_branch middle feature
    child_branch top middle
    child_branch above-top top
    stub_children feature "[$(pr_row 12 middle), $(pr_row 13 top)]"
    stub_children middle "[$(pr_row 14 top)]"
    stub_children top "[$(pr_row 16 above-top)]"
    facts
    assert_eq "two PRs from one head: every PR listed" "#12, #13, #14, #16" "$STACKED_PRS"
    assert_eq "two PRs from one head: both parents" $'feature\nmiddle' "$(stacked_field top parent)"
    assert_eq "two PRs from one head: its children are listed once" 1 "$(stacked_rows_for above-top)"
}

test_stacked_round_trips() {
    one_child_repo
    facts
    local level pr head parent parent_sha author cross_repo
    IFS=$'\t' read -r level pr head parent parent_sha author cross_repo <<<"$STACKED"
    assert_eq "round trip: seven columns" 7 "$(awk -F'\t' '{ print NF }' <<<"$STACKED")"
    assert_eq "round trip: level" 1 "$level"
    assert_eq "round trip: pr" 12 "$pr"
    assert_eq "round trip: head" child "$head"
    assert_eq "round trip: parent" feature "$parent"
    assert_eq "round trip: parent_sha" "$REMOTE_SHA" "$parent_sha"
    assert_eq "round trip: author" me "$author"
    assert_eq "round trip: cross_repo" false "$cross_repo"
}

# origin_url <fetch url> [push url] -> points origin at URLs that no git
# command can reach, so only the repository check has a result to assert.
origin_url() {
    git remote set-url origin "$1"
    [[ -z "${2:-}" ]] || git remote set-url --push origin "$2"
}

repo_note="so the PRs it found for this branch may be wrong"

# repo_check <origin url> <gh repo> -> runs the facts in a new repo whose
# origin is <origin url>. lib.sh sets an ssh command that fails, so no row
# connects to a host.
repo_check() {
    new_repo
    commit_as me@example.com "Me Myself"
    origin_url "$1"
    STUB_REPO="$2" facts
}

# The check compares owner and name only. The host, the port, the user, and
# the ssh command do not change the result.
test_repo_check_compares_owner_and_name() {
    local url
    while read -r url; do
        repo_check "$url" acme/Widgets
        assert_eq "same owner and name $url: exit 0" 0 "$rc"
        assert_not_contains "same owner and name $url: no repo note" "$repo_note" "$UNCLEAR"
    done <<'ROWS'
https://github.invalid/Acme/Widgets.git
https://token@github.invalid/acme/widgets
https://github.invalid:443/acme/widgets
https://github.invalid:8443/acme/widgets
https://other.invalid/acme/widgets.git
git@github.invalid:acme/widgets
git@github.invalid:/acme/widgets.git
github.invalid:acme/widgets
git@work-gh:acme/widgets.git
ssh://git@github.invalid/acme/widgets.git/
ssh://git@github.invalid:22/acme/widgets
ssh://git@github.invalid:0022/acme/widgets
ssh://git@github.invalid:2222/acme/widgets
ssh://deploy@work-gh/acme/widgets
ssh://work-gh/acme/widgets
ssh://git@ssh.github.com:443/acme/widgets.git
ssh://git@SSH.GitHub.com:443/acme/widgets
git+ssh://git@github.invalid/acme/widgets
ssh+git://git@github.invalid/acme/widgets.git
ROWS
    repo_check git@work-gh:acme/widgets acme/widgets
    SSH_CALLS="${TESTTMP}/row-ssh-calls" GIT_SSH_COMMAND="${TESTTMP}/bin/ssh -F /nonexistent" STUB_REPO=acme/widgets facts
    assert_contains "same owner and name under another ssh command: the command ran" "-F /nonexistent" "$(cat "${TESTTMP}/row-ssh-calls" 2>/dev/null)"
    assert_eq "same owner and name under another ssh command: exit 0" 0 "$rc"
    assert_not_contains "same owner and name under another ssh command: no repo note" "$repo_note" "$UNCLEAR"

    local id
    while read -r url id; do
        repo_check "$url" acme/widgets
        assert_eq "another owner or name $url: exit 0" 0 "$rc"
        assert_contains "another owner or name $url: unclear" "gh lists the PRs of acme/widgets, but origin is $id, $repo_note" "$UNCLEAR"
    done <<'ROWS'
https://github.invalid/me/widgets.git me/widgets
git@github.invalid:me/widgets.git me/widgets
ssh://git@github.invalid/me/widgets me/widgets
ssh://git@ssh.github.com:443/me/widgets me/widgets
git@work-gh:acme/gadgets acme/gadgets
https://github.invalid/acme/gadgets.git acme/gadgets
https://github.invalid/widgets/acme widgets/acme
ROWS

    while read -r url; do
        repo_check "$url" acme/widgets
        assert_eq "unparsed origin url $url: exit 0" 0 "$rc"
        assert_contains "unparsed origin url $url: unclear" "could not confirm that gh and origin name the same repository, $repo_note" "$UNCLEAR"
    done <<'ROWS'
file://github.invalid/acme/widgets
http://github.invalid/acme/widgets
git://github.invalid/acme/widgets
https://github.invalid/group/acme/widgets
https://github.invalid/widgets
widgets
../mirrors/acme/widgets.git
ROWS

    while read -r url; do
        repo_check "$url" acme/widgets
        assert_eq "origin url in a form the check does not read $url: exit 0" 0 "$rc"
        assert_contains "origin url in a form the check does not read $url: unclear" "$repo_note" "$UNCLEAR"
    done <<'ROWS'
git@[2001:db8::1]:acme/widgets.git
ssh://git@work-gh/acme/%77idgets.git
ROWS
}

test_second_push_url_other_than_gh_repo_is_unclear() {
    new_repo
    commit_as me@example.com "Me Myself"
    origin_url https://github.invalid/acme/widgets.git https://github.invalid/acme/widgets.git
    git remote set-url --add --push origin git@github.invalid:me/widgets.git
    STUB_REPO=acme/widgets facts
    assert_contains "second push url differs: unclear" "gh lists the PRs of acme/widgets, but origin is me/widgets" "$UNCLEAR"
}

test_unused_fetch_url_is_not_compared() {
    new_repo
    commit_as me@example.com "Me Myself"
    origin_url https://github.invalid/acme/widgets.git https://github.invalid/acme/widgets.git
    git remote set-url --add origin https://github.invalid/me/unused.git
    STUB_REPO=acme/widgets facts
    assert_eq "unused fetch url: exit 0" 0 "$rc"
    assert_not_contains "unused fetch url: no repo note" "$repo_note" "$UNCLEAR"
}

test_repo_mismatch_gives_no_parent_tips() {
    stacked_repo
    child_branch child feature
    child_branch grandchild child
    stub_children feature "[$(pr_row 12 child)]"
    stub_children child "[$(pr_row 15 grandchild)]"
    STUB_REPO=acme/widgets facts
    assert_eq "mismatch: both listed" "#12, #15" "$STACKED_PRS"
    assert_eq "mismatch: no parent tip for the child" - "$(stacked_field child parent_sha)"
    assert_eq "mismatch: no parent tip for the grandchild" - "$(stacked_field grandchild parent_sha)"
    assert_eq "mismatch: exit 0" 0 "$rc"
    assert_not_contains "mismatch: no second note about the tip" "could not read the tip" "$UNCLEAR"
}

test_unreadable_parent_tip_is_unclear() {
    stacked_repo
    child_branch ghostkid feature
    stub_children feature "[$(pr_row 12 ghost)]"
    stub_children ghost "[$(pr_row 15 ghostkid)]"
    facts
    assert_contains "unreadable parent tip: unclear" "could not read the tip of ghost on origin" "$UNCLEAR"
    stub_children ghost "[]"
    facts
    assert_eq "unreadable tip of a head with no PRs on it: exit 0" 0 "$rc"
    assert_eq "unreadable tip of a head with no PRs on it: clear" "" "$UNCLEAR"
}

test_failed_parent_tip_lookup_keeps_its_children() {
    stacked_repo
    child_branch child feature
    child_branch grandchild child
    stub_children feature "[$(pr_row 12 child)]"
    stub_children child "[$(pr_row 15 grandchild)]"
    printf '#!/usr/bin/env bash\n[[ "$*" == "ls-remote origin refs/heads/child" ]] && exit 128\nexec %q "$@"\n' "$(command -v git)" >"${TESTTMP}/bin/git"
    chmod +x "${TESTTMP}/bin/git"
    hash -r
    facts
    rm -f "${TESTTMP}/bin/git"
    hash -r
    assert_eq "failed tip lookup: exit 0" 0 "$rc"
    assert_eq "failed tip lookup: its children are listed" "#12, #15" "$STACKED_PRS"
    assert_eq "failed tip lookup: no parent tip" - "$(stacked_field grandchild parent_sha)"
    assert_contains "failed tip lookup: unclear" "could not read the tip of child on origin" "$UNCLEAR"
}

test_stacked_lookup_that_is_not_a_list_is_unclear() {
    local label answer
    while IFS='|' read -r label answer; do
        stacked_repo
        commit_as me@example.com "Me Myself" 4
        stub_children feature "$answer"
        facts
        assert_eq "lookup prints $label: exit 0" 0 "$rc"
        assert_contains "lookup prints $label: unclear" "could not list the PRs stacked on feature" "$UNCLEAR"
        assert_eq "lookup prints $label: nothing listed" "" "$STACKED_PRS"
    done <<'ROWS'
nothing|
an object|{}
null|null
a string|"none"
an object with a field|{"message":"Not Found"}
an empty list and then a list of one|[] [{"number":12,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
an empty list and then null|[] null
an empty list and then text|[]x
two empty lists|[] []
a list of an empty object|[{}]
a list of null|[null]
a PR with no number|[{"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a PR whose number is a string|[{"number":"12","headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a PR whose number is NaN|[{"number":NaN,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a PR whose number is 0|[{"number":0,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a PR whose number is -1|[{"number":-1,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a PR whose number is 1.5|[{"number":1.5,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a PR whose number is 1e1000|[{"number":1e1000,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a PR whose number is -1e1000|[{"number":-1e1000,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a PR whose number is null|[{"number":null,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a PR whose number is true|[{"number":true,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a PR whose number is a list|[{"number":[12],"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a whole PR and then a PR whose number is NaN|[{"number":12,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false},{"number":NaN,"headRefName":"other","author":{"login":"me"},"isCrossRepository":false}]
a PR whose author is NaN|[{"number":12,"headRefName":"child","author":{"login":NaN},"isCrossRepository":false}]
a PR whose author is a number|[{"number":12,"headRefName":"child","author":{"login":5},"isCrossRepository":false}]
a PR whose author holds a tab|[{"number":12,"headRefName":"child","author":{"login":"a\tb"},"isCrossRepository":false}]
a PR whose author is a string|[{"number":12,"headRefName":"child","author":"me","isCrossRepository":false}]
a PR whose head is a NUL character|[{"number":12,"headRefName":"\u0000","author":{"login":"me"},"isCrossRepository":true}]
a PR whose head holds a NUL character|[{"number":12,"headRefName":"ch\u0000ild","author":{"login":"me"},"isCrossRepository":true}]
a PR whose head holds a carriage return|[{"number":12,"headRefName":"a\rb","author":{"login":"me"},"isCrossRepository":true}]
a PR whose head holds a tab|[{"number":12,"headRefName":"a\tb","author":{"login":"me"},"isCrossRepository":true}]
a PR whose head is a tab|[{"number":12,"headRefName":"\t","author":{"login":"me"},"isCrossRepository":true}]
a PR whose head holds a newline|[{"number":12,"headRefName":"a\nb","author":{"login":"me"},"isCrossRepository":true}]
a PR whose head holds a backslash|[{"number":12,"headRefName":"a\\b","author":{"login":"me"},"isCrossRepository":true}]
a PR whose head is a number|[{"number":12,"headRefName":7,"author":{"login":"me"},"isCrossRepository":false}]
a PR with no head|[{"number":12,"author":{"login":"me"},"isCrossRepository":false}]
a PR with an empty head|[{"number":12,"headRefName":"","author":{"login":"me"},"isCrossRepository":false}]
a PR with no fork flag|[{"number":12,"headRefName":"child","author":{"login":"me"}}]
a PR whose fork flag is a string|[{"number":12,"headRefName":"child","author":{"login":"me"},"isCrossRepository":"false"}]
a whole PR and then a PR with no fork flag|[{"number":12,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false},{"number":15,"headRefName":"other","author":{"login":"me"}}]
ROWS
    local bytes
    while IFS='|' read -r label bytes; do
        stacked_repo
        commit_as me@example.com "Me Myself" 4
        mkdir -p "$STUB_CHILDREN_DIR"
        # shellcheck disable=SC2059
        printf "$bytes" >"${STUB_CHILDREN_DIR}/feature.json"
        facts
        assert_eq "lookup prints $label: exit 0" 0 "$rc"
        assert_contains "lookup prints $label: unclear" "could not list the PRs stacked on feature" "$UNCLEAR"
        assert_eq "lookup prints $label: nothing listed" "" "$STACKED_PRS"
    done <<'ROWS'
an empty list and then a NUL byte|[]\0
an empty list, a NUL byte, and a newline|[]\0\n
a NUL byte inside an empty list|[\0]
an empty list, a NUL byte, and a list of one|[]\0[{"number":12,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]
a list of one, a NUL byte, and text|[{"number":12,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]\0garbage
a list of one, a newline, and a NUL byte|[{"number":12,"headRefName":"child","author":{"login":"me"},"isCrossRepository":false}]\n\0
ROWS
    local number
    while read -r number; do
        stacked_repo
        stub_children feature "[{\"number\":$number,\"headRefName\":\"child\",\"author\":{\"login\":\"me\"},\"isCrossRepository\":false}]"
        facts
        assert_eq "lookup prints a PR whose number is $number: exit 0" 0 "$rc"
        assert_eq "lookup prints a PR whose number is $number: listed" "#$number" "$STACKED_PRS"
        assert_eq "lookup prints a PR whose number is $number: its row" "1 $number child feature $REMOTE_SHA me false" "$(tr '\t' ' ' <<<"$STACKED")"
        assert_eq "lookup prints a PR whose number is $number: clear" "" "$UNCLEAR"
    done <<'ROWS'
1
12
2147483648
ROWS
    # jq 1.6 prints this number in another form, and the lookup then fails.
    number=12345678901234567890
    stacked_repo
    stub_children feature "[{\"number\":$number,\"headRefName\":\"child\",\"author\":{\"login\":\"me\"},\"isCrossRepository\":false}]"
    facts
    if [[ -n "$STACKED_PRS" ]]; then
        assert_eq "lookup prints a PR whose number has 20 digits: listed with the same digits" "#$number" "$STACKED_PRS"
    else
        assert_contains "lookup prints a PR whose number has 20 digits: unclear" "could not list the PRs stacked on feature" "$UNCLEAR"
    fi

    stacked_repo
    stub_children feature "[]"
    facts
    assert_eq "lookup prints an empty list: exit 0" 0 "$rc"
    assert_eq "lookup prints an empty list: clear" "" "$UNCLEAR"
    stub_children feature "[$(pr_row 12 child)]"
    facts
    assert_eq "lookup prints a list of one: listed" "#12" "$STACKED_PRS"
    assert_eq "lookup prints a list of one: exit 0" 0 "$rc"
    assert_eq "lookup prints a list of one: clear" "" "$UNCLEAR"
}

# macOS tr and awk fail on UTF-8 bytes in another multibyte locale.
test_stacked_lookup_reads_the_same_rows_in_every_locale() {
    stacked_repo
    commit_as me@example.com "Me Myself" 4
    child_branch child/日本 feature
    child_branch 孫 child/日本
    stub_children feature "[$(pr_row 12 child/日本)]"
    stub_children child/日本 "[$(pr_row 15 孫)]"
    local label env_args
    while IFS='|' read -r label env_args; do
        read -ra facts_env <<<"$env_args"
        facts
        assert_eq "locale $label: exit 0" 0 "$rc"
        assert_eq "locale $label: both PRs listed" "#12, #15" "$STACKED_PRS"
        assert_eq "locale $label: strategy" merge "$STRATEGY"
        assert_eq "locale $label: clear" "" "$UNCLEAR"
        assert_eq "locale $label: child row" "1 12 child/日本 feature $REMOTE_SHA me false" "$(sed -n 1p <<<"$STACKED" | tr '\t' ' ')"
        assert_eq "locale $label: grandchild row" "2 15 孫 child/日本 $(origin_sha child/日本) me false" "$(sed -n 2p <<<"$STACKED" | tr '\t' ' ')"
    done <<'ROWS'
UTF-8 in LC_ALL|LC_ALL=en_US.UTF-8
C in LC_ALL|LC_ALL=C
eucJP in LC_ALL|LC_ALL=ja_JP.eucJP
eucJP in LANG alone|-u LC_ALL -u LC_CTYPE LANG=ja_JP.eucJP
eucJP in LC_CTYPE alone|-u LC_ALL LC_CTYPE=ja_JP.eucJP
SJIS in LC_ALL|LC_ALL=ja_JP.SJIS
GBK in LC_ALL|LC_ALL=zh_CN.GBK
Big5 in LC_ALL|LC_ALL=zh_TW.Big5
ROWS
    facts_env=()
}

# The walk's C locale ends with the walk, so printf %q prints the branch as the
# caller's locale does.
test_utf8_branch_is_read_and_quoted_in_the_callers_locale() {
    new_repo
    git checkout -q -b feat/日本
    commit_as me@example.com "Me Myself"
    git_quiet push origin feat/日本
    stub_children feat/日本 "[$(pr_row 12 child)]"
    local label env_args
    while IFS='|' read -r label env_args; do
        read -ra facts_env <<<"$env_args"
        facts
        assert_eq "UTF-8 branch, locale $label: exit 0" 0 "$rc"
        assert_eq "UTF-8 branch, locale $label: branch" feat/日本 "$BRANCH"
        assert_eq "UTF-8 branch, locale $label: clear" "" "$UNCLEAR"
        assert_eq "UTF-8 branch, locale $label: row" "1 12 child feat/日本 $(origin_sha feat/日本) me false" "$(tr '\t' ' ' <<<"$STACKED")"
        assert_eq "UTF-8 branch, locale $label: branch quoting" \
            "$(env "${facts_env[@]}" bash -c 'printf "BRANCH=%q\n" "$1"' _ feat/日本)" \
            "$(env "${facts_env[@]}" "$FACTS" origin/main main main 2>/dev/null | grep '^BRANCH=')"
    done <<'ROWS'
UTF-8 in LC_ALL|LC_ALL=en_US.UTF-8
C in LC_ALL|LC_ALL=C
eucJP in LC_ALL|LC_ALL=ja_JP.eucJP
eucJP in LANG alone|-u LC_ALL -u LC_CTYPE LANG=ja_JP.eucJP
eucJP in LC_CTYPE alone|-u LC_ALL LC_CTYPE=ja_JP.eucJP
SJIS in LC_ALL|LC_ALL=ja_JP.SJIS
GBK in LC_ALL|LC_ALL=zh_CN.GBK
Big5 in LC_ALL|LC_ALL=zh_TW.Big5
ROWS
    facts_env=()
}

# git ls-remote also lists a ref whose name ends with the pattern.
test_tips_come_from_the_exact_ref() {
    stacked_repo
    child_branch child feature
    child_branch grandchild child
    child_branch a/refs/heads/child feature
    child_branch a/refs/heads/feature feature
    stub_children feature "[$(pr_row 12 child)]"
    stub_children child "[$(pr_row 15 grandchild)]"
    facts
    assert_eq "exact ref: exit 0" 0 "$rc"
    assert_eq "exact ref: REMOTE_SHA" "$(git rev-parse feature)" "$REMOTE_SHA"
    assert_eq "exact ref: grandchild parent_sha" "$(git rev-parse child)" "$(stacked_field grandchild parent_sha)"
}

test_push_url_other_than_gh_repo_is_unclear() {
    new_repo
    commit_as me@example.com "Me Myself"
    origin_url https://github.invalid/acme/widgets.git git@github.invalid:me/widgets.git
    STUB_REPO=acme/widgets facts
    assert_contains "push url differs: unclear" "gh lists the PRs of acme/widgets, but origin is me/widgets" "$UNCLEAR"
}

test_rewritten_origin_url_is_compared_after_the_rewrite() {
    new_repo
    commit_as me@example.com "Me Myself"
    git config "url.$(git remote get-url origin).insteadOf" https://github.invalid/acme/widgets.git
    git remote set-url origin https://github.invalid/acme/widgets.git
    STUB_REPO=acme/widgets facts
    assert_contains "insteadOf: unclear" "gh lists the PRs of acme/widgets, but origin is " "$UNCLEAR"
}

test_unreadable_repo_is_unclear() {
    new_repo
    commit_as me@example.com "Me Myself"
    STUB_FAIL=repo-name facts
    assert_eq "unreadable gh repo: exit 0" 0 "$rc"
    assert_contains "unreadable gh repo: unclear" "could not confirm that gh and origin name the same repository, $repo_note" "$UNCLEAR"
    STUB_REPO=widgets facts
    assert_contains "unparsed gh repo: unclear" "could not confirm that gh and origin name the same repository" "$UNCLEAR"
    origin_url widgets
    STUB_REPO=acme/widgets facts
    assert_contains "unparsed origin url: unclear" "could not confirm that gh and origin name the same repository" "$UNCLEAR"
}

test_repo_mismatch_with_children_still_picks_merge() {
    one_child_repo
    STUB_REPO=acme/widgets facts
    assert_eq "mismatch with children: merge" merge "$STRATEGY"
    assert_contains "mismatch with children: unclear" "$repo_note" "$UNCLEAR"
}

# lib.sh is sourced again under an environment that names an ssh command in
# every way git reads one, as a caller of the suite could.
test_inherited_ssh_command_never_runs() {
    repo_check git@work-gh:acme/widgets acme/widgets
    assert_eq "inherited ssh command: the lookup of origin failed" "could not read origin/feature from the remote" "$UNCLEAR"
    assert_eq "inherited ssh command: no earlier test ran ssh" "" "$(cat "${TESTTMP}/ssh-calls" 2>/dev/null)"
    git config core.sshCommand "${TESTTMP}/bin/ssh"
    (
        export GIT_SSH_COMMAND="${TESTTMP}/bin/ssh" GIT_SSH="${TESTTMP}/bin/ssh"
        # shellcheck source=ai/skills/sync-branch/scripts/tests/lib.sh
        source "${SCRIPT_DIR}/lib.sh"
        STUB_REPO=acme/widgets "$FACTS" origin/main main main >/dev/null 2>&1
    ) || true
    assert_eq "inherited ssh command: it never ran" "" "$(cat "${TESTTMP}/ssh-calls" 2>/dev/null)"
}

# The exit trap deletes TESTTMP, so a failed mktemp must stop the suite before
# TESTTMP can name the launch directory. /bin/bash is used because its `cd ""`
# succeeds on macOS.
test_failed_mktemp_keeps_launch_directory() {
    [[ -z "${SYNC_BRANCH_NESTED_RUN:-}" ]] || return 0
    local dir nested_rc=0
    dir=$(mktemp -d "${TESTTMP}/launch.XXXXXX")
    mkdir "$dir/bin"
    printf '#!/bin/sh\nexit 1\n' >"$dir/bin/mktemp"
    chmod +x "$dir/bin/mktemp"
    (cd "$dir" && SYNC_BRANCH_NESTED_RUN=1 PATH="$dir/bin:$PATH" /bin/bash "${SCRIPT_DIR}/test-sync-branch-facts.sh" >/dev/null 2>&1) || nested_rc=$?
    assert_eq "failed mktemp: the suite exits non-zero" 1 "$((nested_rc != 0))"
    assert_eq "failed mktemp: the launch directory survives" bin "$(ls "$dir" 2>/dev/null || true)"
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
test_renamed_upstream_names_the_remote_branch
test_renamed_upstream_ahead_refuses
test_upstream_on_stacked_parent_is_unclear
test_pr_on_another_base_refuses
test_several_merge_entries_use_the_first
test_pr_on_given_stacked_base_passes
test_excluded_or_foreign_upstream_uses_local_name
test_upstream_on_default_under_stacked_base_uses_local_name
test_upstream_on_stacked_base_uses_local_name
test_refuses_base_branch
test_refuses_default_branch_when_stacked
test_refuses_detached_head
test_refuses_dirty_tree
test_refuses_operation_in_progress
test_no_children_leaves_stacked_empty
test_child_pr_picks_merge
test_reviewers_win_over_child
test_other_authors_win_over_child
test_renamed_upstream_roots_the_stack_at_the_remote_branch
test_pr_from_origins_branch_with_the_local_name_is_listed
test_cycle_stops
test_fork_prs_with_shared_head_names_are_listed
test_fork_pr_named_like_branch_picks_merge
test_depth_cap_is_unclear
test_chain_at_depth_cap_is_clear
test_base_lookup_failure_is_unclear
test_grandchild_lookup_failure_is_unclear
test_fork_head_with_shell_syntax_round_trips
test_grandchild_listed_at_level_two
test_slash_branch_names_are_followed
test_full_page_is_unclear
test_child_authors_are_recorded
test_cross_repo_child_is_listed_without_its_children
test_null_author_keeps_columns
test_child_head_default_is_not_searched
test_child_head_base_is_not_searched
test_parent_missing_on_origin_gives_unknown_parent_tip
test_unpushed_branch_gives_unknown_parent_tip
test_head_with_two_prs_is_listed_twice_and_searched_once
test_stacked_round_trips
test_repo_check_compares_owner_and_name
test_push_url_other_than_gh_repo_is_unclear
test_second_push_url_other_than_gh_repo_is_unclear
test_unused_fetch_url_is_not_compared
test_repo_mismatch_gives_no_parent_tips
test_unreadable_parent_tip_is_unclear
test_tips_come_from_the_exact_ref
test_failed_parent_tip_lookup_keeps_its_children
test_stacked_lookup_that_is_not_a_list_is_unclear
test_stacked_lookup_reads_the_same_rows_in_every_locale
test_utf8_branch_is_read_and_quoted_in_the_callers_locale
test_rewritten_origin_url_is_compared_after_the_rewrite
test_unreadable_repo_is_unclear
test_repo_mismatch_with_children_still_picks_merge
test_failed_mktemp_keeps_launch_directory
test_inherited_ssh_command_never_runs

echo ""
echo "Results: $passes passed, $failures failed"
if [[ "$failures" -gt 0 ]]; then
    exit 1
fi
