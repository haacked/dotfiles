#!/usr/bin/env bash
# install-hog.sh - Install the PostHog CLI (hog) at the pinned version.
#
# install.sh runs this on every start of a Linux dev box. It installs no login,
# and it removes a login that the box copied from the box it was cloned from.
# "PostHog access on a dev box" in ai/README.md has the login steps.
#
# Usage: ai/install-hog.sh

set -euo pipefail

HOG_VERSION="1.3.4"
INSTALLER_URL="https://releases.posthog.com/hog/install.sh"
INSTALL_DIR="$HOME/.local/bin"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/hog"

# shellcheck source=bin/lib/logging.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/lib/logging.sh"

# A cloned dev box starts from a copy of the source box's disk, so it holds the
# source box's login. Both boxes then use one grant, so `hog auth logout` here
# would revoke the source box's login too. This removes only the file. A login
# with no recorded workspace id stays, because it can predate this script.
remove_copied_login() {
	local id="${CODER_WORKSPACE_ID:-}" recorded="$CONFIG_DIR/devbox-workspace-id"
	local login="$CONFIG_DIR/credentials.json" login_owner="" copied=""
	[ -n "$id" ] || return 0

	if [ -e "$recorded" ] && ! login_owner=$(tr -d '[:space:]' <"$recorded"); then
		log_error "Could not read $recorded. If this box is a clone, delete $login."
		return 1
	fi
	[ "$login_owner" != "$id" ] || return 0

	# The source box's id stays until the login is gone, so the next start retries
	# a failed deletion. A start that then fails to record this box's id leaves no
	# id, so the next start keeps a login made here.
	if [ -n "$login_owner" ]; then
		[ ! -e "$login" ] || copied=1
		if ! rm -f "$login" || ! rm -f "$recorded"; then
			log_error "Could not delete $login and $recorded, which this box copied from the box it was cloned from. Delete them."
			return 1
		fi
		[ -z "$copied" ] || log_warn "Removed the hog login that was on this box's disk when it was cloned. Log in on this box to use hog here."
	fi
	if ! mkdir -p "$CONFIG_DIR" || ! printf '%s\n' "$id" >"$recorded"; then
		log_error "Could not write $recorded."
		return 1
	fi
}
# A failure here prints its own error and does not stop the install.
remove_copied_login || true

require_timeout

# Runs the check that the release's installer runs. A plain `hog --version`
# passes when hog-worker is missing.
hog_is_installed() {
	local version
	version=$(HOG_CHECK_INSTALL=1 HOG_NO_UPDATE_CHECK=1 HOG_NO_TELEMETRY=1 \
		timeout --kill-after=5 60 "$INSTALL_DIR/hog" --version 2>/dev/null) || return 1
	[ "$version" = "$HOG_VERSION" ]
}

if hog_is_installed; then
	log_success "hog $HOG_VERSION already installed"
	exit 0
fi

installer=$(mktemp)
trap 'rm -f "$installer"' EXIT

if ! curl -fsSL --proto '=https' --connect-timeout 10 --max-time 60 "$INSTALLER_URL" -o "$installer"; then
	log_error "Could not download the hog installer from $INSTALLER_URL."
	exit 1
fi

# The installer sets no total time limit on its downloads. A dev box start waits for this script.
HOG_VERSION="$HOG_VERSION" HOG_INSTALL_DIR="$INSTALL_DIR" timeout --kill-after=5 180 sh "$installer"

if ! hog_is_installed; then
	log_error "The hog installer finished, but $INSTALL_DIR/hog is not a working version $HOG_VERSION."
	exit 1
fi
log_success "Installed hog $HOG_VERSION"
