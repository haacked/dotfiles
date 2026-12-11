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
#   STACKED_PRS     comma-separated open PRs stacked on the branch at any level, such as "#12, #15"
#   STACKED         one tab-separated row per PR in STACKED_PRS, breadth first, with these columns:
#                     level       1 for a PR whose base is the branch, 2 for a PR on top of that, and so on
#                     pr          PR number
#                     head        the PR's branch
#                     parent      the branch the PR targets
#                     parent_sha  the parent's tip on origin, which the PR should contain
#                     author      the PR author's login
#                     cross_repo  true when the PR's branch lives in a fork
#                     lease       the PR branch's sha on origin
#                     local       absent | same | ahead | behind | diverged: the local branch against lease
#                     worktree    the worktree that has the branch checked out, rebasing, or bisecting
#                     eligible    yes when restack-children.sh may rebase and push the branch
#                     reason      why eligible is no
#                   A column with no value holds "-", because `read` collapses adjacent tabs.
#   STRATEGY        merge | squash | rebase
#   REASON          why STRATEGY was picked
#   UNCLEAR         '; '-joined facts the script could not settle; empty when clean
#
# Exits 1 without output when the branch must not be synced: detached HEAD,
# the base or default branch, an operation in progress, a dirty tree, or a
# remote branch with commits that HEAD lacks.

set -euo pipefail

SQUASH_THRESHOLD=3
MAX_STACK_DEPTH=5
PR_LIST_LIMIT=100

# shellcheck source=bin/lib/github-accounts.sh
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../../bin/lib/github-accounts.sh"
# shellcheck source=ai/skills/sync-branch/scripts/stacked-branch-state.sh
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/stacked-branch-state.sh"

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

# fetch_if_missing <sha> <branch> -> fetches origin's <branch> when <sha> is not
# in the local repo. It fails when <sha> is still missing afterward.
fetch_if_missing() {
    git cat-file -e "$1^{commit}" 2>/dev/null ||
        git fetch --quiet origin "refs/heads/$2" 2>/dev/null || true
    git cat-file -e "$1^{commit}" 2>/dev/null
}

remote_sha=""
if remote_line=$(git ls-remote origin "refs/heads/$branch" 2>/dev/null); then
    remote_sha="${remote_line%%[[:space:]]*}"
else
    note "could not read origin/$branch from the remote"
fi
if [[ -n "$remote_sha" ]]; then
    # The push leases on remote_sha. A remote commit that HEAD lacks would pass
    # that lease, and the push would delete it.
    fetch_if_missing "$remote_sha" "$branch" ||
        refuse "could not fetch origin/$branch to check it for commits HEAD lacks"
    if ! git merge-base --is-ancestor "$remote_sha" HEAD; then
        missing=$(git rev-list --count "HEAD..$remote_sha")
        refuse "origin/$branch has $missing commit(s) that HEAD does not have; pull or reconcile them first"
    fi
fi

login="" login_read=false
read_login() {
    $login_read && return
    login_read=true
    login=$(GH_PROMPT_DISABLED=1 gh api user --jq .login 2>/dev/null) || login=""
    [[ -n "$login" ]] || note "could not read your GitHub login, so no stacked PR can be restacked"
}

# Prints the reasons, joined with '; ', that the PR at <head> may not be
# restacked, and nothing when it may. Call read_login first.
restack_refusals() {
    local head="$1" author="$2" cross_repo="$3" parent_sha="$4" lease="$5" local_state="$6" worktree="$7"
    local reasons=()
    if [[ -z "$login" ]]; then
        reasons+=("could not read your GitHub login")
    elif [[ "${author,,}" != "${login,,}" ]]; then
        reasons+=("its author is $author")
    fi
    if [[ "$cross_repo" != false ]]; then
        reasons+=("its branch lives in a fork")
    elif [[ "$lease" == - ]]; then
        reasons+=("its branch could not be read from origin")
    fi
    [[ "$head" != "$base" && "$head" != "$default" ]] || reasons+=("its branch is $head, the base or default branch")
    [[ "$local_state" == absent || "$local_state" == same ]] || reasons+=("the local branch $(local_state_words "$local_state")")
    [[ "$worktree" == - ]] || reasons+=("it is in use in $worktree")
    if [[ "$parent_sha" == - ]]; then
        reasons+=("its parent's tip is unknown")
    elif [[ "$lease" != - ]]; then
        if ! git merge-base --is-ancestor "$parent_sha" "$lease" 2>/dev/null; then
            reasons+=("it does not contain its parent's tip ${parent_sha:0:7}")
        elif [[ "$(git rev-list --merges --count "$parent_sha..$lease")" != 0 ]]; then
            reasons+=("it has merge commits that a rebase would flatten")
        fi
    fi
    local joined
    joined=$(printf '%s; ' "${reasons[@]}")
    printf '%s' "${joined%; }"
}

