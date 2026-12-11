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
# STUB_FAIL names the subcommand that exits non-zero. The stub writes the
# arguments of `gh pr list` to STUB_PR_ARGS, one per line.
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
    pr-list)
        printf '%s\n' "$@" >"$STUB_PR_ARGS"
        echo "${STUB_PR_JSON:-[]}"
        ;;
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
export STUB_PR_ARGS="${TESTTMP}/pr-list-args"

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
# commit, checks out a feature branch, and cd's into the clone. The path of
# origin ends in github.com/acme/origin.git, so the script reads acme as
# origin's owner.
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
}

# commit_as <email> <name> [count]
commit_as() {
    local i
    for ((i = 0; i < ${3:-1}; i++)); do
        git_quiet commit --allow-empty -m "work $i" --author "$2 <$1>"
    done
}

# facts [base-ref base-name default-name] -> runs the script and evals its
# output. It sets rc and err.
facts() {
    local out
    (($#)) || set -- origin/main main main
    rm -f "$STUB_PR_ARGS"
    rc=0
    BRANCH="" REMOTE_BRANCH="" ORG="" UNKNOWN="" PR="" PR_AUTHOR="" REVIEWERS="" OTHER_AUTHORS="" COMMITS="" BEHIND="" REMOTE_SHA="" STRATEGY="" REASON="" UNCLEAR=""
    out=$("$FACTS" "$@" 2>"${TESTTMP}/err") || rc=$?
    err=$(cat "${TESTTMP}/err")
    eval "$out"
}

pr_json='[{"number":7,"author":{"login":"me"},"baseRefName":"main","headRepositoryOwner":{"login":"acme"},"isCrossRepository":false}]'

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

pr_on_p_json='[{"number":7,"author":{"login":"me"},"baseRefName":"p","headRepositoryOwner":{"login":"acme"},"isCrossRepository":false}]'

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

alice_review='[{"state":"COMMENTED","user":{"login":"alice","type":"User"}}]'

# `gh pr list --head` matches a fork's branch of the same name.
test_fork_pr_listed_first_is_not_chosen() {
    renamed_session_repo
    STUB_PR_JSON='[
        {"number":9,"author":{"login":"contributor"},"baseRefName":"release","headRepositoryOwner":{"login":"contributor"},"isCrossRepository":true},
        {"number":7,"author":{"login":"me"},"baseRefName":"main","headRepositoryOwner":{"login":"Acme"},"isCrossRepository":false}]' \
        STUB_REVIEWS_JSON="$alice_review" facts
    assert_eq "fork PR listed first: exit 0" 0 "$rc"
    assert_eq "fork PR listed first: origin's PR" 7 "$PR"
    assert_eq "fork PR listed first: origin's PR author" me "$PR_AUTHOR"
    assert_eq "fork PR listed first: merge" merge "$STRATEGY"
}

# Origin is the user's fork, so its PR is cross-repository like any other fork's.
test_pr_of_the_push_owner_precedes_another_forks_pr() {
    renamed_session_repo
    STUB_PR_JSON='[
        {"number":9,"author":{"login":"contributor"},"baseRefName":"release","headRepositoryOwner":{"login":"contributor"},"isCrossRepository":true},
        {"number":7,"author":{"login":"me"},"baseRefName":"main","headRepositoryOwner":{"login":"acme"},"isCrossRepository":true}]' facts
    assert_eq "push owner's fork PR: exit 0" 0 "$rc"
    assert_eq "push owner's fork PR: PR" 7 "$PR"
}

# A fork PR from another owner is a contributor's PR whose branch has the same name.
test_only_another_owners_fork_pr_is_no_pr() {
    renamed_session_repo
    STUB_PR_JSON='[{"number":9,"author":{"login":"contributor"},"baseRefName":"release","headRepositoryOwner":{"login":"contributor"},"isCrossRepository":true}]' \
        STUB_REVIEWS_JSON="$alice_review" facts
    assert_eq "only another owner's fork PR: exit 0" 0 "$rc"
    assert_eq "only another owner's fork PR: no PR" "" "$PR"
    assert_eq "only another owner's fork PR: no reviewers" "" "$REVIEWERS"
}

