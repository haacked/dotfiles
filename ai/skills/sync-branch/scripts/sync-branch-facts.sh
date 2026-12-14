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
#   PR              open PR number for REMOTE_BRANCH, empty when there is none
#   PR_AUTHOR       login of the PR author
#   ORG             owner of the GitHub repo, empty when gh could not find it
#   REVIEWERS       comma-separated reviewers other than the PR author who are not bots
#   OTHER_AUTHORS   comma-separated commit author emails other than user.email that are not bots
#   UNKNOWN         comma-separated REVIEWERS and OTHER_AUTHORS that github-accounts.sh
#                   could not classify. They count as humans until someone records them.
#   COMMITS         non-merge commits on the branch over the base
#   BEHIND          base commits the branch does not have
#   REMOTE_SHA      sha of REMOTE_BRANCH on origin, empty when it has none
#   STACKED_PRS     comma-separated open PRs stacked on REMOTE_BRANCH at any level, such as "#12, #15"
#   STACKED         one tab-separated row per PR in STACKED_PRS, breadth first, with these columns:
#                     level       1 for a PR whose base is REMOTE_BRANCH, 2 for a PR on top of that, and so on
#                     pr          PR number
#                     head        the PR's branch
#                     parent      the branch the PR targets
#                     parent_sha  the parent's tip on origin at the time of this read
#                     author      the PR author's login
#                     cross_repo  true when the PR's branch lives in a fork
#                   A column with no value holds "-", because `read` collapses adjacent tabs.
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
MAX_STACK_DEPTH=5
PR_LIST_LIMIT=100

# shellcheck source=bin/lib/github-accounts.sh
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../../bin/lib/github-accounts.sh"
# shellcheck source=bin/lib/git-origin-branch.sh
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../../bin/lib/git-origin-branch.sh"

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

# repo_id <url> -> prints owner/name in lower case for an https, ssh, or
# scp-like URL, with or without .git, and for an absolute local path. It fails
# for any other URL. The host is left out, because an ssh config alias, a port,
# or GitHub's ssh.github.com endpoint can name the same host in another way.
repo_id() {
    local url="${1%/}"
    url="${url%.git}"
    [[ "$url" =~ ^(https|ssh|git\+ssh|ssh\+git)://[^/]+/([^/]+/[^/]+)$ ||
        "$url" =~ ^([^/:]+):/?([^/]+/[^/]+)$ ||
        "$url" =~ ^/(.*/)?([^/]+/[^/]+)$ ]] || return 1
    echo "${BASH_REMATCH[2],,}"
}

# gh lists the PRs of the repository it resolves, which is not always the one
# that origin fetches from and pushes to. Git fetches from origin's first URL
# and pushes to every push URL.
repo_problem=""
if ! gh_repo=$(GH_PROMPT_DISABLED=1 gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null) ||
    [[ ! "$gh_repo" =~ ^[^/]+/[^/]+$ ]] ||
    ! origin_urls=$(git remote get-url origin 2>/dev/null && git remote get-url --push --all origin 2>/dev/null); then
    repo_problem="could not confirm that gh and origin name the same repository"
else
    gh_repo="${gh_repo,,}"
    while IFS= read -r origin_url; do
        if ! origin_id=$(repo_id "$origin_url"); then
            repo_problem="could not confirm that gh and origin name the same repository"
        elif [[ "$origin_id" != "$gh_repo" ]]; then
            repo_problem="gh lists the PRs of $gh_repo, but origin is $origin_id"
        fi
    done <<<"$origin_urls"
fi
[[ -z "$repo_problem" ]] || note "$repo_problem, so the PRs it found for this branch may be wrong"

# A branch created from a stacked parent with --track has the parent as its
# upstream. That looks the same in git as a local branch that pushes to its
# PR's branch under another name. Only the user can tell the two apart.
if [[ "$remote_branch" != "$branch" ]]; then
    note "'$branch' pushes to origin/$remote_branch, which has another name; confirm origin/$remote_branch is this branch's PR branch and not a branch it was created from"
fi

pr="" pr_author="" reviewers=""
if pr_json=$(GH_PROMPT_DISABLED=1 gh pr list --head "$remote_branch" --state open --json number,author,baseRefName 2>/dev/null); then
    pr=$(jq -r '.[0].number // empty' <<<"$pr_json")
    pr_author=$(jq -r '.[0].author.login // empty' <<<"$pr_json")
    pr_base=$(jq -r '.[0].baseRefName // empty' <<<"$pr_json")
    # git-pr-base.sh looks up the local name before the upstream name. An
    # explicit --parent skips its PR lookup. Either way it can name another
    # base from the PR found here. Syncing onto the wrong base would rewrite
    # the PR's history against a branch the PR does not target.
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

# fetch_if_missing <sha> <branch> -> fetches origin's <branch> when <sha> is not
# in the local repo. It fails when <sha> is still missing afterward.
fetch_if_missing() {
    git cat-file -e "$1^{commit}" 2>/dev/null ||
        git fetch --quiet origin "refs/heads/$2" 2>/dev/null || true
    git cat-file -e "$1^{commit}" 2>/dev/null
}

# origin_tip <branch> -> prints the sha of origin's <branch>, and nothing when
# origin has no such branch. It fails when origin can't be read. The ref name
# is compared because ls-remote also lists refs that end with the same path.
origin_tip() {
    local lines
    lines=$(git ls-remote origin "refs/heads/$1" 2>/dev/null) || return 1
    awk -v ref="refs/heads/$1" '$2 == ref { print $1 }' <<<"$lines"
}