# Lists open PRs stacked on this branch, breadth first, one row per PR. The
# columns are documented at the top of this file.
stacked="" stacked_prs=""
declare -A visited=(["$branch"]=1)
queue=("1"$'\t'"$branch"$'\t'"${remote_sha:--}")
while ((${#queue[@]})); do
    IFS=$'\t' read -r level parent parent_sha <<<"${queue[0]}"
    queue=("${queue[@]:1}")
    if ! children_json=$(GH_PROMPT_DISABLED=1 gh pr list --base "$parent" --state open --limit "$PR_LIST_LIMIT" \
        --json number,headRefName,author,isCrossRepository 2>/dev/null) ||
        ! children=$(jq -r '.[] | [.number, .headRefName, (.author.login // "" | if . == "" then "-" else . end), .isCrossRepository] | @tsv' <<<"$children_json"); then
        note "could not list the PRs stacked on $parent"
        continue
    fi
    [[ -n "$children" ]] || continue
    if ((level > MAX_STACK_DEPTH)); then
        note "PRs are stacked more than $MAX_STACK_DEPTH levels above $branch; those above $parent were not checked"
        continue
    fi
    (($(wc -l <<<"$children") < PR_LIST_LIMIT)) || note "$parent has $PR_LIST_LIMIT or more stacked PRs; only the first $PR_LIST_LIMIT were checked"
    while IFS=$'\t' read -r number head author cross_repo; do
        # Only same-repo heads are searched below, so only they can form a
        # cycle. Two forks may open PRs from branches with the same name.
        if [[ "$cross_repo" == false ]]; then
            [[ -z "${visited[$head]:-}" ]] || continue
            visited[$head]=1
        fi
        lease="-"
        if [[ "$cross_repo" == false ]] &&
            lease_line=$(git ls-remote origin "refs/heads/$head" 2>/dev/null) && [[ -n "$lease_line" ]]; then
            lease="${lease_line%%[[:space:]]*}"
            fetch_if_missing "$lease" "$head" || lease="-"
        fi
        local_state=$(local_branch_state "$head" "$lease")
        worktree=$(branch_in_use_at "$head") || worktree="$WORKTREE_LIST_FAILED"
        worktree="${worktree:--}"
        read_login
        refusals=$(restack_refusals "$head" "$author" "$cross_repo" "$parent_sha" "$lease" "$local_state" "$worktree")
        eligible=no
        [[ -n "$refusals" ]] || eligible=yes
        stacked+="$level"$'\t'"$number"$'\t'"$head"$'\t'"$parent"$'\t'"$parent_sha"$'\t'"$author"$'\t'"$cross_repo"$'\t'"$lease"$'\t'"$local_state"$'\t'"$worktree"$'\t'"$eligible"$'\t'"${refusals:--}"$'\n'
        stacked_prs+="${stacked_prs:+, }#$number"
        # A fork's branch name means nothing on origin. A PR from the default
        # branch would list every PR in the repo as its child.
        if [[ "$cross_repo" == false && "$head" != "$base" && "$head" != "$default" ]]; then
            queue+=("$((level + 1))"$'\t'"$head"$'\t'"$lease")
        fi
    done <<<"$children"
done
stacked="${stacked%$'\n'}"

if [[ -n "$reviewers" ]]; then
    strategy="merge"
    reason="PR #$pr has reviews from $reviewers"
elif [[ -n "$other_authors" ]]; then
    strategy="merge"
    reason="the branch has commits from $other_authors"
elif [[ -n "$stacked_prs" ]]; then
    strategy="merge"
    reason="PRs $stacked_prs are stacked on this branch, and a merge leaves their diffs unchanged"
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
printf 'STACKED_PRS=%q\n' "$stacked_prs"
printf 'STACKED=%q\n' "$stacked"
printf 'STRATEGY=%q\n' "$strategy"
printf 'REASON=%q\n' "$reason"
printf 'UNCLEAR=%q\n' "$unclear"
