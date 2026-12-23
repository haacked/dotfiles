#!/usr/bin/env bash
# Tests for ai/bin/log-permission-prompt.sh, the PermissionRequest hook.
#
# Its stdout and exit status can decide a permission request, so every case
# checks that it prints nothing and exits 0.
#
# Usage: test-log-permission-prompt.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="${SCRIPT_DIR}/../bin/log-permission-prompt.sh"
# shellcheck source=bin/lib/test-helpers.sh
source "${SCRIPT_DIR}/../../bin/lib/test-helpers.sh"
TEST_ROOT=$(mktemp -d) || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT

export HOME="${TEST_ROOT}/home"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
unset PERMISSION_PROMPT_LOG CLAUDE_CONFIG_DIR CLAUDE_CODE_SESSION_ATTENDED
LOG="${HOME}/.local/state/permission-prompts/prompts.jsonl"
REPO="${TEST_ROOT}/repo"
mkdir -p "$HOME" "$REPO/tools"
git init -q "$REPO"
git -C "$REPO" remote add origin git@github.com:example-org/example-repo.git
printf '#!/bin/sh\n' > "$REPO/tools/deploy"
chmod +x "$REPO/tools/deploy"

# Runs the hook on stdin with a fresh log. Any arguments are environment assignments.
run_hook() { # case [VAR=value ...]
    local name="$1" out status
    shift
    rm -f "$LOG"
    out=$(env "$@" "$HOOK" 2>&1)
    status=$?
    check_eq "$name: prints nothing" "$out" ""
    check_eq "$name: exits 0" "$status" "0"
}
request() { # tool command [cwd]
    jq -n --arg tool "$1" --arg command "$2" --arg cwd "${3-$REPO}" \
        '{hook_event_name: "PermissionRequest", session_id: "s-1", permission_mode: "auto",
          tool_name: $tool, tool_input: {command: $command, content: "file-content"}, cwd: $cwd}'
}
field() { jq -r ".$1 // \"none\"" "$LOG" 2> /dev/null; }
lines() { if [ -f "$LOG" ]; then grep -c '' "$LOG"; else echo 0; fi; }

run_hook "Bash" CLAUDE_CONFIG_DIR="$HOME/.claude-example/" < <(request Bash "git push --token=hunter2")
check_eq "Bash: one record" "$(lines)" "1"
check_eq "Bash: the record holds these fields only" "$(jq -c 'del(.ts)' "$LOG")" \
    '{"repo":"example-org/example-repo","session":"s-1","account":".claude-example","mode":"auto","tool":"Bash","program":"git"}'
check_eq "Bash: ts is a UTC time" "$(jq '.ts | fromdate > 0' "$LOG")" "true"
check_eq "Bash: only the user can read the log" "$(ls -l "$LOG" | cut -c1-10)" "-rw-------"

run_hook "Write" < <(request Write "")
check_eq "Write: records the tool" "$(field tool)" "Write"
check_eq "Write: has no program" "$(field program)" "none"
check_eq "Write: the account defaults to .claude" "$(field account)" ".claude"
check_eq "Write: no file content" "$(grep -c file-content "$LOG")" "0"

while IFS='|' read -r command program; do
    run_hook "command '$command'" < <(request Bash "$(printf '%b' "$command")")
    check_eq "command '$command': one record" "$(lines)" "1"
    check_eq "command '$command': program" "$(field program)" "$program"
    check_eq "command '$command': no secret" "$(grep -c hunter2 "$LOG")" "0"
done <<'CASES'
  git status|git
ls|ls
ls;echo hunter2|ls
cd hunter2 && git push|git
cd hunter2; cd x && git push|git
cd hunter2\ngit push|git
cd hunter2 \n\ncd x\n  git push|git
cd hunter2|cd
cd hunter2 && TOKEN=hunter2 git push|cd
cd "a hunter2" && git push|cd
cat <<EOF\nhunter2\nEOF|cat
tools/deploy hunter2|deploy
tools/hunter2|none
hunter2|none
for i in hunter2; do ls; done|none
derive_org_repo hunter2|none
TOKEN=hunter2 git push|none
TOKEN="a hunter2" git push|none
"hunter2 x" y|none
$(echo hunter2)|none
|none
CASES

run_hook "no repo" < <(request Bash "git status" "$HOME")
check_eq "no repo: still records" "$(lines)/$(jq -r .repo "$LOG")" "1/"
run_hook "missing cwd" < <(request Bash "git status" "$TEST_ROOT/gone")
check_eq "missing cwd: still records" "$(lines)" "1"

run_hook "question prompt" < <(request AskUserQuestion "")
check_eq "question prompt: no record" "$(lines)" "0"
run_hook "print mode" CLAUDE_CODE_SESSION_ATTENDED=0 < <(request Bash "git push")
check_eq "print mode: no record" "$(lines)" "0"
run_hook "another event" < <(request Bash "git push" | jq '.hook_event_name = "PreToolUse"')
check_eq "another event: no record" "$(lines)" "0"
run_hook "malformed input" < <(echo '{"tool_name": "Bash", hunter2')
check_eq "malformed input: no record" "$(lines)" "0"
run_hook "empty input" < /dev/null
check_eq "empty input: no record" "$(lines)" "0"
run_hook "unwritable log" PERMISSION_PROMPT_LOG=/dev/null/x/prompts.jsonl < <(request Bash "git push")
run_hook "log path is a folder" PERMISSION_PROMPT_LOG="$HOME" < <(request Bash "git push")
mkdir "$TEST_ROOT/no-jq"
ln -s "$(command -v bash)" "$TEST_ROOT/no-jq/bash"
run_hook "no jq" PATH="$TEST_ROOT/no-jq" < <(request Bash "git push")

print_results
