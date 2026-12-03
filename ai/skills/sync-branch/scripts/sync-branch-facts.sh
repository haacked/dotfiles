#!/usr/bin/env bash
# Gathers the facts /sync-branch uses to pick a strategy and prints them as
# eval-safe KEY=VALUE lines.
#
# Usage: sync-branch-facts.sh <base-ref> <base-name> <default-name>
#   base-ref      diffable ref for the base, such as origin/main (REF from git-pr-base.sh)
#   base-name     bare base branch name (BASE from git-pr-base.sh)
#   default-name  repo default branch (DEFAULT from git-pr-base.sh)
#
# Output keys:
#   BRANCH          current branch
#   PR              open PR number for the branch, empty when there is none
#   PR_AUTHOR       login of the PR author
#   ORG             owner of the GitHub repo, empty when gh could not find it
#   REVIEWERS       comma-separated reviewers other than the PR author who are not bots
#   OTHER_AUTHORS   comma-separated commit author emails other than user.email that are not bots
#   UNKNOWN         comma-separated REVIEWERS and OTHER_AUTHORS that github-accounts.sh
#                   could not classify. They count as humans until someone records them.
#   COMMITS         non-merge commits on the branch over the base
#   BEHIND          base commits the branch does not have
#   REMOTE_SHA      sha of origin/<branch> on the remote, empty when it has none
#   STRATEGY        merge | squash | rebase
#   REASON          why STRATEGY was picked
#   UNCLEAR         '; '-joined facts the script could not settle; empty when clean
#
# Exits 1 without output when the branch must not be synced: detached HEAD,
# the base or default branch, an operation in progress, a dirty tree, or a
# remote branch with commits that HEAD lacks.

set -euo pipefail

SQUASH_THRESHOLD=3

# shellcheck source=bin/lib/github-accounts.sh
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../../bin/lib/github-accounts.sh"

ref="${1:?usage: sync-branch-facts.sh <base-ref> <base-name> <default-name>}"
base="${2:?usage: sync-branch-facts.sh <base-ref> <base-name> <default-name>}"
default="${3:?usage: sync-branch-facts.sh <base-ref> <base-name> <default-name>}"

refuse() {
    echo "sync-branch: $1" >&2
    exit 1
}

branch=$(git symbolic-ref --quiet --short HEAD) || refuse "HEAD is detached; check out a branch first"
if [[ "$branch" == "$base" || "$branch" == "$default" ]]; then
    refuse "'$branch' is the base branch; run this on a feature branch"
fi
git_dir=$(git rev-parse --git-dir)
for marker in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD; do
    [[ -e "$git_dir/$marker" ]] && refuse "a git operation is in progress ($marker); finish or abort it first"
done
[[ -z "$(git status --porcelain)" ]] || refuse "the working tree has uncommitted changes; commit or stash them first"
git rev-parse --verify --quiet "$ref^{commit}" >/dev/null || refuse "base ref '$ref' does not resolve"

unclear=""
note() {
    unclear="${unclear:+$unclear; }$1"
}

join_lines() {
    sort -u | paste -sd, - | sed 's/,/, /g'
}

unknown=""
# Fails when <account> is a bot. Adds an account that nobody has classified to unknown.
not_a_bot() {
    local kind
    kind=$(github_account_kind "$org" "$1")
    [[ "$kind" == unknown ]] && unknown+="$1"$'\n'
    [[ "$kind" != bot ]]
}

org=$(GH_PROMPT_DISABLED=1 gh repo view --json owner --jq .owner.login 2>/dev/null) || org=""
[[ -n "$org" ]] || note "could not find the repo's owner on GitHub, so no reviewer or author can be classified"

pr="" pr_author="" reviewers=""
if pr_json=$(GH_PROMPT_DISABLED=1 gh pr list --head "$branch" --state open --json number,author 2>/dev/null); then
    pr=$(jq -r '.[0].number // empty' <<<"$pr_json")
    pr_author=$(jq -r '.[0].author.login // empty' <<<"$pr_json")
else
    note "could not look up the branch's PR on GitHub, so its reviewers are unknown"
