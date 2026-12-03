#!/usr/bin/env bash
# Tests for sync-branch-facts.sh.
#
# Usage: test-sync-branch-facts.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FACTS="${SCRIPT_DIR}/../sync-branch-facts.sh"

TESTTMP="$(mktemp -d)"
trap 'rm -rf "${TESTTMP}"' EXIT

# The stub prints STUB_ORG for `gh repo view`, STUB_PR_JSON for `gh pr list`,
# and STUB_REVIEWS_JSON for `gh api`. It answers the team query of
# github-accounts.sh with a count of 1 for each login in STUB_TEAM_MEMBERS.
# STUB_FAIL names the subcommand that exits non-zero.
mkdir -p "${TESTTMP}/bin"
cat > "${TESTTMP}/bin/gh" <<'STUB'
#!/usr/bin/env bash
cmd="$1"
[[ "$cmd" == "pr" || "$cmd" == "repo" ]] && cmd="$1-$2"
[[ "$cmd" == "api" && "$2" == "graphql" ]] && cmd="graphql"
if [[ "$cmd" == "${STUB_FAIL:-}" ]]; then
    echo "gh: stub failure" >&2
    exit 1
fi
case "$cmd" in
    repo-view) echo "${STUB_ORG-acme}" ;;
    pr-list) echo "${STUB_PR_JSON:-[]}" ;;
    graphql)
        login="" count=0
        for arg in "$@"; do
            [[ "$arg" == login=* ]] && login="${arg#login=}"
        done
        for member in ${STUB_TEAM_MEMBERS:-}; do
            [[ "$member" == "$login" ]] && count=1
        done
        echo "{\"data\":{\"organization\":{\"teams\":{\"totalCount\":$count}}}}"
        ;;
    api) echo "${STUB_REVIEWS_JSON:-[]}" ;;
    *) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
STUB
chmod +x "${TESTTMP}/bin/gh"
export PATH="${TESTTMP}/bin:${PATH}"
export STUB_TEAM_MEMBERS="alice carol"
export GITHUB_ACCOUNTS_FILE="${TESTTMP}/accounts.tsv"

passes=0
failures=0

assert_eq() {
    local description="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        passes=$((passes + 1))
    else
        echo "FAIL: $description"
        echo "  expected: $expected"
        echo "  actual:   $actual"
        failures=$((failures + 1))
    fi
}

assert_contains() {
    local description="$1" needle="$2" haystack="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        passes=$((passes + 1))
    else
        echo "FAIL: $description"
        echo "  expected to contain: $needle"
        echo "  actual: $haystack"
        failures=$((failures + 1))
    fi
}

git_quiet() {
    git -c commit.gpgsign=false "$@" >/dev/null 2>&1
}

# new_repo -> creates a clone of a fresh bare origin whose main has one
# commit, checks out a feature branch, and cd's into the clone.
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
}

# commit_as <email> <name> [count]
commit_as() {
    local i
    for ((i = 0; i < ${3:-1}; i++)); do
        git_quiet commit --allow-empty -m "work $i" --author "$2 <$1>"
    done
}

# facts -> runs the script and evals its output. It sets rc and err.
facts() {
    local out
    rc=0
    BRANCH="" ORG="" UNKNOWN="" PR="" PR_AUTHOR="" REVIEWERS="" OTHER_AUTHORS="" COMMITS="" BEHIND="" REMOTE_SHA="" STRATEGY="" REASON="" UNCLEAR=""
    out=$("$FACTS" origin/main main main 2>"${TESTTMP}/err") || rc=$?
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

echo ""
echo "Results: $passes passed, $failures failed"
if [[ "$failures" -gt 0 ]]; then
    exit 1
fi
