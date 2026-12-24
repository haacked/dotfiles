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
