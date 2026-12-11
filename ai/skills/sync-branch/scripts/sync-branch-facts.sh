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
#   REMOTE_BRANCH   branch on origin that BRANCH pushes to: its upstream's name
#                   when the upstream is on origin and is not the base or default
#                   branch, and BRANCH otherwise
#   PR              number of an open PR whose head is REMOTE_BRANCH in a repo that
#                   origin pushes to, empty when there is none
#   PR_AUTHOR       login of the PR author
#   ORG             owner of the GitHub repo, empty when gh could not find it
#   REVIEWERS       comma-separated reviewers other than the PR author who are not bots
#   OTHER_AUTHORS   comma-separated commit author emails other than user.email that are not bots
#   UNKNOWN         comma-separated REVIEWERS and OTHER_AUTHORS that github-accounts.sh
#                   could not classify. They count as humans until someone records them.
#   COMMITS         non-merge commits on the branch over the base
#   BEHIND          base commits the branch does not have
#   REMOTE_SHA      sha of REMOTE_BRANCH on origin, empty when it has none
#   STRATEGY        merge | squash | rebase
#   REASON          why STRATEGY was picked
#   UNCLEAR         '; '-joined facts the script could not settle; empty when clean
#
# Exits 1 without output when the branch must not be synced: detached HEAD,
# the base or default branch, an operation in progress, a dirty tree, a
# remote branch with commits that HEAD lacks, or an open PR whose base is not
# <base-name>.

set -euo pipefail

SQUASH_THRESHOLD=3

# shellcheck source=bin/lib/github-accounts.sh
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../../bin/lib/github-accounts.sh"
# shellcheck source=ai/helpers/repo-context.sh
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../helpers/repo-context.sh"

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
remote_branch=$(origin_branch_name "$branch" "$base" "$default")

unclear=""
note() {
    unclear="${unclear:+$unclear; }$1"
}

join_lines() {
    sort -u | paste -sd, - | sed 's/,/, /g'
}

