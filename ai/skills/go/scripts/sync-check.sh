#!/usr/bin/env bash
# Answers the two questions that /go's Sync branch step asks about the branch.
#
# Usage:
#   sync-check.sh eligible <pr>
#     Fetches the base and prints {"eligible", "reasons", "ref", "head"}.
#     eligible is true only when a squash and rebase needs no answer from the
#     user and rewrites no commit that another person or PR relies on. ref is
#     the base ref, such as origin/main, and head is the full sha of HEAD.
#
#   sync-check.sh compare <base-ref> <before>
#     Prints {"same", "pushed", "undoable", "head"}.
#       same      <before> and HEAD make the same change to the base that each
#                 one is built on. Line numbers and unchanged lines are ignored.
#       pushed    origin's copy of the current branch contains HEAD. It is false
#                 when HEAD is an older commit of <before>, as after a squash
#                 that stopped between its reset and its commit.
#       undoable  `git reset --keep <before>` loses nothing, and a plain push
#                 works after it. Either the tree is clean and same is true, or
#                 every change is staged and the index holds <before>'s files.
#                 <before> contains every commit of origin's copy of the branch.
#
# Neither command changes the branch. Exits 1 when an answer could not be computed.

set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PR_BASE="$SCRIPT_DIR/../../../../bin/lib/git-pr-base.sh"
FACTS="$SCRIPT_DIR/../../sync-branch/scripts/sync-branch-facts.sh"
# shellcheck source=bin/lib/git-origin-branch.sh
source "$SCRIPT_DIR/../../../../bin/lib/git-origin-branch.sh"

die() {
    echo "sync-check: $1" >&2
    exit 1
}

reasons=()
add_reason() {
    reasons+=("$1")
}

print_eligible() {
    jq -n --arg ref "$REF" --arg head "$(git rev-parse HEAD)" \
        '{eligible: ($ARGS.positional | length == 0), reasons: $ARGS.positional, ref: $ref, head: $head}' \
        --args "${reasons[@]}"
}

check_facts() {
    local pr_base facts err
    pr_base=$(bash "$PR_BASE" 2>/dev/null) || pr_base=""
    eval "$pr_base"
    if [[ -z "$BASE" || -z "$REF" ]]; then
        add_reason "could not resolve the PR's base branch"
        return
    fi
    [[ -z "$NOTES" ]] || add_reason "the base branch is uncertain: $NOTES"
    [[ "$BASE" == "$DEFAULT" ]] || add_reason "the branch is stacked on $BASE"
    # Without the glob, git can match another ref when origin has no $BASE branch.
    # With the glob, a missing branch is not an error, so rev-parse checks for the ref.
    if ! git fetch --quiet origin "+refs/heads/${BASE}*:refs/remotes/origin/${BASE}*" 2>/dev/null ||
        ! git rev-parse --verify --quiet "refs/remotes/origin/$BASE" >/dev/null; then
        add_reason "could not fetch $BASE from origin"
        return
    fi
    REF="origin/$BASE"

    err=$(mktemp)
    if ! facts=$("$FACTS" "$REF" "$BASE" "$DEFAULT" 2>"$err"); then
        add_reason "$(tail -n 1 "$err")"
        rm -f "$err"
        return
    fi
    rm -f "$err"
    eval "$facts"
    [[ "$PR" == "$1" ]] || add_reason "the branch's open PR is #${PR:-none}, not #$1"
    # The facts script picks merge when someone else reviewed, committed, or stacked a PR on the branch.
    [[ "$STRATEGY" != merge ]] || add_reason "$REASON"
    [[ -z "$UNCLEAR" ]] || add_reason "$UNCLEAR"
    ((BEHIND > 0 || COMMITS > 1)) || add_reason "the branch is already at most one commit on the current $BASE"
}

eligible() {
    local pr="$1" pr_state
    BASE="" REF="" NOTES="" DEFAULT=""
    pr_state=$(GH_PROMPT_DISABLED=1 gh pr view "$pr" --json state,isDraft --jq '"\(.state) \(.isDraft)"' 2>/dev/null) || pr_state=""
    case "$pr_state" in
        "OPEN true") check_facts "$pr" ;;
        "OPEN false") add_reason "the PR is already ready for review" ;;
        "") add_reason "could not read PR #$pr" ;;
        *) add_reason "PR #$pr is not open" ;;
    esac
    print_eligible
}

# change <base-ref> <commit> -> prints the patch id of the diff from the merge
# base to <commit>, and nothing when the diff is empty.
change() {
    local base
    base=$(git merge-base "$1" "$2") || return 1
    git diff --unified=0 --inter-hunk-context=0 --binary --full-index --no-renames --no-ext-diff --no-textconv \
        --no-color --submodule=short --src-prefix=a/ --dst-prefix=b/ "$base" "$2" |
        git patch-id --verbatim
}

compare() {
    local ref="$1" before="$2" branch head remote old new changes unstaged same=false pushed=false undoable=false
    branch=$(git symbolic-ref --quiet --short HEAD) || die "HEAD is detached"
    before=$(git rev-parse --verify --quiet "$before^{commit}") || die "'$2' does not resolve to a commit"
    old=$(change "$ref" "$before") || die "could not diff $before against $ref"
    new=$(change "$ref" HEAD) || die "could not diff HEAD against $ref"
    [[ "$old" != "$new" ]] || same=true
    head=$(git rev-parse HEAD)
    remote=$(origin_tip "$branch") || die "could not read origin/$branch"
    if [[ -n "$remote" ]]; then
        fetch_if_missing "$remote" "$branch" || die "could not fetch origin/$branch"
        if [[ "$head" == "$before" ]] || ! git merge-base --is-ancestor "$head" "$before"; then
            if git merge-base --is-ancestor "$head" "$remote"; then
                pushed=true
            elif (($? != 1)); then
                die "could not compare HEAD with origin/$branch"
            fi
        fi
    fi
    changes=$(git status --porcelain --untracked-files=all) || die "could not read the working tree"
    # The second status column is a space only when the file has no change beyond the index.
    unstaged=$(grep -v '^. ' <<<"$changes" || true)
    if [[ -z "$changes" ]]; then
        undoable=$same
    elif [[ -z "$unstaged" && "$(git write-tree)" == "$(git rev-parse "$before^{tree}")" ]]; then
        undoable=true
    fi
    if [[ -n "$remote" ]] && ! git merge-base --is-ancestor "$remote" "$before"; then
        undoable=false
    fi
    jq -n --argjson same "$same" --argjson pushed "$pushed" --argjson undoable "$undoable" --arg head "$head" \
        '{same: $same, pushed: $pushed, undoable: $undoable, head: $head}'
}

case "${1:-}:$#" in
    eligible:2) eligible "$2" ;;
    compare:3) compare "$2" "$3" ;;
    *) die "usage: sync-check.sh eligible <pr> | compare <base-ref> <before>" ;;
esac
