#!/usr/bin/env bash
# git-sign-agent-service.sh - Manage the git-sign-agent LaunchAgent
#
# Usage:
#   git-sign-agent-service.sh [install|uninstall|start|stop|status|logs|run]
#
# Commands are provided by lib/launchd-service.sh. The agent runs
# `git-sign-agent` continuously, and launchd restarts it when it exits.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/logging.sh"
source "${SCRIPT_DIR}/lib/launchd-service.sh"

SERVICE_NAME="git-sign-agent"
# shellcheck disable=SC2034  # launchd-service.sh reads these
{
  WORKER="${SCRIPT_DIR}/git-sign-agent"
  SCHEDULE_DESC="continuously, restarted by launchd when it exits"
  USAGE_DESC="Manage the ${SERVICE_NAME} LaunchAgent, the SSH agent that signs git commits made on
Coder devboxes with this Mac's Secure Enclave key."
}

launchd_service_main "$@"
