#!/usr/bin/env bash
# Rebases the PRs stacked on the current branch onto its rewritten tip and
# pushes them, after /sync-branch squashed or rebased and pushed the branch.
#
# Usage: restack-children.sh [--print-only] <facts-file> <new-tip>
#   facts-file    the output of sync-branch-facts.sh from before the rewrite
#   new-tip       the branch's tip after the rewrite, which must be on origin
#   --print-only  restack nothing and print the commands for every PR
#
# It acts only on STACKED rows with eligible=yes, in the order the facts file
# lists them. Before it rebases a row, and again before it pushes, it confirms
# that no worktree uses the branch and that the local branch is absent or still
# at the lease. It never acts on a branch that the facts file's PROTECTED lists. A row
# below level 1 is restacked only when this run restacked its parent. Each
# rebase runs in a temporary detached worktree, so no worktree ever has the
# PR's branch checked out. Each push leases on the sha the facts file recorded.
# It never moves a local branch. It prints the command that moves the local
# branch of a PR it restacked. Every PR it does not restack gets the commands
# to do it by hand, unless running them could lose or duplicate commits.
#
# Exits 0 once every row is handled, including rows it skipped after a
# conflict or a rejected push. Exits 1 without touching anything when the
# facts file is missing or lacks PROTECTED or HEAD_SHA, the current branch is not the
# facts file's BRANCH, or origin's branch is not at <new-tip>.

set -euo pipefail

# shellcheck source=ai/skills/sync-branch/scripts/stacked-branch-state.sh
source "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/stacked-branch-state.sh"

usage="usage: restack-children.sh [--print-only] <facts-file> <new-tip>"
print_only=false
if [[ "${1:-}" == --print-only ]]; then
    print_only=true
    shift
fi
facts_file="${1:?$usage}"
new_tip_arg="${2:?$usage}"

refuse() {
    echo "restack-children: $1" >&2
    exit 1
}

# origin_sha <branch> -> prints the sha of origin's <branch>, and nothing when
# origin has no such branch. It fails when origin can't be read.
origin_sha() {
    local line
    line=$(git ls-remote origin "refs/heads/$1" 2>/dev/null) || return 1
    echo "${line%%[[:space:]]*}"
}

[[ -f "$facts_file" ]] || refuse "no facts file at $facts_file; run Step 1 again"
BRANCH="" STACKED="" PROTECTED="" HEAD_SHA=""
eval "$(cat "$facts_file")"
[[ -n "$BRANCH" ]] || refuse "$facts_file has no BRANCH"
[[ -n "$PROTECTED" ]] || refuse "$facts_file has no PROTECTED; run Step 1 again"
[[ -n "$HEAD_SHA" ]] || refuse "$facts_file has no HEAD_SHA; run Step 1 again"
[[ "$(git symbolic-ref --quiet --short HEAD || true)" == "$BRANCH" ]] ||
    refuse "the current branch is not $BRANCH, the branch the facts file describes"
new_tip=$(git rev-parse --verify --quiet "$new_tip_arg^{commit}") || refuse "'$new_tip_arg' is not a commit"
remote_tip=$(origin_sha "$BRANCH") || refuse "could not read origin/$BRANCH"
[[ "$remote_tip" == "$new_tip" ]] ||
    refuse "origin/$BRANCH is not at ${new_tip:0:7}; push $BRANCH before restacking the PRs on it"

