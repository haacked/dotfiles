#!/usr/bin/env bash
# Tests for ci-check-status.sh's counts when Veria AI's check run sits in the rollup.
#
# Veria AI is a GitHub App that reviews PRs. Its check run is a reviewer, not CI: it
# can stay IN_PROGRESS for an hour after its review posts. ci-check-status.sh leaves
# checks that checks-rollup.jq marks reviewer: true out of total, passed, pending, and
# failed, and lists them under reviewer_checks as {name, state}.
#
# A fake gh on PATH answers `gh pr view` and `gh run list` from one fixture file per
# case, so no test reaches the network. Any other call fails and is logged, so a new
# call shape shows up as a failure that names the call.
#
# Usage: test-ci-check-status.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib/test-helpers.sh
source "${SCRIPT_DIR}/../../../../../bin/lib/test-helpers.sh"
STATUS="${SCRIPT_DIR}/../ci-check-status.sh"

REPO_SLUG="acme/widgets"
PR="4242"
HEAD_SHA="1f0a2b3c4d5e6f708192a3b4c5d6e7f809a1b2c3"
VERIA="Veria AI - PR Review"

TEST_ROOT=$(mktemp -d) || exit 1
trap 'rm -rf "${TEST_ROOT}"' EXIT

mkdir -p "${TEST_ROOT}/bin"

# The fixture (FAKE_GH_WORLD) is one JSON object:
#   rollup: the raw statusCheckRollup array
#   runs:   what `gh run list` returns
cat > "${TEST_ROOT}/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

world="${FAKE_GH_WORLD:?FAKE_GH_WORLD is not set}"

unexpected() {
  echo "fake gh: unexpected call: gh $*" >&2
  printf 'UNEXPECTED: %s\n' "$*" >> "${FAKE_GH_LOG:-/dev/null}"
  exit 1
}

case "${1:-} ${2:-}" in
  "pr view")
    [[ "$*" == *"--repo ${FAKE_GH_REPO}"* && "$*" == *statusCheckRollup* ]] || unexpected "$@"
    jq -c --arg sha "${FAKE_GH_HEAD}" \
      '{headRefName: "feature", headRefOid: $sha, isCrossRepository: false, statusCheckRollup: .rollup}' "$world"
    ;;
  "run list")
    jq -c '.runs // []' "$world"
    ;;
  *) unexpected "$@" ;;
esac
STUB
chmod +x "${TEST_ROOT}/bin/gh"

CASE_COUNT=0

# check_run <name> <workflow> <status> <conclusion> [<startedAt>]
check_run() {
  jq -c -n --arg name "$1" --arg wf "$2" --arg status "$3" --arg concl "$4" \
    --arg started "${5:-2026-09-01T00:00:00Z}" '
    {__typename: "CheckRun", name: $name, workflowName: $wf, status: $status,
     conclusion: (if $concl == "" then null else $concl end), startedAt: $started,
     detailsUrl: "https://github.com/acme/widgets/actions/runs/1/job/2"}'
}

# status_context <context> <state>
status_context() {
  jq -c -n --arg ctx "$1" --arg state "$2" '
    {__typename: "StatusContext", context: $ctx, state: $state,
     startedAt: "2026-09-01T00:00:00Z", targetUrl: "https://ci.example.com/build/1"}'
}

# world <check json...> -> a fixture whose rollup holds the checks
world() {
  jq -c -n '{rollup: [$ARGS.positional[] | fromjson],
    runs: [{databaseId: 77, status: "completed", conclusion: "failure", name: "CI",
            workflowName: "CI", headSha: "1f0a2b3c4d5e6f708192a3b4c5d6e7f809a1b2c3"}]}' --args "$@"
}

# run_status <world json>: runs ci-check-status.sh against the fixture and sets rc and out.
run_status() {
  CASE_COUNT=$((CASE_COUNT + 1))
  CASE_DIR="${TEST_ROOT}/case-${CASE_COUNT}"
  mkdir -p "${CASE_DIR}"
  printf '%s\n' "$1" > "${CASE_DIR}/world.json"
  rc=0
  out=$(env PATH="${TEST_ROOT}/bin:${PATH}" FAKE_GH_WORLD="${CASE_DIR}/world.json" \
    FAKE_GH_LOG="${CASE_DIR}/gh.log" FAKE_GH_REPO="${REPO_SLUG}" FAKE_GH_HEAD="${HEAD_SHA}" \
    "${STATUS}" "${PR}" "${REPO_SLUG}" 2> "${CASE_DIR}/err") || rc=$?
  check_eq "ci-check-status.sh exits 0 for case ${CASE_COUNT}" "$rc" "0"
}

# assert_out <description> <jq filter> <expected>: compares the filter's compact output
# over the last run's stdout. A run that did not print JSON fails every assertion.
assert_out() {
  local description="$1" filter="$2" expected="$3" actual
  actual=$(jq -c "$filter" <<<"$out" 2>/dev/null) || actual="invalid JSON: ${out}"
  if [[ "$actual" == "$expected" ]]; then
    passes=$((passes + 1))
  else
    echo "FAIL: ${description}"
    echo "  expected: ${expected}"
    echo "  actual:   ${actual}"
    [[ -s "${CASE_DIR}/err" ]] && sed 's/^/  stderr:   /' "${CASE_DIR}/err"
    grep '^UNEXPECTED' "${CASE_DIR}/gh.log" 2>/dev/null | sed 's/^/  gh:       /'
    failures=$((failures + 1))
  fi
}