remote_sha=$(origin_tip "$remote_branch") || note "could not read origin/$remote_branch from the remote"
if [[ -n "$remote_sha" ]]; then
    # The push leases on remote_sha. A remote commit that HEAD lacks would pass
    # that lease, and the push would delete it.
    fetch_if_missing "$remote_sha" "$remote_branch" ||
        refuse "could not fetch origin/$remote_branch to check it for commits HEAD lacks"
    if ! git merge-base --is-ancestor "$remote_sha" HEAD; then
        missing=$(git rev-list --count "HEAD..$remote_sha")
        refuse "origin/$remote_branch has $missing commit(s) that HEAD does not have; pull or reconcile them first"
    fi
fi

# Lists open PRs stacked on REMOTE_BRANCH, breadth first, one row per PR. The
# columns are documented at the top of this file.
stacked="" stacked_prs=""
# A parent tip read from origin says nothing about a PR that gh lists from
# another repository, so no row gets one then.
first_parent_sha="${remote_sha:--}"
[[ -z "$repo_problem" ]] || first_parent_sha="-"
# The walk runs in the C locale, because macOS tr and a bash array key fail on
# UTF-8 bytes in another multibyte locale, such as ja_JP.eucJP. The locale is
# local to the function, because printf %q escapes every non-ASCII byte in the
# C locale. -x exports it to gh, tr, and jq when the caller did not export
# LC_ALL.
walk_stack() {
    local -x LC_ALL=C
    local -A visited
    visited[$remote_branch]=1
    queue=("1"$'\t'"$remote_branch"$'\t'"$first_parent_sha")
    while ((${#queue[@]})); do
        IFS=$'\t' read -r level parent parent_sha <<<"${queue[0]}"
        queue=("${queue[@]:1}")
        # Only output that is one JSON array of PRs with a number, a head, and a
        # fork flag says which PRs exist. jq's .[] prints no rows for no input and
        # for an empty object, which would read as "no PRs". A command substitution
        # drops NUL bytes, and jq 1.7 accepts some. tr turns each one into a byte
        # that every jq rejects. jq accepts numbers such as NaN, which @tsv prints
        # as an empty column, and @tsv rewrites characters that no branch name
        # or login holds, such as a tab. So each column is checked as the text
        # that the loop below reads.
        if ! children=$(GH_PROMPT_DISABLED=1 gh pr list --base "$parent" --state open --limit "$PR_LIST_LIMIT" \
            --json number,headRefName,author,isCrossRepository 2>/dev/null | tr '\0' '\1' |
            jq -rs 'if length == 1 and (.[0] | type) == "array" then .[0][] else error("not one list") end
                | if (.number | type) == "number" and (.headRefName | type) == "string" and (.isCrossRepository | type) == "boolean" then . else error("incomplete PR") end
                | [(.number | tostring), .headRefName, (.author.login // "" | if . == "" then "-" else . end), (.isCrossRepository | tostring)]
                | if (.[0] | test("^[1-9][0-9]*$")) and all(.[]; type == "string" and . != "" and ([.] | @tsv) == .) then @tsv else error("incomplete PR") end'); then
            note "could not list the PRs stacked on $parent"
            continue
        fi
        [[ -n "$children" ]] || continue
        if ((level > MAX_STACK_DEPTH)); then
            note "PRs are stacked more than $MAX_STACK_DEPTH levels above $remote_branch; those above $parent were not checked"
            continue
        fi
        [[ "$parent_sha" != - || "$level" == 1 || -n "$repo_problem" ]] ||
            note "could not read the tip of $parent on origin, so the PRs stacked on it have no old parent tip"
        (($(wc -l <<<"$children") < PR_LIST_LIMIT)) || note "$parent has $PR_LIST_LIMIT or more stacked PRs; only the first $PR_LIST_LIMIT were checked"
        while IFS=$'\t' read -r number head author cross_repo; do
            [[ "$cross_repo" != false || "$head" != "$remote_branch" ]] || continue
            stacked+="$level"$'\t'"$number"$'\t'"$head"$'\t'"$parent"$'\t'"$parent_sha"$'\t'"$author"$'\t'"$cross_repo"$'\n'
            stacked_prs+="${stacked_prs:+, }#$number"
            # A fork's branch name means nothing on origin. A PR from the default
            # branch would list every PR in the repo as its child. A head that
            # was searched once is not searched again, which also stops a cycle.
            if [[ "$cross_repo" == false && "$head" != "$base" && "$head" != "$default" && -z "${visited[$head]:-}" ]]; then
                visited[$head]=1
                head_sha=""
                [[ -n "$repo_problem" ]] || head_sha=$(origin_tip "$head") || head_sha=""
                queue+=("$((level + 1))"$'\t'"$head"$'\t'"${head_sha:--}")
            fi
        done <<<"$children"
    done
}
walk_stack
stacked="${stacked%$'\n'}"

if [[ -n "$reviewers" ]]; then
    strategy="merge"
    reason="PR #$pr has reviews from $reviewers"
elif [[ -n "$other_authors" ]]; then
    strategy="merge"
    reason="the branch has commits from $other_authors"
elif [[ -n "$stacked_prs" ]]; then
    strategy="merge"
    reason="PRs $stacked_prs are stacked on this branch, and a merge does not rewrite the commits they are built on"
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
printf 'STACKED_PRS=%q\n' "$stacked_prs"
printf 'STACKED=%q\n' "$stacked"
printf 'STRATEGY=%q\n' "$strategy"
printf 'REASON=%q\n' "$reason"
printf 'UNCLEAR=%q\n' "$unclear"