tmp=$(mktemp -d)
# `git worktree prune` is not used here. It would also delete the records of
# the user's worktrees whose directories are missing.
cleanup() {
    local wt
    for wt in "$tmp"/*; do
        git worktree remove --force "$wt" >/dev/null 2>&1 || true
    done
    rm -rf "$tmp"
}
trap cleanup EXIT

# The new sha of each head this run restacked.
declare -A restacked=()

# A fork's branch can have the same name as a parent, so only same-repo rows count.
pr_of() {
    awk -F'\t' -v head="$1" '$3 == head && $7 == "false" { print $2; exit }' <<<"$STACKED"
}

# Prints the commands that restack the current row by hand onto <new parent tip>.
# It reads the row's fields from the read loop's variables.
print_commands() {
    local new_parent q_head switch="" git="git" worktree current range_problem
    printf -v new_parent '%q' "$1"
    printf -v q_head '%q' "$head"
    if [[ "$parent_sha" == - ]]; then
        echo "    Its parent's tip is unknown, so check its history with git log before rebasing it."
        return
    fi
    if [[ "$cross_repo" == true ]]; then
        if [[ "$1" == "origin/$parent" ]]; then
            # In the author's clone, origin is their fork.
            echo "    Its author rebases the commits after $parent_sha onto the new tip of $parent in this repository, in their fork."
        else
            echo "    Its author restacks it in their fork:"
            echo "    git rebase --no-update-refs --onto $new_parent $parent_sha"
        fi
        return
    fi
    if [[ "$lease" == - ]]; then
        echo "    Its branch could not be read from origin, so no push can lease on its sha. Check that origin has $q_head before restacking it."
        return
    fi
    range_problem=$(rebase_range_problem "$level" "$parent_sha" "$lease" "$HEAD_SHA")
    if [[ -n "$range_problem" ]]; then
        echo "    No command is printed, because $range_problem. A rebase of $parent_sha..$lease would replay commits that are not its own, or drop changes made only in a merge commit. Restack its own commits onto $new_parent by hand."
        return
    fi
    if ! worktree=$(branch_in_use_at "$head"); then
        echo "    git worktree list failed, so check whether a worktree uses $q_head first."
    fi
    if [[ -z "$worktree" ]]; then
        switch="git switch $q_head && "
    else
        printf -v git 'git -C %q' "$worktree"
        # A worktree that is rebasing or bisecting the branch has a detached
        # HEAD. The rebase below would then move that HEAD and not the branch.
        current=$(git -C "$worktree" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
        if [[ "${current,,}" != "${head,,}" ]]; then
            printf '    %q is rebasing or bisecting %s. Run %s rebase --abort or %s bisect reset first.\n' "$worktree" "$q_head" "$git" "$git"
        fi
    fi
    if [[ "$(local_branch_state "$head" "$lease")" == diverged ]]; then
        echo "    Reconcile the local branch $q_head with $lease first. The merge below fails until the branch contains that commit."
    fi
    # The push leases on origin's sha. The merge stops the commands unless the
    # branch that is rebased contains that sha, so the push cannot drop commits
    # that only origin has.
    echo "    $switch$git merge --ff-only $lease && $git rebase --no-update-refs --onto $new_parent $parent_sha"
    printf '    git push --force-with-lease=%q origin %s\n' "refs/heads/$head:$lease" "$q_head"
}

# Prints why a row is skipped, and the commands to restack it by hand.
skip() {
    local why="$1" new_parent="$2"
    echo "#$pr $head: not restacked: $why"
    print_commands "$new_parent"
}

# Prints why the row's branch may not be rebased and pushed now, and nothing when it may.
blocked_now() {
    local in_use now_local
    if ! in_use=$(branch_in_use_at "$head"); then
        echo "could not list the worktrees"
    elif [[ -n "$in_use" ]]; then
        echo "it is now in use in $in_use"
    else
        now_local=$(local_branch_state "$head" "$lease")
        [[ "$now_local" == absent || "$now_local" == same ]] ||
            echo "since the facts were read, the local branch $(local_state_words "$now_local")"
    fi
}

while IFS=$'\t' read -r -u 3 level pr head parent parent_sha _author cross_repo lease _local _worktree eligible reason; do
    [[ -n "$level" ]] || continue
    if [[ "$cross_repo" == false ]] && grep -qxF -- "$head" <<<"$PROTECTED"; then
        echo "#$pr $head: not restacked: $head is the base or default branch, so nothing may rebase or force-push it"
        continue
    fi
    if [[ "$level" == 1 ]]; then
        new_parent="$new_tip"
    elif [[ -n "${restacked[$parent]:-}" ]]; then
        new_parent="${restacked[$parent]}"
    else
        parent_pr=$(pr_of "$parent")
        skip "#$parent_pr was not restacked, so run these after restacking #$parent_pr" "origin/$parent"
        continue
    fi

    if $print_only; then
        skip "you asked for the commands only" "$new_parent"
        continue
    fi
    if [[ "$eligible" != yes ]]; then
        skip "$reason" "$new_parent"
        continue
    fi
    blocked=$(blocked_now)
    if [[ -n "$blocked" ]]; then
        skip "$blocked" "$new_parent"
        continue
    fi

    wt="$tmp/$pr"
    wt_git=(git -C "$wt" -c core.hooksPath=/dev/null -c core.sparseCheckout=true)
    # The worktree checks out only the root .gitignore, so a large repo does not
    # write its whole tree to disk for each PR. `git sparse-checkout set` is not
    # used because in a linked worktree it sets extensions.worktreeConfig in the
    # shared repo config.
    if ! git -c core.hooksPath=/dev/null worktree add --quiet --no-checkout --detach "$wt" "$lease" >/dev/null 2>&1 ||
        ! sparse_file=$(git -C "$wt" rev-parse --path-format=absolute --git-path info/sparse-checkout) ||
        ! mkdir -p "${sparse_file%/*}" || ! echo /.gitignore >"$sparse_file" ||
        ! "${wt_git[@]}" read-tree -mu HEAD >/dev/null 2>&1; then
        skip "could not check out $lease in a temporary worktree" "$new_parent"
        continue
    fi
    if ! rebase_error=$("${wt_git[@]}" rebase --quiet --no-update-refs --onto "$new_parent" "$parent_sha" 2>&1); then
        why="the rebase onto ${new_parent:0:7} conflicts"
        [[ -n "$(git -C "$wt" ls-files --unmerged)" ]] || why="the rebase onto ${new_parent:0:7} failed: ${rebase_error//$'\n'/ }"
        "${wt_git[@]}" rebase --abort >/dev/null 2>&1 || true
        skip "$why" "$new_parent"
        continue
    fi
    new_sha=$(git -C "$wt" rev-parse HEAD)
    # A worktree can check out the branch while the rebase runs.
    blocked=$(blocked_now)
    if [[ -n "$blocked" ]]; then
        skip "$blocked" "$new_parent"
        continue
    fi
    if ! push_error=$(git push --quiet --force-with-lease="refs/heads/$head:$lease" origin "$new_sha:refs/heads/$head" 2>&1); then
        why="the push to origin failed: ${push_error//$'\n'/ }"
        # The commands printed for a branch that moved on origin start from
        # its new sha, so they keep the commits pushed there.
        if now=$(origin_sha "$head") && [[ -n "$now" && "$now" != "$lease" ]] &&
            git fetch --quiet origin "refs/heads/$head" 2>/dev/null; then
            why="origin/$head moved to ${now:0:7} after the facts were read"
            lease="$now"
        fi
        skip "$why" "$new_parent"
        continue
    fi
    restacked[$head]="$new_sha"
    echo "#$pr $head: restacked onto ${new_parent:0:7} and pushed (${lease:0:7} -> ${new_sha:0:7})"

    if local_sha=$(git rev-parse --verify --quiet "refs/heads/$head"); then
        echo "    The local branch $head stays at ${local_sha:0:7}. This moves it to the pushed commit:"
        printf '    git branch --force %q %s\n' "$head" "$new_sha"
    fi
done 3<<<"$STACKED"
