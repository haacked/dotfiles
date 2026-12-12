#!/usr/bin/env bash
# Sourced by the sync-branch test suite after it sets TESTTMP. It defines the
# assertions and git fixtures the suite uses. It also writes a gh stub to
# ${TESTTMP}/bin and puts that directory first on PATH. An ssh stub in the same
# directory appends its arguments to SSH_CALLS, which defaults to
# ${TESTTMP}/ssh-calls, and exits 1. No ssh call reaches a network.
#
# The stub answers:
#   gh repo view                   STUB_ORG (default acme)
#   gh repo view --json nameWithOwner  STUB_REPO (default: the last two parts of origin's URL)
#   gh pr list --head <b>          STUB_PR_JSON (default []). The stub writes the arguments of
#                                  this call to STUB_PR_ARGS, one per line.
#   gh pr list --base <b>          ${STUB_CHILDREN_DIR}/<b>.json, or [] when absent
#   gh api graphql                 a team count of 1 for each login in STUB_TEAM_MEMBERS
#   any other gh api call          STUB_REVIEWS_JSON (default [])
#
# STUB_FAIL names the call that exits non-zero: repo-view, repo-name (the
# nameWithOwner lookup only), pr-list (the --head
# lookup only), pr-base (every --base lookup), graphql, or api (the
# reviews call only). STUB_FAIL_BASE=<b> fails only the --base lookup for <b>.

mkdir -p "${TESTTMP}/bin"
cat > "${TESTTMP}/bin/gh" <<'STUB'
#!/usr/bin/env bash
cmd="$1"
[[ "$cmd" == "repo" ]] && cmd="repo-$2"
[[ "$cmd" == "repo-view" && " $* " == *" nameWithOwner "* ]] && cmd="repo-name"
base=""
if [[ "$1" == "pr" && "$2" == "list" ]]; then
    cmd="pr-list"
    args=("$@")
    for ((i = 0; i < ${#args[@]}; i++)); do
        case "${args[i]}" in
            --base) cmd="pr-base" base="${args[i + 1]:-}" ;;
            --base=*) cmd="pr-base" base="${args[i]#--base=}" ;;
        esac
    done
fi
if [[ "$1" == "api" ]]; then
    case "${2:-}" in
        graphql) cmd="graphql" ;;
    esac
fi
if [[ "$cmd" == "${STUB_FAIL:-}" || ("$cmd" == "pr-base" && -n "${STUB_FAIL_BASE:-}" && "$base" == "$STUB_FAIL_BASE") ]]; then
    echo "gh: stub failure" >&2
    exit 1
fi
case "$cmd" in
    repo-view) echo "${STUB_ORG-acme}" ;;
    repo-name) echo "${STUB_REPO-$(git remote get-url origin | sed -E 's|\.git$||; s|.*/([^/]+/[^/]+)$|\1|')}" ;;
    pr-list)
        printf '%s\n' "$@" >"$STUB_PR_ARGS"
        echo "${STUB_PR_JSON:-[]}"
        ;;
    pr-base)
        if [[ -f "${STUB_CHILDREN_DIR}/${base}.json" ]]; then
            cat "${STUB_CHILDREN_DIR}/${base}.json"
        else
            echo "[]"
        fi
        ;;
    graphql)
        login="" count=0
        for arg in "$@"; do
            [[ "$arg" == login=* ]] && login="${arg#login=}"
        done
        for member in ${STUB_TEAM_MEMBERS:-}; do
            [[ "$member" == "$login" ]] && count=1
        done
        echo "{\"data\":{\"organization\":{\"teams\":{\"totalCount\":$count}}}}"
        ;;
    api) echo "${STUB_REVIEWS_JSON:-[]}" ;;
    *) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
STUB
chmod +x "${TESTTMP}/bin/gh"
cat > "${TESTTMP}/bin/ssh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"${SSH_CALLS:-$(dirname "$0")/../ssh-calls}"
exit 1
STUB
chmod +x "${TESTTMP}/bin/ssh"
export PATH="${TESTTMP}/bin:${PATH}"
export STUB_CHILDREN_DIR="${TESTTMP}/children"
export STUB_TEAM_MEMBERS="alice carol"
export GITHUB_ACCOUNTS_FILE="${TESTTMP}/accounts.tsv"
export STUB_PR_ARGS="${TESTTMP}/pr-list-args"
# Git prefers GIT_SSH_COMMAND to core.sshCommand and GIT_SSH, so an ssh command
# that the suite inherits never runs.
export GIT_SSH_COMMAND=false
unset SSH_CALLS

# stub_children <base> <json> -> makes `gh pr list --base <base>` print <json>.
stub_children() {
    mkdir -p "$(dirname "${STUB_CHILDREN_DIR}/$1.json")"
    printf '%s\n' "$2" >"${STUB_CHILDREN_DIR}/$1.json"
}

# pr_row <number> <head> [author] [cross-repo] -> one PR object as gh pr list --json prints it.
pr_row() {
    printf '{"number":%s,"headRefName":"%s","author":{"login":"%s"},"isCrossRepository":%s}' \
        "$1" "$2" "${3:-me}" "${4:-false}"
}

passes=0
failures=0

assert_eq() {
    local description="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        passes=$((passes + 1))
    else
        echo "FAIL: $description"
        echo "  expected: $expected"
        echo "  actual:   $actual"
        failures=$((failures + 1))
    fi
}

assert_contains() {
    local description="$1" needle="$2" haystack="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        passes=$((passes + 1))
    else
        echo "FAIL: $description"
        echo "  expected to contain: $needle"
        echo "  actual: $haystack"
        failures=$((failures + 1))
    fi
}

assert_not_contains() {
    local description="$1" needle="$2" haystack="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        passes=$((passes + 1))
    else
        echo "FAIL: $description"
        echo "  expected not to contain: $needle"
        echo "  actual: $haystack"
        failures=$((failures + 1))
    fi
}

git_quiet() {
    git -c commit.gpgsign=false "$@" >/dev/null 2>&1
}

# commit_file <file> [content] -> commits a new file, so a rebase replays a real patch.
commit_file() {
    echo "${2:-$1}" >"$1"
    git add "$1"
    git_quiet commit -m "$1"
}

# child_branch <name> <parent> [count] -> creates <name> from <parent> with
# count commits, each adding its own file, pushes it, and checks out feature.
child_branch() {
    local i
    git checkout -q -b "$1" "$2"
    for ((i = 0; i < ${3:-1}; i++)); do
        commit_file "${1//\//-}-$i.txt"
    done
    git_quiet push origin "$1"
    git checkout -q feature
}

origin_sha() {
    git ls-remote origin "refs/heads/$1" | cut -f1
}