fi
if [[ -n "$pr" ]]; then
    # This reads reviews over REST because only REST reports a reviewer's type.
    # GraphQL returns some bot logins, such as stamphog, without a [bot] suffix.
    if reviews_json=$(GH_PROMPT_DISABLED=1 gh api --paginate "repos/{owner}/{repo}/pulls/$pr/reviews" 2>/dev/null) &&
        review_logins=$(jq -r --arg author "$pr_author" '.[]
            | select(.state != "PENDING")
            | .user
            | select(.type != "Bot" and .login != $author)
            | .login' <<<"$reviews_json" | sort -u); then
        while read -r login; do
            [[ -n "$login" ]] && not_a_bot "$login" && reviewers+="$login"$'\n'
        done <<<"$review_logins"
        reviewers=$(printf '%s' "$reviewers" | join_lines)
    else
        note "could not read the reviews of PR #$pr"
    fi
fi

my_email=$(git config user.email || true)
my_name=$(git config user.name || true)
other_authors=""
while IFS=$'\t' read -r email name; do
    [[ -z "$email" || "$email" == "$my_email" ]] && continue
    not_a_bot "$email" || continue
    other_authors+="$email"$'\n'
    if [[ -n "$my_name" && "$name" == "$my_name" ]]; then
        note "$email shares your name ($my_name); it may be you under another email"
    fi
done < <(git log --no-merges --format='%ae%x09%an' "$ref..HEAD" | sort -u)
other_authors=$(printf '%s' "$other_authors" | join_lines)
unknown=$(printf '%s' "$unknown" | join_lines)

commits=$(git rev-list --count --no-merges "$ref..HEAD")
behind=$(git rev-list --count "HEAD..$ref")

remote_sha=""
if remote_line=$(git ls-remote origin "refs/heads/$branch" 2>/dev/null); then
    remote_sha="${remote_line%%[[:space:]]*}"
else
    note "could not read origin/$branch from the remote"
fi
if [[ -n "$remote_sha" ]]; then
    if ! git cat-file -e "$remote_sha^{commit}" 2>/dev/null; then
        git fetch --quiet origin "refs/heads/$branch" 2>/dev/null || true
    fi
    # The push leases on remote_sha. A remote commit that HEAD lacks would pass
    # that lease, and the push would delete it.
    git cat-file -e "$remote_sha^{commit}" 2>/dev/null ||
        refuse "could not fetch origin/$branch to check it for commits HEAD lacks"
    if ! git merge-base --is-ancestor "$remote_sha" HEAD; then
        missing=$(git rev-list --count "HEAD..$remote_sha")
        refuse "origin/$branch has $missing commit(s) that HEAD does not have; pull or reconcile them first"
    fi
fi

if [[ -n "$reviewers" ]]; then
    strategy="merge"
    reason="PR #$pr has reviews from $reviewers"
elif [[ -n "$other_authors" ]]; then
    strategy="merge"
    reason="the branch has commits from $other_authors"
elif (( commits > SQUASH_THRESHOLD )); then
    strategy="squash"
    reason="no other humans reviewed or committed, and the branch has $commits commits (more than $SQUASH_THRESHOLD)"
else
    strategy="rebase"
    reason="no other humans reviewed or committed, and the branch has $commits commit(s) (at most $SQUASH_THRESHOLD)"
fi

printf 'BRANCH=%q\n' "$branch"
printf 'ORG=%q\n' "$org"
printf 'PR=%q\n' "$pr"
printf 'PR_AUTHOR=%q\n' "$pr_author"
printf 'REVIEWERS=%q\n' "$reviewers"
printf 'OTHER_AUTHORS=%q\n' "$other_authors"
printf 'UNKNOWN=%q\n' "$unknown"
printf 'COMMITS=%q\n' "$commits"
printf 'BEHIND=%q\n' "$behind"
printf 'REMOTE_SHA=%q\n' "$remote_sha"
printf 'STRATEGY=%q\n' "$strategy"
printf 'REASON=%q\n' "$reason"
printf 'UNCLEAR=%q\n' "$unclear"