# url_host <url> -> prints the URL's lowercased host, or nothing for a local path.
url_host() {
    local host=""
    if [[ "$1" =~ ^[A-Za-z][A-Za-z0-9+.-]*://([^/]*) ]]; then
        host=${BASH_REMATCH[1]}
    elif [[ "$1" =~ ^([^/:]+): ]]; then
        host=${BASH_REMATCH[1]}
    fi
    host=${host##*@}
    host=${host%%:*}
    printf '%s' "$host" | tr '[:upper:]' '[:lower:]'
}

unknown=""
# Fails when <account> is a bot. Adds an account that nobody has classified to unknown.
not_a_bot() {
    local kind
    kind=$(github_account_kind "$org" "$1")
    [[ "$kind" == unknown ]] && unknown+="$1"$'\n'
    [[ "$kind" != bot ]]
}

# gh lists PRs of the repo it resolves from the remotes or GH_REPO. That repo can differ from where origin pushes.
repo_json=$(GH_PROMPT_DISABLED=1 gh repo view --json nameWithOwner,url 2>/dev/null) || repo_json=""
listed_repo=$(jq -r '.nameWithOwner // empty' <<<"$repo_json")
listed_host=$(url_host "$(jq -r '.url // empty' <<<"$repo_json")")
org=${listed_repo%%/*}
[[ -n "$org" ]] || note "could not find the repo's owner on GitHub, so no reviewer or author can be classified"

# A branch created from a stacked parent with --track has the parent as its
# upstream. That looks the same in git as a local branch that pushes to its
# PR's branch under another name. Only the user can tell the two apart.
if [[ "$remote_branch" != "$branch" ]]; then
    note "'$branch' pushes to origin/$remote_branch, which has another name; confirm origin/$remote_branch is this branch's PR branch and not a branch it was created from"
fi

pr="" pr_author="" reviewers=""
# The PR counts when its head is a repo that origin pushes to.
# gh resolves each push URL to the repo's current name, which follows a rename or transfer.
# gh gets only a URL on the host it already queries, because it would send that host's token to any other host.
# A local path cannot host a PR, so origin then pushes to the repo gh lists.
push_repos="" push_hosts=0
while read -r push_url; do
    host=$(url_host "$push_url")
    [[ -n "$host" ]] || continue
    push_hosts=$((push_hosts + 1))
    if [[ -z "$listed_host" || "$host" != "$listed_host" ]]; then
        note "origin pushes to $push_url, which is not on ${listed_host:-the GitHub host}, so the branch's PR there is unknown"
    elif resolved=$(GH_PROMPT_DISABLED=1 gh repo view "$push_url" --json nameWithOwner --jq .nameWithOwner 2>/dev/null) && [[ -n "$resolved" ]]; then
        push_repos+="$resolved"$'\n'
    else
        note "could not find the repo of origin's push URL $push_url on GitHub"
    fi
done < <(git remote get-url --push --all origin 2>/dev/null)
((push_hosts > 0)) || push_repos="$listed_repo"

if [[ -z "$listed_repo" ]]; then
    note "could not look up the branch's PR on GitHub, so its reviewers are unknown"
elif pr_json=$(GH_PROMPT_DISABLED=1 gh pr list --head "$remote_branch" --state open --limit 100 --json number,author,baseRefName,headRepository 2>/dev/null); then
    # `gh pr list --head` also lists PRs from other repos whose branch has the same name.
    pr_json=$(jq --arg repos "$push_repos" '($repos | ascii_downcase | split("\n") | map(select(. != ""))) as $ok
        | map(.pushed = ((.headRepository.nameWithOwner // "" | ascii_downcase) as $head | $ok | index([$head]) != null))' <<<"$pr_json")
    ignored=$(jq -r '.[] | select(.pushed | not) | "#\(.number) from \(.headRepository.nameWithOwner // "a deleted repo")"' <<<"$pr_json" | join_lines)
    pr_json=$(jq 'map(select(.pushed))' <<<"$pr_json")
    if [[ -n "$ignored" && "$(jq length <<<"$pr_json")" == 0 ]]; then
        note "ignored open PR(s) $ignored, whose head is not a repo that origin pushes to"
    fi
    pr=$(jq -r '.[0].number // empty' <<<"$pr_json")
    pr_author=$(jq -r '.[0].author.login // empty' <<<"$pr_json")
    pr_base=$(jq -r '.[0].baseRefName // empty' <<<"$pr_json")
    # The caller resolves the base by the local branch name. It misses the PR
    # of a branch that pushes under another name. Syncing onto the wrong base
    # would rewrite the PR's history against a branch the PR does not target.
    if [[ -n "$pr_base" && "$pr_base" != "$base" ]]; then
        refuse "PR #$pr targets '$pr_base', but the base given is '$base'"
    fi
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
if remote_line=$(git ls-remote origin "refs/heads/$remote_branch" 2>/dev/null); then
    remote_sha="${remote_line%%[[:space:]]*}"
else
    note "could not read origin/$remote_branch from the remote"
fi
if [[ -n "$remote_sha" ]]; then
    if ! git cat-file -e "$remote_sha^{commit}" 2>/dev/null; then
        git fetch --quiet origin "refs/heads/$remote_branch" 2>/dev/null || true
    fi
    # The push leases on remote_sha. A remote commit that HEAD lacks would pass
    # that lease, and the push would delete it.
    git cat-file -e "$remote_sha^{commit}" 2>/dev/null ||
        refuse "could not fetch origin/$remote_branch to check it for commits HEAD lacks"
    if ! git merge-base --is-ancestor "$remote_sha" HEAD; then
        missing=$(git rev-list --count "HEAD..$remote_sha")
        refuse "origin/$remote_branch has $missing commit(s) that HEAD does not have; pull or reconcile them first"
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
printf 'REMOTE_BRANCH=%q\n' "$remote_branch"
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
