# claude-worker.sh - Shared plumbing for launchd workers that drive a headless
# claude session and DM the result.
#
# A worker sources this file (after logging.sh), sets its budget knobs, calls
# `claude_worker_init <state-name>`, builds its PROMPT (typically embedding
# $SESSION_ID and a DM step from `slack_dm_instructions`), and finishes with
# `claude_worker_run "<heartbeat label>" "$PROMPT"`.
#
# A headless `claude --print` run has no further turns, so a worker that can't
# deliver its Slack DM cannot "wait and retry later" — it just ends, and the
# wrapper would see exit 0 and report success even though nothing was sent.
# `slack_dm_instructions` tells the worker to print WORKER_DM_FAILED_SENTINEL
# (plus the undelivered body) when it gives up, and `claude_worker_run` greps
# the captured stdout for that marker and exits non-zero so the failure is
# visible in the log instead of masked as success.
#
# Knobs (set before claude_worker_run; all have no defaults here so each
# worker's env-overridable defaults stay next to its config):
#   MAX_BUDGET_USD          --max-budget-usd for the claude run
#   RUN_TIMEOUT_SECONDS     wall-clock timeout for the claude run
#   RUN_KILL_AFTER_SECONDS  SIGKILL delay if claude ignores SIGTERM
#   WORKER_ALLOWED_TOOLS    optional array of permission rules. When set, the
#                           run uses --permission-mode default with exactly
#                           these rules allowed and loads no settings files,
#                           so the broad interactive allowlist in
#                           ~/.claude/settings.json does not apply; any tool
#                           call outside the list is denied (headless runs
#                           have nobody to approve a prompt). Required for
#                           workers that ingest untrusted content (public
#                           GitHub issue/PR text): without it the run uses
#                           bypassPermissions, where injected instructions
#                           can reach Bash and every MCP tool unconfirmed.
#   WORKER_AGENTS           optional array of agent names from ai/agents/,
#                           passed to claude with --agents. An allowlist run
#                           loads no settings files, so it finds no user
#                           agents on its own.
#   WORKER_MODEL            optional model for the run, passed with --model.
#   WORKER_FAILURE_DM_TITLE optional name of the job, such as "Flags Platform
#                           daily ops report". When set, a failed run DMs its
#                           reason through send_failure_dm, so a run that
#                           cannot send its own message still reaches the user.

source "$(dirname "${BASH_SOURCE[0]}")/automation-account.sh"

# Slack DM recipient for digests and drafts: Phil Haack (phil.h@posthog.com).
# Hardcoded so scheduled runs don't burn a slack_search_users round trip on a
# fixed input.
SLACK_DM_USER_ID="${SLACK_DM_USER_ID:-U086UNZDP37}"

# Marker a worker prints (per slack_dm_instructions) when it exhausts Slack send
# retries. claude_worker_run greps the run's stdout for it to detect a delivery
# failure that would otherwise look like success (the run still exits 0). Kept
# distinctive so it never collides with real output.
WORKER_DM_FAILED_SENTINEL="<<<WORKER_DM_DELIVERY_FAILED>>>"

# claude_worker_init <state-name>
# Sets WORKING_DIR (the repo root, auto-detected so the worker runs correctly
# whether invoked from ~/.dotfiles or from a worktree), cds into it, creates
# ~/.local/state/<state-name>, picks the Claude account, and pre-generates
# SESSION_ID so the prompt can embed it in a DM footer. claude_worker_run
# records the session for the service script's `resume` command when claude
# starts, so a worker that stops before then leaves the previous record.
claude_worker_init() {
  require_timeout
  WORKER_STATE_NAME="$1"
  WORKING_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  STATE_DIR="${HOME}/.local/state/${WORKER_STATE_NAME}"
  mkdir -p "$STATE_DIR"
  use_automation_account
  SESSION_ID=$(uuidgen | tr '[:upper:]' '[:lower:]')
  cd "$WORKING_DIR"
  # launchd's login shell does not read .zshrc, which is where ~/.dotfiles/bin
  # joins PATH. Without this, the run's Bash tool cannot find bin/ helpers.
  export PATH="${WORKING_DIR}/bin:${PATH}"
}

# skill_instructions <skill-name>
# Prints ai/skills/<skill-name>/SKILL.md without its frontmatter, for a worker
# to put in its prompt. An allowlist run cannot discover skills. A run that can
# discover them still hides a skill marked disable-model-invocation.
skill_instructions() {
  sed '1,/^---$/d' "${WORKING_DIR}/ai/skills/$1/SKILL.md"
}