# After a transfer, origin's URL names the former owner, who can own a fork too.
test_pr_from_origins_repo_precedes_the_former_owners_fork_pr() {
    renamed_session_repo
    STUB_PR_JSON='[
        {"number":9,"author":{"login":"me"},"baseRefName":"release","headRepositoryOwner":{"login":"acme"},"isCrossRepository":true},
        {"number":7,"author":{"login":"me"},"baseRefName":"main","headRepositoryOwner":{"login":"newacme"},"isCrossRepository":false}]' facts
    assert_eq "former owner's fork PR: exit 0" 0 "$rc"
    assert_eq "former owner's fork PR: PR" 7 "$PR"
}

# The base check applies to a PR whose head owner is not origin's owner.
# The caller's base helper reads the same `gh pr list` result.
test_pr_of_another_owner_on_another_base_refuses() {
    renamed_session_repo
    STUB_PR_JSON='[{"number":9,"author":{"login":"me"},"baseRefName":"release","headRepositoryOwner":{"login":"other"},"isCrossRepository":false}]' facts
    assert_eq "another owner's PR on another base: exit 1" 1 "$rc"
    assert_contains "another owner's PR on another base: message" "PR #9 targets 'release', but the base given is 'main'" "$err"
}

# Origin's URL still names the repo's old owner and name after a rename.
test_pr_from_a_renamed_repo_is_found() {
    renamed_session_repo
    STUB_PR_JSON='[{"number":7,"author":{"login":"me"},"baseRefName":"main","headRepositoryOwner":{"login":"newacme"},"isCrossRepository":false}]' \
        STUB_REVIEWS_JSON="$alice_review" facts
    assert_eq "renamed repo: exit 0" 0 "$rc"
    assert_eq "renamed repo: PR" 7 "$PR"
    assert_eq "renamed repo: merge" merge "$STRATEGY"
}

test_push_url_decides_the_owner() {
    renamed_session_repo
    mkdir -p ../github.com/pusher
    ln -s "$(git remote get-url origin)" ../github.com/pusher/app.git
    git remote set-url --push origin "$(cd .. && pwd)/github.com/pusher/app.git"
    STUB_PR_JSON='[
        {"number":9,"author":{"login":"me"},"baseRefName":"release","headRepositoryOwner":{"login":"acme"},"isCrossRepository":true},
        {"number":7,"author":{"login":"me"},"baseRefName":"main","headRepositoryOwner":{"login":"pusher"},"isCrossRepository":true}]' facts
    assert_eq "push URL owner: exit 0" 0 "$rc"
    assert_eq "push URL owner: PR" 7 "$PR"
}

test_origin_on_another_host_finds_the_pr() {
    renamed_session_repo
    mkdir -p ../ghe.example.com/acme
    ln -s "$(git remote get-url origin)" ../ghe.example.com/acme/app.git
    git remote set-url origin "$(cd .. && pwd)/ghe.example.com/acme/app.git/"
    STUB_PR_JSON="$pr_json" STUB_REVIEWS_JSON="$alice_review" facts
    assert_eq "origin on another host: exit 0" 0 "$rc"
    assert_eq "origin on another host: PR" 7 "$PR"
    assert_eq "origin on another host: merge" merge "$STRATEGY"
}

test_pr_lookup_lists_up_to_100() {
    new_repo
    facts
    assert_eq "PR lookup: limit" 100 "$(pr_list_arg --limit)"
}

test_origin_without_an_owner_prefers_a_pr_that_is_not_from_a_fork() {
    renamed_session_repo
    git remote set-url origin plain.git
    STUB_PR_JSON='[
        {"number":9,"author":{"login":"contributor"},"baseRefName":"release","headRepositoryOwner":{"login":"contributor"},"isCrossRepository":true},
        {"number":7,"author":{"login":"me"},"baseRefName":"main","headRepositoryOwner":{"login":"acme"},"isCrossRepository":false}]' facts
    assert_eq "origin without an owner: exit 0" 0 "$rc"
    assert_eq "origin without an owner: PR" 7 "$PR"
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
test_fork_pr_listed_first_is_not_chosen
test_pr_of_the_push_owner_precedes_another_forks_pr
test_only_another_owners_fork_pr_is_no_pr
test_pr_from_origins_repo_precedes_the_former_owners_fork_pr
test_pr_of_another_owner_on_another_base_refuses
test_pr_from_a_renamed_repo_is_found
test_push_url_decides_the_owner
test_origin_on_another_host_finds_the_pr
test_pr_lookup_lists_up_to_100
test_origin_without_an_owner_prefers_a_pr_that_is_not_from_a_fork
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

echo ""
echo "Results: $passes passed, $failures failed"
if [[ "$failures" -gt 0 ]]; then
    exit 1
fi
