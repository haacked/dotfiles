#!/usr/bin/env bash
# Branch-state checks that sync-branch-facts.sh and restack-children.sh share.
# Each one takes a branch that is stacked on the current one. Source this file.
#
#   branch_in_use_at <branch>
#       Prints the path of the first worktree that has <branch> checked out,
#       or is rebasing or bisecting it, and nothing when none does. A worktree
#       mid-rebase shows as detached in `git worktree list`, so the rebase and
#       bisect state files are read too. Fails when the worktrees can't be
#       listed. Callers then treat the branch as in use.
#
#   local_branch_state <branch> <sha>
#       Prints absent, same, ahead, behind, or diverged for refs/heads/<branch>
#       against <sha>. It prints diverged when the two can't be compared.
#
#   local_state_words <state>
#       Prints how the local branch relates to origin for an ahead, behind, or
#       diverged state, such as "is behind origin".

# The facts script writes this into a row's worktree column when
# branch_in_use_at fails. The restack script must not print it as a path.
# shellcheck disable=SC2034
WORKTREE_LIST_FAILED="(unknown: git worktree list failed)"

branch_in_use_at() {
    local branch="$1" porcelain line path="" git_dir
    porcelain=$(git worktree list --porcelain) || return 1
    while IFS= read -r line; do
        case "$line" in
            "worktree "*)
                path="${line#worktree }"
                ;;
            "branch refs/heads/$branch")
                echo "$path"
                return 0
                ;;
        esac
    done <<<"$porcelain"

    while IFS= read -r line; do
        [[ "$line" == "worktree "* ]] || continue
        path="${line#worktree }"
        git_dir=$(git -C "$path" rev-parse --absolute-git-dir 2>/dev/null) || continue
        if grep -qxF "refs/heads/$branch" "$git_dir/rebase-merge/head-name" "$git_dir/rebase-apply/head-name" 2>/dev/null ||
            grep -qxF "$branch" "$git_dir/BISECT_START" 2>/dev/null; then
            echo "$path"
            return 0
        fi
    done <<<"$porcelain"
}

local_branch_state() {
    local branch="$1" sha="$2" local_sha
    if ! local_sha=$(git rev-parse --verify --quiet "refs/heads/$branch^{commit}"); then
        echo absent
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

local_state_words() {
    case "$1" in
        ahead) echo "is ahead of origin" ;;
        behind) echo "is behind origin" ;;
        *) echo "has diverged from origin" ;;
    esac
}
