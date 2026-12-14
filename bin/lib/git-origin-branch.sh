#!/usr/bin/env bash
# Name the branch on origin that a local branch pushes to, and print it.
#
# A local branch can have another name from its branch on origin, as after
# `gh pr checkout` or `git switch -c session --track origin/feature`. The name
# comes from branch.<branch>.merge when branch.<branch>.remote is origin. A
# branch created from its base tracks the base. That upstream is the PR's base
# and not its head, so an upstream named in <excluded> prints <branch>. An
# upstream on another remote, a pull ref, or no upstream also prints <branch>.
#
# bin/git-pr resolves the push target on its own. It also reads
# branch.<branch>.pushRemote and remote.pushDefault, and it treats remote "."
# as a local branch. This function reads only branch.<branch>.remote.
#
# Usage: origin_branch_name <branch> [excluded...]
origin_branch_name() {
    local branch="$1" remote merge name excluded
    shift
    remote=$(git config --get "branch.${branch}.remote" 2> /dev/null) || remote=""
    # Git reads the first of several merge entries as the upstream.
    merge=$(git config --get-all "branch.${branch}.merge" 2> /dev/null | sed -n 1p) || merge=""
    name="${merge#refs/heads/}"
    if [ "$remote" != origin ] || [[ "$merge" != refs/heads/?* ]]; then
        name="$branch"
    fi
    for excluded in "$@"; do
        if [ "$name" = "$excluded" ]; then
            name="$branch"
        fi
    done
    printf '%s\n' "$name"
}

# Print the name of origin's default branch, or nothing when origin/HEAD is
# unset. The function reads the full target of origin/HEAD. The --short form
# reads remotes/origin/<name> when a local branch is named origin/<name>.
origin_default_branch() {
    local target
    target=$(git symbolic-ref --quiet refs/remotes/origin/HEAD 2> /dev/null) || return 0
    case "$target" in
        refs/remotes/origin/?*) printf '%s\n' "${target#refs/remotes/origin/}" ;;
    esac
}
