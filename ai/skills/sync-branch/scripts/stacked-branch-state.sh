#!/usr/bin/env bash
# Branch-state checks that sync-branch-facts.sh and restack-children.sh share.
# Each one takes a branch that is stacked on the current one. Source this file.
#
#   branch_in_use_at <branch>
#       Prints the path of the first worktree that has <branch> checked out,
#       is rebasing or bisecting it, or is running a rebase that will move it,
#       and nothing when none does. A worktree mid-rebase shows as detached in
#       `git worktree list`, so the rebase and bisect state files are read too.
#       Fails when the worktrees can't be listed. Callers then treat the
#       branch as in use.
#
#   local_branch_state <branch> <sha>
#       Prints absent, same, ahead, behind, or diverged for refs/heads/<branch>
#       against <sha>. It prints diverged when the two can't be compared.
#
#   rebase_range_problem <level> <parent_sha> <lease> <parent_tip>
#       Prints why <parent_sha>..<lease>, the range a restack replays, may hold
#       commits that are not the PR's own, and nothing when it holds only
#       those. <parent_tip> is the local tip that the current branch had before
#       any rewrite. A level-1 PR can contain commits from that tip that origin lacks.
#
#   local_state_words <state>
#       Prints how the local branch relates to origin for an ahead, behind, or
#       diverged state, such as "is behind origin".

# The facts script writes this into a row's worktree column when
# branch_in_use_at fails.
# shellcheck disable=SC2034
WORKTREE_LIST_FAILED="(unknown: git worktree list failed)"

branch_in_use_at() {
    local branch="$1" porcelain line path="" common git_dir
    porcelain=$(git worktree list --porcelain) || return 1
    while IFS= read -r line; do
        case "$line" in
            "worktree "*)
                path="${line#worktree }"
                ;;
            "branch refs/heads/"*)
                # On a case-insensitive filesystem, two branch names that
                # differ only in case are the same ref.
                if [[ "${line,,}" == "branch refs/heads/${branch,,}" ]]; then
                    echo "$path"
                    return 0
                fi
                ;;
        esac
    done <<<"$porcelain"

    # The state files are read from the repository's own directories. A
    # worktree whose directory is missing still has them there.
    common=$(git rev-parse --path-format=absolute --git-common-dir) || return 1
    for git_dir in "$common" "$common"/worktrees/*; do
        if grep -qixF "refs/heads/$branch" "$git_dir/rebase-merge/head-name" "$git_dir/rebase-merge/update-refs" \
            "$git_dir/rebase-apply/head-name" 2>/dev/null ||
            grep -qixF "$branch" "$git_dir/BISECT_START" 2>/dev/null; then
            if [[ -f "$git_dir/gitdir" ]]; then
                dirname "$(<"$git_dir/gitdir")"
            else
                path="${porcelain%%$'\n'*}"
                echo "${path#worktree }"
            fi
            return 0
        fi
    done
}

local_branch_state() {
    local branch="$1" sha="$2" local_sha
    if ! git rev-parse --verify --quiet "refs/heads/$branch" >/dev/null; then
        echo absent
    elif ! local_sha=$(git rev-parse --verify --quiet "refs/heads/$branch^{commit}"); then
        echo diverged
    elif [[ "$local_sha" == "$sha" ]]; then
        echo same
    elif git merge-base --is-ancestor "$sha" "$local_sha" 2>/dev/null; then
        echo ahead
    elif git merge-base --is-ancestor "$local_sha" "$sha" 2>/dev/null; then
        echo behind
    else
        echo diverged
    fi
}

rebase_range_problem() {
    local level="$1" parent_sha="$2" lease="$3" parent_tip="$4"
    if ! git merge-base --is-ancestor "$parent_sha" "$lease" 2>/dev/null; then
        echo "it does not contain its parent's tip ${parent_sha:0:7}"
    elif [[ "$level" == 1 && "$(git merge-base "$parent_tip" "$lease" 2>/dev/null)" != "$parent_sha" ]]; then
        echo "it contains commits of its parent branch that origin lacks"
    elif [[ "$(git rev-list --merges --count "$parent_sha..$lease" 2>/dev/null)" != 0 ]]; then
        echo "it has merge commits that a rebase would flatten"
    fi
}

local_state_words() {
    case "$1" in
        ahead) echo "is ahead of origin" ;;
        behind) echo "is behind origin" ;;
        *) echo "has diverged from origin" ;;
    esac
}