# worker_agents_json <agent-name>...
# Prints the `claude --agents` JSON for the named agents in ai/agents/.
worker_agents_json() {
  local name
  local -a files=()
  for name in "$@"; do
    files+=("${WORKING_DIR}/ai/agents/${name}.md")
  done
  python3 "$(dirname "${BASH_SOURCE[0]}")/../../ai/bin/render-claude-agents-json.py" "${files[@]}"
}

# slack_dm_instructions <step-number> <content-description> <footer-intro>
# Emits the standard prompt step for DMing the run's output: send via
# mcp__claude_ai_Slack__slack_send_message to $SLACK_DM_USER_ID, body =
# content + blank line + fenced footer with the resume command. Use the
# claude.ai Slack connector, not the plugin Slack MCP: the connector is the
# transport available in BOTH worker modes. Jobs with an allowlist run with
# `--setting-sources ""` (see claude_worker_run), which doesn't load the plugin
# MCP, so mcp__plugin_slack_slack is absent there; the connector still loads.
slack_dm_instructions() {
  local step="$1" content="$2" footer_intro="$3"
  cat <<EOF
${step}. Send ${content} as a Slack DM using
   mcp__claude_ai_Slack__slack_send_message to Slack user ID
   ${SLACK_DM_USER_ID} (the channel argument is the user ID; Slack opens the
   DM channel automatically). The DM body has three parts, in this order:
   a. ${content}
   b. A blank line
   c. A footer block in a fenced code block, verbatim:

      ${footer_intro}
        cd ${WORKING_DIR}
        $(claude_resume_command "${CLAUDE_CONFIG_DIR-}" "$SESSION_ID")

   If the send fails, retry it inline a few times (up to 4 attempts total).
   Do NOT start a background timer or wait for a completion notification to
   fire a later retry: this is a non-interactive --print run with no further
   turns, so nothing will ever wake you and the run would stall until it is
   killed. Run the retries back to back, then stop.

   If every attempt still fails (e.g. the Slack write path is down), give up
   on delivery and, as the very LAST thing you output, print this marker on a
   line by itself, exactly:

     ${WORKER_DM_FAILED_SENTINEL}

   then print the full DM body you could not send, so it is captured in the
   run log for recovery. Print the marker ONLY when the DM was not delivered;
   never print it after a successful send.
EOF
}

# slack_channel_instructions <step-number> <content-description> <channel-id>
# Emits the standard prompt step for posting the run's output directly to a
# Slack channel: send via mcp__claude_ai_Slack__slack_send_message to
# <channel-id>. Unlike slack_dm_instructions, the body carries no
# resume-session footer — that's internal housekeeping that doesn't belong in
# a message the whole channel sees. Reuses WORKER_DM_FAILED_SENTINEL: the
# marker means "delivery failed," regardless of transport.
slack_channel_instructions() {
  local step="$1" content="$2" channel_id="$3"
  cat <<EOF
${step}. Post ${content} to Slack channel ${channel_id} using
   mcp__claude_ai_Slack__slack_send_message (the channel_id argument is
   ${channel_id}).

   If the send fails, retry it inline a few times (up to 4 attempts total).
   Do NOT start a background timer or wait for a completion notification to
   fire a later retry: this is a non-interactive --print run with no further
   turns, so nothing will ever wake you and the run would stall until it is
   killed. Run the retries back to back, then stop.

   If every attempt still fails (e.g. the Slack write path is down), give up
   on delivery and, as the very LAST thing you output, print this marker on a
   line by itself, exactly:

     ${WORKER_DM_FAILED_SENTINEL}

   then print the full message body you could not send, so it is captured in
   the run log for recovery. Print the marker ONLY when the message was not
   delivered; never print it after a successful send.
EOF
}

# send_failure_dm <text>
# DMs <text> to SLACK_DM_USER_ID through a short claude run that may use only
# ToolSearch and the Slack send tool. It tries the account in CLAUDE_CONFIG_DIR
# first and then the default login, because a usage limit on one account does
# not block the other. Returns non-zero when no attempt delivered the DM.
send_failure_dm() {
  local text="$1" prompt
  prompt=$(cat <<EOF
Send the message between the BEGIN and END lines below as a Slack DM, verbatim,
using mcp__claude_ai_Slack__slack_send_message with channel_id
${SLACK_DM_USER_ID}. Do nothing else. Retry a failed send once. If both
attempts fail, print this marker on a line by itself:
${WORKER_DM_FAILED_SENTINEL}

BEGIN
${text}
END
EOF
)
  # Arguments are env options, such as -u CLAUDE_CONFIG_DIR.
  failure_dm_attempt() {
    local out
    out=$(env "$@" timeout --kill-after=10 300 claude --print \
      --permission-mode default \
      --setting-sources "" \
      --allowedTools ToolSearch mcp__claude_ai_Slack__slack_send_message \
      --model haiku \
      --max-budget-usd 1 \
      --output-format text \
      "$prompt" 2>&1) && [[ "$out" != *"$WORKER_DM_FAILED_SENTINEL"* ]]
  }
  if failure_dm_attempt || { [[ -n "${CLAUDE_CONFIG_DIR-}" ]] && failure_dm_attempt -u CLAUDE_CONFIG_DIR; }; then
    log_info "Sent the failure DM to $SLACK_DM_USER_ID"
    return 0
  fi
  log_error "Could not send the failure DM. Its text is: $text"
  return 1
}

