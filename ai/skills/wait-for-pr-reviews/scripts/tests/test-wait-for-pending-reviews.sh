#!/usr/bin/env bash
# Tests for how wait-for-pending-reviews.sh blocks between checks: on `sb wait
# --block` under Switchboard, on gh-events outside it or when sb can't reach
# sbd, and on sleep when neither works.
#
# Each case copies the script next to stub check-pending-reviews.sh and
# gh-events scripts. Stub sb, sleep, and jq are the only commands in the bin
# folder that comes first on PATH, so no case reaches a real sbd. The check
# reports a pending reviewer once and nothing after that, so the script waits
# once.
#
# Usage: test-wait-for-pending-reviews.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_SCRIPTS="${SCRIPT_DIR}/.."
JQ="$(command -v jq)"

passes=0
failures=0

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
dir="${work}/case"

stub() {
  printf '#!/bin/bash\n%s\n' "$2" > "$1"
  chmod +x "$1"
}

DEFAULT_PENDING='{"reviewer": "copilot", "signal": "requested_reviewer", "since": null}'

# run_case <sb exit code or "missing"> <gh-events exit code> [SB_SESSION_ID] [sb stdout] [sb seconds]
# Prints the calls the stubs recorded, one per line, then the script's exit code.
# CASE_PENDING sets the one pending entry the first check reports (a requested
# reviewer by default). CASE_RECHECK sets --recheck (5 by default), CASE_INTERVAL
# sets --interval (30 by default), and CASE_TIMEOUT sets --timeout (1800 by default).
# A non-empty CASE_SECOND_CHECK_FAILS makes the second check fail. The third check reports nothing.
run_case() {
  local sb_status="$1" events_status="$2" session="${3:-}" sb_out="${4:-}" sb_seconds="${5:-0}"
  local pending="${CASE_PENDING:-$DEFAULT_PENDING}"
  local recheck="${CASE_RECHECK:-5}"
  rm -rf "$dir"
  mkdir -p "$dir/lib" "$dir/bin"
  cp "${SKILL_SCRIPTS}/wait-for-pending-reviews.sh" "$dir/"
  cp "${SKILL_SCRIPTS}/lib/logging.sh" "$dir/lib/"
  stub "$dir/check-pending-reviews.sh" "
echo check >> '$dir/checks'
case \$(wc -l < '$dir/checks' | tr -d ' ') in
  1) cat '$dir/pending.json' ;;
  2) [[ -z '${CASE_SECOND_CHECK_FAILS:-}' ]] || exit 1; echo '{\"pending\": [], \"warnings\": []}' ;;
  *) echo '{\"pending\": [], \"warnings\": []}' ;;
esac"
  printf '{"pending": [%s], "warnings": []}\n' "$pending" > "$dir/pending.json"
  stub "$dir/gh-events" "echo \"gh-events \$*\" >> '$dir/calls'; exit $events_status"
  stub "$dir/bin/sleep" "echo \"sleep \$*\" >> '$dir/calls'"
  if [[ "$sb_status" != missing ]]; then
    printf '%s' "$sb_out" > "$dir/sb-out"
    stub "$dir/bin/sb" "echo \"sb \$*\" >> '$dir/calls'; /bin/sleep $sb_seconds; cat '$dir/sb-out'; exit $sb_status"
  fi
  ln -s "$JQ" "$dir/bin/jq"
  touch "$dir/calls"
  local status=0
  SB_SESSION_ID="$session" PATH="$dir/bin:/usr/bin:/bin" \
    bash "$dir/wait-for-pending-reviews.sh" owner/repo 7 --interval "${CASE_INTERVAL:-30}" --recheck "$recheck" --timeout "${CASE_TIMEOUT:-1800}" > /dev/null 2>&1 || status=$?
  cut -d' ' -f1-3 "$dir/calls"
  echo "exit $status"
}

