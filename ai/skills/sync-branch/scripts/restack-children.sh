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
# lists them, and checks each row's branch again right before acting. A row
# below level 1 is restacked only when this run restacked its parent. Each
# rebase runs in a temporary detached worktree, so no worktree ever has the
# PR's branch checked out. Each push leases on the sha the facts file recorded.
# Every PR it does not restack gets the commands to do it by hand.
#
# Exits 0 once every row is handled, including rows it skipped after a
# conflict or a rejected push. Exits 1 without touching anything when the
# facts file is missing, the current branch is not the facts file's BRANCH, or
# origin's branch is not at <new-tip>.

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

[[ -f "$facts_file" ]] || refuse "no facts file at $facts_file; run Step 1 again"
BRANCH="" STACKED=""
eval "$(cat "$facts_file")"
[[ -n "$BRANCH" ]] || refuse "$facts_file has no BRANCH"
[[ "$(git symbolic-ref --quiet --short HEAD || true)" == "$BRANCH" ]] ||
    refuse "the current branch is not $BRANCH, the branch the facts file describes"
new_tip=$(git rev-parse --verify --quiet "$new_tip_arg^{commit}") || refuse "'$new_tip_arg' is not a commit"
remote_line=$(git ls-remote origin "refs/heads/$BRANCH") || refuse "could not read origin/$BRANCH"
[[ "${remote_line%%[[:space:]]*}" == "$new_tip" ]] ||
    refuse "origin/$BRANCH is not at ${new_tip:0:7}; push $BRANCH before restacking the PRs on it"

tmp=$(mktemp -d)
cleanup() {
    rm -rf "$tmp"
    git worktree prune >/dev/null 2>&1 || true
}
trap cleanup EXIT

# The new sha of each head this run restacked.
declare -A restacked=()

pr_of() {
    awk -F'\t' -v head="$1" '$3 == head { print $2; exit }' <<<"$STACKED"
}

# Prints the commands that restack a row by hand onto <new parent tip>.
print_commands() {
    local new_parent="$1"
    if [[ "$parent_sha" == - ]]; then
        echo "    Its parent's tip is unknown, so check its history with git log before rebasing it."
        return
    fi
    if [[ "$lease" != - ]] && ! git merge-base --is-ancestor "$parent_sha" "$lease" 2>/dev/null; then
        echo "    Check which of these commits are its own, because the rebase replays all of them:"
        echo "    git log --oneline $parent_sha..$lease"
    fi
    if [[ "$cross_repo" == true ]]; then
        echo "    Its author restacks it in their fork:"
        echo "    git rebase --onto $new_parent $parent_sha"
        return
    fi
    if [[ "$worktree" != - ]]; then
        echo "    git -C $worktree rebase --onto $new_parent $parent_sha"
    else
        echo "    git switch $head && git rebase --onto $new_parent $parent_sha"
    fi
    echo "    git push --force-with-lease=refs/heads/$head:$lease origin $head"
}

# Prints why a row is skipped, and the commands to restack it by hand.
skip() {
    local why="$1" new_parent="$2"
    echo "#$pr $head: not restacked: $why"
    print_commands "$new_parent"
}

while IFS=$'\t' read -r -u 3 level pr head parent parent_sha _author cross_repo lease _local worktree eligible reason; do
    [[ -n "$level" ]] || continue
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
    if ! in_use=$(branch_in_use_at "$head"); then
        skip "could not list the worktrees" "$new_parent"
        continue
    fi
    if [[ -n "$in_use" ]]; then
        worktree="$in_use"
        skip "it is now in use in $in_use" "$new_parent"
        continue
    fi
    now_local=$(local_branch_state "$head" "$lease")
    if [[ "$now_local" != absent && "$now_local" != same ]]; then
        skip "since the facts were read, the local branch $(local_state_words "$now_local")" "$new_parent"
        continue
    fi

    wt="$tmp/$pr"
    if ! git -c core.hooksPath=/dev/null worktree add --quiet --detach "$wt" "$lease" >/dev/null 2>&1; then
        skip "could not check out $lease in a temporary worktree" "$new_parent"
        continue
    fi
    if ! git -C "$wt" -c core.hooksPath=/dev/null rebase --quiet --no-update-refs --onto "$new_parent" "$parent_sha" >/dev/null 2>&1; then
        git -C "$wt" rebase --abort >/dev/null 2>&1 || true
        skip "the rebase onto ${new_parent:0:7} conflicts" "$new_parent"
        continue
    fi
    new_sha=$(git -C "$wt" rev-parse HEAD)
    if ! git push --quiet --force-with-lease="refs/heads/$head:$lease" origin "$new_sha:refs/heads/$head" 2>/dev/null; then
        skip "origin rejected the push, because origin/$head is no longer at ${lease:0:7}" "$new_parent"
        continue
    fi
    restacked[$head]="$new_sha"
    echo "#$pr $head: restacked onto ${new_parent:0:7} and pushed (${lease:0:7} -> ${new_sha:0:7})"

    if [[ "$(git rev-parse --verify --quiet "refs/heads/$head" || true)" == "$lease" ]]; then
        if git branch --force "$head" "$new_sha" >/dev/null 2>&1; then
            echo "    The local branch $head moved to ${new_sha:0:7}."
        else
            echo "    The local branch $head stays at ${lease:0:7}, because git branch -f refused to move it."
        fi
    fi
done 3<<<"$STACKED"