# worker_failed <exit-code> <reason>
# Logs the reason, DMs it when WORKER_FAILURE_DM_TITLE is set, and exits with
# <exit-code>.
worker_failed() {
  log_error "${WORKER_STATE_NAME} failed: $2"
  if [[ -n "${WORKER_FAILURE_DM_TITLE:-}" ]]; then
    send_failure_dm "The ${WORKER_FAILURE_DM_TITLE} run failed. $2
Log: ${STATE_DIR}/launchd.log" || true
  fi
  exit "$1"
}

# claude_worker_run <heartbeat-label> <prompt>
# Runs claude headless with the standard guards and logs the outcome.
# caffeinate -i blocks idle sleep so the timeout measures real wall-clock
# time; timeout --kill-after fires SIGKILL if claude ignores SIGTERM.
claude_worker_run() {
  local heartbeat_label="$1" prompt="$2"

  local -a claude_args
  if [[ -n "${WORKER_ALLOWED_TOOLS[*]+set}" ]]; then
    log_info "Tool allowlist: ${WORKER_ALLOWED_TOOLS[*]}"
    claude_args=(
      --permission-mode default
      --setting-sources ""
      --allowedTools "${WORKER_ALLOWED_TOOLS[@]}"
    )
  else
    claude_args=(--permission-mode bypassPermissions)
  fi

  # This runs before start_heartbeat. A failure after that point would stop the
  # run under set -e and leave the heartbeat subshell running.
  if [[ -n "${WORKER_AGENTS[*]+set}" ]]; then
    log_info "Agents: ${WORKER_AGENTS[*]}"
    local agents_json
    agents_json=$(worker_agents_json "${WORKER_AGENTS[@]}")
    claude_args+=(--agents "$agents_json")
  fi

  if [[ -n "${WORKER_MODEL:-}" ]]; then
    claude_args+=(--model "$WORKER_MODEL")
  fi

  record_last_session "$STATE_DIR" "$SESSION_ID"
  log_info "Invoking claude --print"
  # Capture stdout via tee so we can both stream it to the log and scan it for
  # the DM-failure sentinel; PIPESTATUS[0] gives claude's exit, not tee's.
  local out_file
  out_file="$(mktemp "${TMPDIR:-/tmp}/${WORKER_STATE_NAME}-out.XXXXXX")"
  start_heartbeat 60 "$heartbeat_label"
  set +e
  caffeinate -i timeout --kill-after="$RUN_KILL_AFTER_SECONDS" \
    "$RUN_TIMEOUT_SECONDS" \
    claude --print \
      --session-id "$SESSION_ID" \
      "${claude_args[@]}" \
      --max-budget-usd "$MAX_BUDGET_USD" \
      --output-format text \
      "$prompt" 2>&1 | tee "$out_file"
  local exit_code=${PIPESTATUS[0]}
  set -e
  stop_heartbeat

  local dm_failed=0 last_output
  if grep -qF "$WORKER_DM_FAILED_SENTINEL" "$out_file"; then
    dm_failed=1
  fi
  last_output=$(tail -n 5 "$out_file")
  rm -f "$out_file"

  local reason
  if [[ $exit_code -eq 124 ]]; then
    reason="claude timed out after ${RUN_TIMEOUT_SECONDS}s."
  elif [[ $exit_code -ne 0 ]]; then
    reason="claude exited with status ${exit_code}."
  elif [[ $dm_failed -eq 1 ]]; then
    # The run exited 0, but its Slack message was not delivered. Exit 3 keeps
    # the run from being logged as a success.
    reason="claude could not deliver its Slack message (write path down). The undelivered body is in the log above."
    exit_code=3
  else
    log_success "${WORKER_STATE_NAME} finished (session $SESSION_ID)"
    exit 0
  fi

  worker_failed "$exit_code" "${reason} Its last output:
${last_output}
Resume: $(claude_resume_command "${CLAUDE_CONFIG_DIR-}" "$SESSION_ID")"
}
