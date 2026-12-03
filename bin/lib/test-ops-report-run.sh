#!/bin/bash
# Tests for bin/ops-report-run: the resume command in its DM footer, the session
# record it leaves for `ops-report-service.sh resume`, and the DM it sends when
# the report cannot run.
#
# Usage: test-ops-report-run.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="$SCRIPT_DIR/../ops-report-run"

# shellcheck source=bin/lib/test-helpers.sh
source "$SCRIPT_DIR/test-helpers.sh"

TESTTMP=$(mktemp -d)
trap 'rm -rf "$TESTTMP"' EXIT

STUB_BIN="$TESTTMP/stubs"
CALLS_DIR="$TESTTMP/calls"
EXIT_CODES="$TESTTMP/exit-codes"
RUN_LOG="$TESTTMP/run.log"
SESSION="00000000-0000-4000-8000-000000000000"
DM_USER="U086UNZDP37"
CHANNEL="C07Q2U4BH4L"
mkdir -p "$STUB_BIN"

write_passthrough_shims "$STUB_BIN"
# Each claude call saves its prompt (the last argument) and its
# CLAUDE_CONFIG_DIR as calls/<n>.prompt and calls/<n>.config. Line n of
# exit-codes sets the exit status of call n. A missing line means 0.
cat >"$STUB_BIN/claude" <<'STUB'
#!/bin/bash
n=$(( $(find "$CALLS_DIR" -name '*.prompt' | wc -l) + 1 ))
printf '%s' "${@: -1}" >"$CALLS_DIR/$n.prompt"
printf '%s' "${CLAUDE_CONFIG_DIR-<unset>}" >"$CALLS_DIR/$n.config"
code=$(sed -n "${n}p" "$EXIT_CODES" 2>/dev/null)
if [[ "${code:-0}" -ne 0 ]]; then
    echo "You've hit your individual spend limit"
fi
exit "${code:-0}"
STUB
# The curl stub exits with CURL_EXIT, so a test can make Grafana unreachable.
cat >"$STUB_BIN/curl" <<'STUB'
#!/bin/bash
exit "${CURL_EXIT:-0}"
STUB
cat >"$STUB_BIN/uuidgen" <<STUB
#!/bin/bash
echo $SESSION
STUB
chmod +x "$STUB_BIN/claude" "$STUB_BIN/curl" "$STUB_BIN/uuidgen"

# Runs the daily report under a fake HOME. Each argument after the home is the
# exit status of one claude call, in call order. jq stays on PATH, because
# without it the automation directory reads as signed out.
run_report() { # home [exit-code...]
    local home="$1"
    shift
    rm -rf "$CALLS_DIR"
    mkdir -p "$CALLS_DIR"
    printf '%s\n' "$@" >"$EXIT_CODES"
    RUN_STATUS=0
    (
        unset CLAUDE_CONFIG_DIR
        export CALLS_DIR EXIT_CODES CURL_EXIT="${CURL_EXIT:-0}"
        HOME="$home" PATH="$STUB_BIN:$PATH" "$RUNNER" day
    ) >"$RUN_LOG" 2>&1 || RUN_STATUS=$?
}

call_count() {
    find "$CALLS_DIR" -name '*.prompt' | wc -l | tr -d ' '
}

call_config() { # call-number
    cat "$CALLS_DIR/$1.config"
}

prompt_has_line() { # expected-line [call-number]
    sed 's/^ *//' "$CALLS_DIR/${2:-1}.prompt" 2>/dev/null | grep -qxF "$1"
}

prompt_contains() { # text [call-number]
    grep -qF "$1" "$CALLS_DIR/${2:-1}.prompt" 2>/dev/null
}

recorded_config_dir() { # home
    cat "$1/.local/state/ops-report-daily/last-session-config-dir" 2>/dev/null || echo missing
}

automation_home="$TESTTMP/automation-home"
mkdir -p "$automation_home/.claude-automation"
printf '%s\n' '{"oauthAccount": {"emailAddress": "bot@example.com", "organizationName": "Example Org"}}' \
    >"$automation_home/.claude-automation/.claude.json"

# ── Test: a run under the automation account names it in the footer ───────