# expect <description> <expected calls> <actual calls>
expect() {
  if [[ "$3" == "$2" ]]; then
    passes=$((passes + 1))
  else
    failures=$((failures + 1))
    printf 'FAIL: %s\n  expected: %q\n  actual:   %q\n' "$1" "$2" "$3"
  fi
}

# expect_args <command> <argument>...
# Checks that the last case's call to <command> passed each argument.
expect_args() {
  local call want
  call=$(grep "^$1 " "$dir/calls" || true)
  shift
  for want in "$@"; do
    if [[ "$call" == *"$want"* ]]; then
      passes=$((passes + 1))
    else
      failures=$((failures + 1))
      echo "FAIL: call lacks ${want}: ${call}"
    fi
  done
}

sb_call='sb wait --block'
events_call='gh-events wait owner/repo#7'
# The case's --recheck of 5 is shorter than its --interval of 30, so the fallback sleeps for 5.
sleep_call='sleep 5'
nl=$'\n'

expect "outside Switchboard, the script waits on gh-events" \
  "$events_call${nl}exit 0" "$(run_case 0 0)"
expect "outside Switchboard, a failed gh-events wait sleeps" \
  "$events_call${nl}$sleep_call${nl}exit 0" "$(run_case 0 1)"
expect "under Switchboard, a resolved sb wait skips gh-events" \
  "$sb_call${nl}exit 0" "$(run_case 0 0 s1 '{"data":{"outcome":"copilot reviewed"}}')"
expect_args sb '--kind bot-review' '--target owner/repo#7' '--timeout 5' "--since $(date -u +%Y-%m-%dT)"
expect "under Switchboard, an sb timeout skips gh-events" \
  "$sb_call${nl}exit 0" "$(run_case 2 0 s1)"
expect "when sb can't reach sbd, the script waits on gh-events" \
  "$sb_call${nl}$events_call${nl}exit 0" "$(run_case 3 0 s1)"
expect_args gh-events '--kind review_submitted,merged,closed' '--timeout 5' "--since $(date -u +%Y-%m-%dT)"
expect "when sb can't reach sbd and gh-events fails, the script sleeps" \
  "$sb_call${nl}$events_call${nl}$sleep_call${nl}exit 0" "$(run_case 3 1 s1)"
expect "when sbd refuses or clears the wait, the script sleeps instead of calling gh-events" \
  "$sb_call${nl}$sleep_call${nl}exit 0" "$(run_case 1 0 s1)"
# expect_sleep <description> <allowed sleep call>...
# Checks that the last case slept once, for one of the allowed durations.
# SECONDS counts whole seconds, so a tick during a case can shorten the sleep by one.
expect_sleep() {
  local description="$1" slept want
  slept=$(grep '^sleep ' "$dir/calls" || true)
  shift
  for want in "$@"; do
    if [[ "$slept" == "$want" ]]; then
      passes=$((passes + 1))
      return
    fi
  done
  failures=$((failures + 1))
  echo "FAIL: ${description}, got: ${slept}"
}

run_case 0 0 s1 '{"data":{"outcome":"the PR merged first"}}' > /dev/null
expect_sleep "a wait that resolved because the PR merged sleeps until the next recheck" 'sleep 5' 'sleep 4'
# The stub sb blocks for 2 of the 5 recheck seconds.
run_case 0 0 s1 '{"data":{"outcome":"the PR closed first"}}' 2 > /dev/null
expect_sleep "a closed PR after a 2 s wait sleeps only the rest of the 5 s recheck" 'sleep 3' 'sleep 2'
expect "without sb on PATH, SB_SESSION_ID alone sends the script to gh-events" \
  "$events_call${nl}exit 0" "$(run_case missing 0 s1)"

# A clean Veria run submits no review, so no event wakes the wait. While a check_run
# entry is pending, each block lasts at most 60 seconds, however long --recheck is.
VERIA_PENDING='{"reviewer": "veria-ai[bot]", "signal": "check_run", "since": "2026-08-12T10:00:10Z"}'