COUNTS='{status, all_passed, total, passed, failed, pending}'
CI_PASS="$(check_run "test" "CI" "COMPLETED" "SUCCESS")"
CI_FAIL="$(check_run "test" "CI" "COMPLETED" "FAILURE")"
CI_RUNNING="$(check_run "test" "CI" "IN_PROGRESS" "")"
VERIA_RUNNING="$(check_run "${VERIA}" "" "IN_PROGRESS" "")"

# ── Veria beside CI ──────────────────────────────────────────────────────────

run_status "$(world "${CI_PASS}" "${VERIA_RUNNING}")"
assert_out "passing CI beside a running Veria check reports completed and all passed" "$COUNTS" \
  '{"status":"completed","all_passed":true,"total":1,"passed":1,"failed":0,"pending":0}'
assert_out "passing CI beside a running Veria check lists Veria as a reviewer check" '.reviewer_checks' \
  "[{\"name\":\"${VERIA}\",\"state\":\"IN_PROGRESS\"}]"

run_status "$(world "${CI_PASS}" "$(check_run "${VERIA}" "" "COMPLETED" "FAILURE")")"
assert_out "a failed Veria check beside passing CI reports all passed" "$COUNTS" \
  '{"status":"completed","all_passed":true,"total":1,"passed":1,"failed":0,"pending":0}'
assert_out "a failed Veria check is not a failed check" '.failed_checks' '[]'
assert_out "a failed Veria check keeps its state under reviewer_checks" '.reviewer_checks' \
  "[{\"name\":\"${VERIA}\",\"state\":\"FAILURE\"}]"

run_status "$(world "${CI_FAIL}" "${VERIA_RUNNING}")"
assert_out "failing CI beside a running Veria check counts one failure and nothing pending" "$COUNTS" \
  '{"status":"completed","all_passed":false,"total":1,"passed":0,"failed":1,"pending":0}'
assert_out "failing CI beside a running Veria check names only the CI check as failed" '[.failed_checks[] | {name, run_id}]' \
  '[{"name":"test","run_id":77}]'
assert_out "failing CI beside a running Veria check lists Veria as a reviewer check" '.reviewer_checks | length' '1'

run_status "$(world "${CI_RUNNING}" "$(check_run "${VERIA}" "" "COMPLETED" "NEUTRAL")")"
assert_out "running CI beside a finished Veria check counts only CI as pending" "$COUNTS" \
  '{"status":"in_progress","all_passed":false,"total":1,"passed":0,"failed":0,"pending":1}'

run_status "$(world "${CI_PASS}" \
  "$(check_run "${VERIA}" "" "COMPLETED" "FAILURE" "2026-09-01T00:00:00Z")" \
  "$(check_run "${VERIA}" "" "IN_PROGRESS" "" "2026-09-01T00:05:00Z")")"
assert_out "Veria's rerun after a failed run still leaves CI all passed" "$COUNTS" \
  '{"status":"completed","all_passed":true,"total":1,"passed":1,"failed":0,"pending":0}'
assert_out "Veria's rerun lists only its newest run" '.reviewer_checks' \
  "[{\"name\":\"${VERIA}\",\"state\":\"IN_PROGRESS\"}]"

# ── Veria alone ──────────────────────────────────────────────────────────────

run_status "$(world "${VERIA_RUNNING}")"
assert_out "a running Veria check alone reports no_checks" "$COUNTS" \
  '{"status":"no_checks","all_passed":false,"total":0,"passed":0,"failed":0,"pending":0}'
assert_out "the no_checks shape lists Veria as a reviewer check" '.reviewer_checks' \
  "[{\"name\":\"${VERIA}\",\"state\":\"IN_PROGRESS\"}]"

run_status "$(world "$(check_run "${VERIA}" "" "COMPLETED" "FAILURE")")"
assert_out "a failed Veria check alone reports no_checks" '[.status, .failed]' '["no_checks",0]'

# ── Checks named like Veria that are CI ──────────────────────────────────────

run_status "$(world "${CI_PASS}" "$(check_run "${VERIA}" "CI" "IN_PROGRESS" "")")"
assert_out "an Actions job named like Veria counts as pending CI" "$COUNTS" \
  '{"status":"in_progress","all_passed":false,"total":2,"passed":1,"failed":0,"pending":1}'
assert_out "an Actions job named like Veria is not a reviewer check" '.reviewer_checks' '[]'

run_status "$(world "${CI_PASS}" "$(check_run "${VERIA}" "CI" "COMPLETED" "FAILURE")")"
assert_out "a failed Actions job named like Veria counts as a failure" '[.failed, [.failed_checks[].name]]' \
  "[1,[\"${VERIA}\"]]"

run_status "$(world "${CI_PASS}" "$(status_context "${VERIA}" "PENDING")")"
assert_out "a commit status named like Veria counts as pending CI" "$COUNTS" \
  '{"status":"in_progress","all_passed":false,"total":2,"passed":1,"failed":0,"pending":1}'
assert_out "a commit status named like Veria is not a reviewer check" '.reviewer_checks' '[]'

# ── No Veria ─────────────────────────────────────────────────────────────────

run_status "$(world "${CI_PASS}")"
assert_out "passing CI without Veria reports an empty reviewer_checks list" '[.all_passed, .reviewer_checks]' '[true,[]]'

run_status "$(world)"
assert_out "a PR without checks reports no_checks with an empty reviewer_checks list" '[.status, .reviewer_checks]' '["no_checks",[]]'

print_results
