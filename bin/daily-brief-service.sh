#!/usr/bin/env bash
# daily-brief-service.sh - Manage the daily email brief LaunchAgent.
#
# Usage:
#   daily-brief-service.sh <command>
#
# Commands are provided by lib/launchd-service.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/logging.sh"
source "${SCRIPT_DIR}/lib/launchd-service.sh"

SERVICE_NAME="daily-brief"
WORKER="${SCRIPT_DIR}/daily-brief-run"
SCHEDULE_DESC="daily at 05:30 local time; a run missed while the Mac slept is skipped if it starts between 08:00 and 17:59"

USAGE_DESC="Manage the daily-brief LaunchAgent, which reads Gmail and writes a triage
brief to the Personal vault's life-admin/Daily Brief YYYY-MM-DD.md."
USAGE_EXTRA="Examples:
  $(basename "$0") install   # Install the daily agent (05:30)
  $(basename "$0") run       # Write today's brief now, foreground
  $(basename "$0") logs      # Watch what the agent did"

# The worker saves no transcript, because a resumed session would hold every
# email body without the worker's tool limits.
cmd_resume() {
  log_error "The daily brief saves no session to resume. Read the note, or run '$(basename "$0") logs'."
  exit 1
}

launchd_service_main "$@"