CASE_PENDING="$VERIA_PENDING" CASE_RECHECK=300 run_case 2 0 s1 > /dev/null
expect_args sb '--timeout 60 '
CASE_PENDING="$VERIA_PENDING" CASE_RECHECK=300 run_case missing 0 > /dev/null
expect_args gh-events '--timeout 60'
CASE_PENDING="$VERIA_PENDING, $DEFAULT_PENDING" CASE_RECHECK=300 run_case 2 0 s1 > /dev/null
expect_args sb '--timeout 60 '
CASE_PENDING="$DEFAULT_PENDING" CASE_RECHECK=300 run_case 2 0 s1 > /dev/null
expect_args sb '--timeout 300 '
CASE_PENDING="$DEFAULT_PENDING" CASE_RECHECK=300 run_case missing 0 > /dev/null
expect_args gh-events '--timeout 300'
CASE_PENDING="$VERIA_PENDING" CASE_RECHECK=5 run_case 2 0 s1 > /dev/null
expect_args sb '--timeout 5 '

CASE_PENDING="$VERIA_PENDING" CASE_RECHECK=300 CASE_INTERVAL=240 run_case missing 1 > /dev/null
expect_sleep "with Veria pending, the fallback sleep lasts at most 60 s, however long --interval is" 'sleep 60' 'sleep 59'
CASE_RECHECK=300 CASE_INTERVAL=240 CASE_TIMEOUT=90 run_case missing 1 > /dev/null
expect_sleep "the fallback sleep ends at the timeout when --interval is longer" 'sleep 90' 'sleep 89'
CASE_RECHECK=300 CASE_INTERVAL=30 run_case missing 1 > /dev/null
expect_sleep "the fallback sleep lasts --interval when that is shorter than the recheck" 'sleep 30'

expect "after a failed check with Veria pending, the retry sleep lasts at most 60 s, however long --interval is" \
  "$events_call${nl}sleep 60${nl}sleep 60${nl}exit 0" \
  "$(CASE_PENDING="$VERIA_PENDING" CASE_RECHECK=300 CASE_INTERVAL=240 CASE_SECOND_CHECK_FAILS=1 run_case missing 1)"
expect "after a failed check, the retry sleep lasts --interval when that is shorter than the recheck" \
  "$events_call${nl}sleep 30${nl}sleep 30${nl}exit 0" \
  "$(CASE_RECHECK=300 CASE_INTERVAL=30 CASE_SECOND_CHECK_FAILS=1 run_case missing 1)"
expect "an --interval with a leading zero is a decimal number of seconds" \
  "$events_call${nl}sleep 08${nl}exit 0" "$(CASE_RECHECK=300 CASE_INTERVAL=08 run_case missing 1)"
expect "an --interval of a fraction of a second sleeps for it" \
  "$events_call${nl}sleep 0.5${nl}sleep 0.5${nl}exit 0" \
  "$(CASE_RECHECK=300 CASE_INTERVAL=0.5 CASE_SECOND_CHECK_FAILS=1 run_case missing 1)"
CASE_RECHECK=60 CASE_INTERVAL=120s CASE_TIMEOUT=30 run_case missing 1 > /dev/null
expect_sleep "an --interval with a seconds suffix still ends at the timeout" 'sleep 30' 'sleep 29'
CASE_RECHECK=300 CASE_INTERVAL=20s run_case missing 1 > /dev/null
expect_sleep "an --interval with a seconds suffix sleeps for that many seconds" 'sleep 20'
for interval in 2m 1h abc 1e3 s; do
  expect "an --interval of '$interval' is refused before any check" \
    "exit 1" "$(CASE_INTERVAL="$interval" run_case missing 1; cat "$dir/checks" 2> /dev/null)"
done

echo "$passes passed, $failures failed"
[[ $failures -eq 0 ]]