run_report "$automation_home"

assert "An automation run exits 0" test "$RUN_STATUS" -eq 0
assert "An automation run's DM footer resumes under the automation account" \
    prompt_has_line "CLAUDE_CONFIG_DIR=$automation_home/.claude-automation claude --resume $SESSION"
assert "An automation run records the automation account's config directory" \
    test "$(recorded_config_dir "$automation_home")" = "$automation_home/.claude-automation"
assert "A successful run calls claude once and sends no failure DM" \
    test "$(call_count)" -eq 1

# ── Test: the report prompt DMs instead of posting when no service ran ────

assert "The report prompt DMs the user ID" prompt_contains "$DM_USER"
assert_not "The report prompt does not look the user up" prompt_contains "slack_search_users"
assert "The report prompt skips the channel post when no service produced a report" \
    prompt_has_line "produced no report for any service, skip this step and post nothing to the"
assert "The report prompt treats a report with no data as not produced" \
    prompt_contains "has NO DATA for every metric in both regions"

# ── Test: a run on the default login uses a plain resume command ──────────

default_home="$TESTTMP/default-home"
mkdir -p "$default_home"

run_report "$default_home"

assert "A default-login run exits 0" test "$RUN_STATUS" -eq 0
assert "A default-login run's DM footer uses a plain claude --resume" \
    prompt_has_line "claude --resume $SESSION"
assert "A default-login run records an empty config directory" \
    test "$(recorded_config_dir "$default_home")" = ""

# ── Test: a failed run DMs the reason and posts nothing to the channel ────

run_report "$automation_home" 1

assert "A failed run exits with the report run's status" test "$RUN_STATUS" -eq 1
assert "A failed run makes one more claude call for the DM" test "$(call_count)" -eq 2
assert "The failure DM goes to the user ID" prompt_contains "$DM_USER" 2
assert "The failure DM carries the report run's last output" \
    prompt_contains "You've hit your individual spend limit" 2
assert_not "The failure DM call does not post to the team channel" \
    prompt_contains "$CHANNEL" 2
assert "The failure DM first tries the automation account" \
    test "$(call_config 2)" = "$automation_home/.claude-automation"

# ── Test: a failure DM that the automation account cannot send retries ────

run_report "$automation_home" 1 1

assert "A failed failure DM retries once more" test "$(call_count)" -eq 3
assert "The retry uses the default login" test "$(call_config 3)" = "<unset>"

# ── Test: a default-login run does not retry its failure DM on itself ─────

run_report "$default_home" 1 1

assert "A default-login failure DM is tried once" test "$(call_count)" -eq 2

# ── Test: an unreachable Grafana stops the run before claude ──────────────

CURL_EXIT=6 run_report "$automation_home"

assert_not "An unreachable Grafana fails the run" test "$RUN_STATUS" -eq 0
assert "An unreachable Grafana sends only the failure DM" test "$(call_count)" -eq 1
assert "The failure DM says Tailscale is probably down" prompt_contains "Tailscale" 1

# ── Test: a service with no services.md entry stops the run before claude ─

repo="$TESTTMP/repo"
mkdir -p "$repo/bin" "$repo/ai/skills/ops-report/references"
cp "$RUNNER" "$repo/bin/ops-report-run"
ln -s "$SCRIPT_DIR" "$repo/bin/lib"
printf '%s\n' '## flag-definitions' '' '## feature-flags (also feature-flags-rust)' \
    >"$repo/ai/skills/ops-report/references/services.md"
rm -f "$automation_home/.local/state/ops-report-daily/last-session-id"
RUNNER="$repo/bin/ops-report-run" run_report "$automation_home"

assert_not "An unregistered service fails the run" test "$RUN_STATUS" -eq 0
assert "An unregistered service sends only the failure DM" test "$(call_count)" -eq 1
assert "An unregistered service records no session to resume" \
    test ! -e "$automation_home/.local/state/ops-report-daily/last-session-id"
assert "The failure DM names the unregistered service" prompt_contains "feature-flags-rust" 1
assert_not "The failure DM does not name a registered service as missing" \
    prompt_contains "flag-definitions," 1

print_results
