#!/usr/bin/env bash
# posthog-dev-cleanup-service.sh - Manage the posthog-dev-cleanup LaunchAgent.
#
# Usage:
#   posthog-dev-cleanup-service.sh <command>
#
# Commands are provided by lib/launchd-service.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/logging.sh"
source "${SCRIPT_DIR}/lib/launchd-service.sh"

SERVICE_NAME="posthog-dev-cleanup"
WORKER="${SCRIPT_DIR}/posthog-dev-cleanup"
SCHEDULE_DESC="daily at 19:30 and 04:30 local time; a run missed while the Mac slept is skipped if it starts between 07:30 and 17:59"

USAGE_DESC="Manage the posthog-dev-cleanup LaunchAgent, which drops local PostHog test
databases unused for 3 days and terminates Mutagen syncs whose worktree is gone."
USAGE_EXTRA="Examples:
  $(basename "$0") install         # Install the agent (19:30 and 04:30)
  $(basename "$0") run --dry-run   # Show what a run would remove
  $(basename "$0") logs            # Watch what the agent did"

cmd_resume() {
  log_error "This job runs no Claude session. Run '$(basename "$0") logs' to see what it did."
  exit 1
}

launchd_service_main "$@"
