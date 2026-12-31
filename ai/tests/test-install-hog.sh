#!/usr/bin/env bash
# Tests for ai/install-hog.sh.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
# shellcheck source=bin/lib/test-helpers.sh
source "$REPO_ROOT/bin/lib/test-helpers.sh"

INSTALL_HOG="${INSTALL_HOG:-$REPO_ROOT/ai/install-hog.sh}"
PINNED=$(sed -n 's/^HOG_VERSION="\([0-9.]*\)"$/\1/p' "$INSTALL_HOG")

TEST_ROOT=$(mktemp -d) || exit 1
trap 'rm -rf "$TEST_ROOT"' EXIT

stub() { # path, body on stdin
	mkdir -p "$(dirname "$1")"
	{
		echo '#!/bin/bash'
		cat
	} >"$1"
	chmod +x "$1"
}

# A curl that writes an installer to the -o path. The installer writes a hog
# that answers only --version. It prints STUB_VERSION, or the requested version
# when that is unset.
#
# STALLS names a command that never returns and ignores SIGTERM: sh for the
# installer, hog for the version check. GNU timeout ends such a command only
# with a positive duration and a positive --kill-after, so the timeout stub
# exits 124 for it only then. A stalled command that runs anyway writes
# $BOX/unbounded.
#
# MKTEMP_FAILS makes mktemp fail, as it does on a full disk. RM_LOCKS names a
# directory that rm makes read-only after it deletes the recorded id, so a later
# write there fails. RM_KEEPS_LOGIN makes rm delete everything but the login and
# fail.
new_box() { # name
	BOX="$TEST_ROOT/$1"
	mkdir -p "$BOX/home" "$BOX/bin"
	stub "$BOX/bin/curl" <<'STUB'
echo called >>"$BOX/curl-calls"
[ -z "${CURL_FAILS:-}" ] || exit 22
while [ "$1" != "-o" ]; do shift; done
cat >"$2" <<'INSTALLER'
[ "${STALLS:-}" != sh ] || echo ran >>"$BOX/unbounded"
mkdir -p "$HOG_INSTALL_DIR"
printf '#!/bin/bash\n[ "$1" = --version ] && echo %s\n' "${STUB_VERSION:-$HOG_VERSION}" >"$HOG_INSTALL_DIR/hog"
chmod +x "$HOG_INSTALL_DIR/hog"
INSTALLER
STUB
	stub "$BOX/bin/timeout" <<'STUB'
kill_after=0
while [[ "$1" == -* ]]; do
	[[ "$1" != --kill-after=* ]] || kill_after=${1#--kill-after=}
	shift
done
limit=$1
shift
if [ "$(basename "$1")" = "${STALLS:-}" ] && [ "$kill_after" -gt 0 ] && [ "$limit" -gt 0 ]; then
	exit 124
fi
exec "$@"
STUB
	stub "$BOX/bin/mktemp" <<'STUB'
[ -z "${MKTEMP_FAILS:-}" ] || exit 1
exec /usr/bin/mktemp "$@"
STUB
	stub "$BOX/bin/rm" <<'STUB'
rc=0
flags=()
for arg in "$@"; do
	if [[ "$arg" == -* ]]; then
		flags+=("$arg")
	elif [ -n "${RM_KEEPS_LOGIN:-}" ] && [[ "$arg" == */credentials.json ]]; then
		rc=1
	else
		/bin/rm ${flags[@]+"${flags[@]}"} "$arg" </dev/null || rc=1
	fi
	[[ -z "${RM_LOCKS:-}" || "$arg" != */devbox-workspace-id ]] || chmod 555 "$RM_LOCKS"
done
exit $rc
STUB
}
run_install() { # [VAR=value...]
	env -u CODER_WORKSPACE_ID -u XDG_CONFIG_HOME HOME="$BOX/home" BOX="$BOX" PATH="$BOX/bin:/usr/bin:/bin" \
		"$@" "$INSTALL_HOG" >"$BOX/out" 2>&1
}

# Prints the exit code, the number of downloads, whether the hog on the box
# passes the release's install check, and whether a stalled command ran with
# nothing to end it.
install_outcome() { # exit code
	local hog=missing unbounded=no
	[ ! -e "$BOX/unbounded" ] || unbounded=yes
	if [ -e "$BOX/home/.local/bin/hog" ]; then
		hog=bad
		[ "$(env HOG_CHECK_INSTALL=1 BOX="$BOX" "$BOX/home/.local/bin/hog" --version 2>/dev/null)" != "$PINNED" ] || hog=ok
	fi
	echo "exit=$1 downloads=$(cat "$BOX/curl-calls" 2>/dev/null | wc -l | tr -d ' ') hog=$hog unbounded=$unbounded"
}

install_row() { # name, expected outcome, body of the hog on the box or '', [VAR=value...]
	local name=$1 expected=$2 body=$3 rc=0
	shift 3
	new_box "$name"
	[ -z "$body" ] || stub "$BOX/home/.local/bin/hog" <<<"$body"
	run_install "$@" || rc=$?
	check_eq "$name" "$(install_outcome "$rc")" "$expected"
}

installed="exit=0 downloads=1 hog=ok unbounded=no"
# shellcheck disable=SC2016  # The hog stubs expand these when they run.
{
	install_row "a box without hog installs it" "$installed" ''
	install_row "the pinned version downloads nothing" "exit=0 downloads=0 hog=ok unbounded=no" "echo $PINNED"
	install_row "another version is replaced" "$installed" 'echo 0.0.1'
	install_row "a prerelease of the pinned version is replaced" "$installed" "echo $PINNED-rc.1"
	install_row "a hog that prints the pinned version and fails is replaced" "$installed" "echo $PINNED; exit 1"
	install_row "a hog without hog-worker is replaced" "$installed" \
		'[ -z "${HOG_CHECK_INSTALL:-}" ] || [ -x "$(dirname "$0")/hog-worker" ] || exit 1; echo '"$PINNED"
	install_row "a hog that cannot run is replaced" "$installed" 'exit 1'
	install_row "a version check that never returns fails the install" "exit=1 downloads=1 hog=ok unbounded=no" \
		'echo ran >>"$BOX/unbounded"; echo '"$PINNED" STALLS=hog
	install_row "a failed download fails" "exit=1 downloads=1 hog=missing unbounded=no" '' CURL_FAILS=1
	install_row "an installer that never returns fails at the time limit" "exit=124 downloads=1 hog=missing unbounded=no" '' STALLS=sh
	install_row "an installer that leaves another version fails" "exit=1 downloads=1 hog=bad unbounded=no" '' STUB_VERSION=0.0.1
}

# Prints the exit code, whether the login file is there, the recorded workspace
# id, whether the script said that it removed a login, and whether it ran
# `hog auth`, which could revoke the login.
login_outcome() { # exit code, config directory
	local login=gone warned=no revoked=no
	[ ! -e "$2/credentials.json" ] || login=kept
	! grep -q 'Removed the hog login' "$BOX/out" || warned=yes
	! grep -q auth "$BOX/hog-calls" 2>/dev/null || revoked=yes
	echo "exit=$1 login=$login recorded=$(cat "$2/devbox-workspace-id" 2>/dev/null) warned=$warned revoked=$revoked"
}

login_row() { # name, expected outcome, workspace id or '', recorded id or none, login yes|no, [VAR=value...]
	local name=$1 expected=$2 id=$3 recorded=$4 login=$5 rc=0 config
	shift 5
	new_box "$name"
	config="$BOX/home/.config/hog"
	[[ " $* " != *" XDG_CONFIG_HOME="* ]] || config="$BOX/xdg/hog"
	mkdir -p "$config"
	[ "$recorded" = none ] || printf '%s\n' "$recorded" >"$config/devbox-workspace-id"
	[ "$login" = no ] || echo login >"$config/credentials.json"
	# shellcheck disable=SC2016  # The hog stub expands these when it runs.
	[[ " $* " == *" CURL_FAILS="* ]] ||
		stub "$BOX/home/.local/bin/hog" <<<'echo "$*" >>"$BOX/hog-calls"; echo '"$PINNED"
	run_install ${id:+CODER_WORKSPACE_ID="$id"} "$@" || rc=$?
	check_eq "$name" "$(login_outcome "$rc" "$config")" "$expected"
}

login_row "outside a dev box a login stays" "exit=0 login=kept recorded=other warned=no revoked=no" '' other yes
login_row "a login with no recorded id stays" "exit=0 login=kept recorded=this warned=no revoked=no" this none yes
login_row "a login with an empty recorded id stays" "exit=0 login=kept recorded=this warned=no revoked=no" this '' yes
login_row "a login made on this box stays" "exit=0 login=kept recorded=this warned=no revoked=no" this this yes
login_row "a login copied from another box is removed" "exit=0 login=gone recorded=this warned=yes revoked=no" this other yes
login_row "a clone without a login records its id" "exit=0 login=gone recorded=this warned=no revoked=no" this other no
login_row "a copied login is removed when the download fails" "exit=1 login=gone recorded=this warned=yes revoked=no" this other yes CURL_FAILS=1
login_row "a copied login under XDG_CONFIG_HOME is removed" "exit=0 login=gone recorded=this warned=yes revoked=no" this other yes \
	XDG_CONFIG_HOME="$TEST_ROOT/a copied login under XDG_CONFIG_HOME is removed/xdg"
login_row "a copied login is removed when no temporary file can be created" "exit=0 login=gone recorded=this warned=yes revoked=no" this other yes MKTEMP_FAILS=1

name="a copied login that cannot be deleted keeps its id"
config="$TEST_ROOT/$name/home/.config/hog"
login_row "$name" "exit=0 login=kept recorded=other warned=no revoked=no" this other yes RM_KEEPS_LOGIN=1
rc=0
run_install CODER_WORKSPACE_ID=this || rc=$?
check_eq "the next start deletes it" "$(login_outcome "$rc" "$config")" "exit=0 login=gone recorded=this warned=yes revoked=no"

# A login that this script cannot handle safely. Each case ends with hog
# installed and an error that names the login file.
restricted_row() { # name, expected login and recorded id, mode of the config directory, mode of the id file
	local name=$1 expected=$2 rc=0 config
	new_box "$name"
	config="$BOX/home/.config/hog"
	mkdir -p "$config"
	echo other >"$config/devbox-workspace-id"
	echo login >"$config/credentials.json"
	chmod "$4" "$config/devbox-workspace-id"
	chmod "$3" "$config"
	run_install CODER_WORKSPACE_ID=this || rc=$?
	chmod 755 "$config"
	chmod 644 "$config/devbox-workspace-id"
	check_eq "$name" "$(login_outcome "$rc" "$config") $(install_outcome "$rc")" \
		"exit=0 $expected revoked=no exit=0 downloads=1 hog=ok unbounded=no"
}
if [ "$(id -u)" -ne 0 ]; then
	restricted_row "an unwritable config directory keeps the login and installs hog" "login=kept recorded=other warned=no" 555 644
	assert "it names the login to delete" grep -q 'ERROR.*credentials.json' "$BOX/out"
	restricted_row "an unreadable id keeps the login and the id" "login=kept recorded=other warned=no" 755 200
	assert "it names the login to delete" grep -q 'ERROR.*credentials.json' "$BOX/out"
	restricted_row "a read-only id file is replaced" "login=gone recorded=this warned=yes" 755 444

	name="a copied login and its id are removed when the new id cannot be written"
	config="$TEST_ROOT/$name/home/.config/hog"
	login_row "$name" "exit=0 login=gone recorded= warned=yes revoked=no" this other yes RM_LOCKS="$config"
	chmod 755 "$config"
	echo login >"$config/credentials.json"
	rc=0
	run_install CODER_WORKSPACE_ID=this || rc=$?
	check_eq "a login made after that start stays" "$(login_outcome "$rc" "$config")" "exit=0 login=kept recorded=this warned=no revoked=no"
fi

print_results
