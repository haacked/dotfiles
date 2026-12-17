#!/bin/bash
# Tests for bin/remote-control-server, which keeps the Claude Code Remote Control server running in a tmux session,
# and for the LaunchAgent that runs it at login.
#
# Every run uses a temporary HOME, a throwaway session name, and stubs for tmux, ps, and launchctl. The tmux stub
# records the command that a new pane receives and never runs it, so no test starts caffeinate or claude. The suite
# runs the script only after it confirms that the script reads the variables that point it at the stubs.
#
# Usage: test-remote-control-server.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
BIN="$REPO_ROOT/bin/remote-control-server"
LABEL=com.haacked.remote-control
PLIST="$REPO_ROOT/macos/LaunchAgents/$LABEL.plist"
BOOTSTRAP="$REPO_ROOT/script/bootstrap"
UID_DOMAIN="gui/$(id -u)"

# shellcheck source=bin/lib/test-helpers.sh
source "$SCRIPT_DIR/test-helpers.sh"

TESTTMP=$(mktemp -d)
trap 'rm -rf "$TESTTMP"' EXIT
TESTTMP=$(cd "$TESTTMP" && pwd -P)

STUBS="$TESTTMP/stubs"
GUARD="$TESTTMP/guard"
UNEXPECTED="$TESTTMP/unexpected"
mkdir -p "$STUBS" "$GUARD"
: >"$UNEXPECTED"

# $STUB_STATE/panes holds one "session<TAB>tty<TAB>checks<TAB>after" line per pane. checks is how many more checks
# find a server in the pane: -1 means that the server never exits, and none means that the pane runs no server. after
# says what the pane does when its server exits: close, or shell for a pane that returns to a shell prompt. A session
# exists while it has a pane.
cat >"$STUBS/panes.sh" <<'STUB'
panes="$STUB_STATE/panes"
touch "$panes"

# An empty $2 closes the pane on tty $1.
set_checks() {
  awk -F'\t' -v OFS='\t' -v t="$1" -v c="$2" '$2 != t { print; next } c != "" { $3 = c; print }' "$panes" >"$panes.tmp"
  mv "$panes.tmp" "$panes"
}

# Succeeds when the pane on tty $1 runs a server, and counts one check against it.
check_pane() {
  local checks after
  IFS=$'\t' read -r checks after < <(awk -F'\t' -v OFS='\t' -v t="$1" '$2 == t { print $3, $4 }' "$panes") || return 1
  case $checks in
    none) return 1 ;;
    -1) return 0 ;;
    0)
      if [[ $after == shell ]]; then set_checks "$1" none; else set_checks "$1" ""; fi
      return 1
      ;;
    *) set_checks "$1" $((checks - 1)) ;;
  esac
}

session_ttys() { awk -F'\t' -v n="$1" '$1 == n { print $2 }' "$panes"; }

add_pane() {
  local count
  count=$(cat "$STUB_STATE/pane-count" 2>/dev/null || echo 0)
  echo $((count + 1)) >"$STUB_STATE/pane-count"
  printf '%s\t/dev/stub%s\t%s\t%s\n' "$1" "$count" "$2" "$3" >>"$panes"
}
STUB

cat >"$STUBS/tmux" <<'STUB'
#!/bin/bash
source "$(dirname "$0")/panes.sh"
printf '%s\n' "$*" >>"$STUB_STATE/tmux.log"

# Prints the session that target $1 names. As in tmux, a leading = accepts only an exact match, and a bare name falls
# back to the one session whose name starts with it. A target without a trailing colon that holds a period names a
# pane, so it matches no session.
resolve() {
  local target=$1 exact="" name found="" count=0
  if [[ $target == =* ]]; then exact=1; target=${target#=}; fi
  if [[ $target == *: ]]; then target=${target%:}; elif [[ $target == *.* ]]; then return 1; fi
  while IFS= read -r name; do
    if [[ $name == "$target" ]]; then printf '%s\n' "$name"; return 0; fi
    if [[ $name == "$target"* ]]; then found=$name; count=$((count + 1)); fi
  done < <(cut -f1 "$panes" | sort -u)
  [[ -z $exact && $count -eq 1 ]] || return 1
  printf '%s\n' "$found"
}

# tmux passes a single argument to sh -c and runs several arguments as they are. The stub records the words.
record_command() {
  if [[ $# -eq 1 ]]; then printf '%s' "$1" | xargs printf '%s\n'; else printf '%s\n' "$@"; fi >"$STUB_STATE/command"
}

while [[ ${1-} == -* ]]; do
  case $1 in -L | -S | -f) shift 2 ;; *) shift ;; esac
done
command=${1-}
shift || true
case $command in
  has-session | has | list-panes | lsp)
    target="" all=""
    while getopts asF:f:t: opt; do
      case $opt in t) target=$OPTARG ;; s) all=1 ;; esac
    done
    printf '%s\n' "$target" >>"$STUB_STATE/targets"
    name=$(resolve "$target") || exit 1
    # Each pane is its own window. As in tmux, list-panes without -s lists the panes of one window.
    if [[ $command == l* ]]; then
      if [[ -n $all ]]; then session_ttys "$name"; else session_ttys "$name" | head -1; fi
      exit 0
    fi
    # A has-session check counts against each server of the session, as a ps check does.
    for tty in $(session_ttys "$name"); do check_pane "$tty" || true; done
    [[ -n $(session_ttys "$name") ]]
    ;;
  new-session | new)
    detached=0 name="" dir=""
    while getopts AdDEPXc:e:f:F:n:s:t:x:y: opt; do
      case $opt in d) detached=1 ;; s) name=$OPTARG ;; c) dir=$OPTARG ;; esac
    done
    shift $((OPTIND - 1))
    [[ -n $dir ]] || dir=$PWD
    printf 'detached=%s\tname=%s\tdir=%s\n' "$detached" "$name" "$(cd "$dir" 2>/dev/null && pwd -P)" >>"$STUB_STATE/new-session"
    record_command "$@"
    if resolve "=$name:" >/dev/null; then echo "duplicate session: $name" >&2; exit 1; fi
    add_pane "$name" "${STUB_CHECKS:-2}" close
    ;;
  new-window | neww)
    detached=0 target="" dir=""
    while getopts abdkPSc:e:F:n:t: opt; do
      case $opt in d) detached=1 ;; t) target=$OPTARG ;; c) dir=$OPTARG ;; esac
    done
    shift $((OPTIND - 1))
    [[ -n $dir ]] || dir=$PWD
    printf '%s\n' "$target" >>"$STUB_STATE/targets"
    name=$(resolve "$target") || exit 1
    printf 'detached=%s\tname=%s\tdir=%s\n' "$detached" "$name" "$(cd "$dir" 2>/dev/null && pwd -P)" >>"$STUB_STATE/new-window"
    record_command "$@"
    add_pane "$name" "${STUB_CHECKS:-2}" close
    ;;
  *)
    echo "tmux $command $*" >>"$STUB_STATE/unexpected-tmux"
    exit 1
    ;;
esac
STUB

# ps: prints the commands on the tty that -t names. A pane at a shell prompt also runs commands on the script, whose
# command lines hold the server's subcommand as part of a file name.
cat >"$STUBS/ps" <<'STUB'
#!/bin/bash
source "$(dirname "$0")/panes.sh"
tty=""
while [[ $# -gt 0 ]]; do
  case $1 in -t) tty=$2; shift 2 ;; -o) shift 2 ;; *) shift ;; esac
done
if check_pane "$tty"; then
  echo "/usr/bin/caffeinate -i /home/tester/.local/bin/claude remote-control --name dotfiles --spawn=same-dir"
elif [[ -n $(awk -F'\t' -v t="$tty" '$2 == t' "$panes") ]]; then
  echo "-zsh"
  echo "vim /home/tester/.dotfiles/bin/remote-control-server"
  echo "less remote-control-server"
else
  exit 1
fi
STUB

# claude-recorder stands for claude in the tests that run the recorded pane command.
cat >"$STUBS/claude-recorder" <<'STUB'
#!/bin/bash
{ echo "config=${CLAUDE_CONFIG_DIR-unset}"; printf 'arg=%s\n' "$@"; } >"$CLAUDE_RECORD"
STUB

# launchctl: $STUB_STATE/loaded holds one loaded label per line. As in launchctl, print exits 113 for a label that is
# not loaded. A set STUB_PRINT_STATUS makes print fail with that status.
cat >"$STUBS/launchctl" <<'STUB'
#!/bin/bash
echo "launchctl $*" >>"$STUB_STATE/launchctl.log"
case "$1" in
  print)
    [[ -z ${STUB_PRINT_STATUS-} ]] || exit "$STUB_PRINT_STATUS"
    grep -qxF "${2##*/}" "$STUB_STATE/loaded" || exit 113
    ;;
  bootout)
    grep -vxF "${2##*/}" "$STUB_STATE/loaded" >"$STUB_STATE/loaded.tmp" || true
    mv "$STUB_STATE/loaded.tmp" "$STUB_STATE/loaded" ;;
  bootstrap) basename "$3" .plist >>"$STUB_STATE/loaded" ;;
esac
STUB

# The guard folder comes first on PATH. Its tools record that they ran and fail, so a script that reaches the real
# tmux, launchctl, caffeinate, or claude by name fails the test that ran it. The caffeinate and claude paths that the
# runs pass in are guards too: only tmux may start them.
for tool in tmux launchctl caffeinate claude; do
  cat >"$GUARD/$tool" <<STUB
#!/bin/bash
echo "$tool \$*" >>"$UNEXPECTED"
exit 1
STUB
done
chmod +x "$STUBS"/* "$GUARD"/*
SHIMS="$TESTTMP/shims"
mkdir -p "$SHIMS"
write_passthrough_shims "$SHIMS"

# Builds a fake HOME named $1. With "linked" as $2, ~/.dotfiles links to this repo, as install needs. Otherwise
# ~/.dotfiles is an empty folder, so a script that starts the server in its own checkout fails the folder check.
setup() {
  FAKE_HOME="$TESTTMP/home-$1"
  STUB_STATE="$TESTTMP/state-$1"
  DEST="$FAKE_HOME/Library/LaunchAgents/$LABEL.plist"
  mkdir -p "$STUB_STATE" "$FAKE_HOME/Library/Logs" "$FAKE_HOME/.local/bin"
  : >"$STUB_STATE/loaded"
  : >"$STUB_STATE/panes"
  if [[ "${2-}" == linked ]]; then
    ln -s "$REPO_ROOT" "$FAKE_HOME/.dotfiles"
  else
    mkdir -p "$FAKE_HOME/.dotfiles"
  fi
  DOTFILES=$(cd "$FAKE_HOME/.dotfiles" && pwd -P)
  SESSION="rc-test-$$"
  STUB_CHECKS=2
  POLL=0
  CAFFEINATE="$GUARD/caffeinate"
  CLAUDE="$GUARD/claude"
  LAUNCHCTL_BIN="$STUBS/launchctl"
  PRINT_STATUS=""
}

# Adds a pane to session $1. $2 and $3 are the pane's checks and after fields.
# shellcheck source=/dev/null
add_pane() { (source "$STUBS/panes.sh" && add_pane "$@"); }

# An empty SESSION, CAFFEINATE, or CLAUDE leaves the matching variable unset, so the script uses its default.
invoke() {
  local run_env=(
    HOME="$FAKE_HOME" USER="${USER:-tester}" TMPDIR="$TESTTMP"
    TMUX_TMPDIR="$TESTTMP/tmux-tmpdir" PATH="$GUARD:/usr/bin:/bin:/usr/sbin:/sbin"
    STUB_STATE="$STUB_STATE" STUB_CHECKS="$STUB_CHECKS" STUB_PRINT_STATUS="$PRINT_STATUS"
    REMOTE_CONTROL_TMUX="$STUBS/tmux" REMOTE_CONTROL_PS="$STUBS/ps" REMOTE_CONTROL_POLL_SECONDS="$POLL"
    LAUNCHCTL="$LAUNCHCTL_BIN" LAUNCH_AGENTS="$FAKE_HOME/Library/LaunchAgents"
  )
  [[ -z "$SESSION" ]] || run_env+=(REMOTE_CONTROL_SESSION="$SESSION")
  [[ -z "$CAFFEINATE" ]] || run_env+=(REMOTE_CONTROL_CAFFEINATE="$CAFFEINATE")
  [[ -z "$CLAUDE" ]] || run_env+=(REMOTE_CONTROL_CLAUDE="$CLAUDE")
  env -i "${run_env[@]}" "$BIN" "$@" >"$STUB_STATE/out" 2>"$STUB_STATE/err"
}

# Runs the server with a deadline of $1 seconds (default 10). STATUS is 124 when the script was still running.
run_server() {
  STATUS=0
  run_bounded "${1:-10}" invoke >/dev/null || STATUS=$?
  OUT=$(cat "$STUB_STATE/out" 2>/dev/null || true)
}

run_cmd() {
  invoke "$@" && STATUS=0 || STATUS=$?
  OUT=$(cat "$STUB_STATE/out")
  ERR=$(cat "$STUB_STATE/err")
}

# Runs the command that the last new pane received, as the pane of a tmux server does. $1 is the CLAUDE_CONFIG_DIR
# that the tmux server's environment holds. An empty $1 leaves it unset.
run_pane() {
  local word words=() pane_env=(HOME="$FAKE_HOME" PATH=/usr/bin:/bin CLAUDE_RECORD="$STUB_STATE/claude-ran")
  [[ -z "$1" ]] || pane_env+=(CLAUDE_CONFIG_DIR="$1")
  while IFS= read -r word; do words+=("$word"); done <"$STUB_STATE/command"
  [[ ${#words[@]} -gt 0 ]] || return 1
  env -i "${pane_env[@]}" "${words[@]}"
}

# Prints the arguments, one per line, as the tmux stub records a pane's command.
words() { printf '%s\n' "$@"; }

line_count() { if [[ -f "$1" ]]; then wc -l <"$1" | tr -d ' '; else echo 0; fi; }
new_session_count() { line_count "$STUB_STATE/new-session"; }
new_window_count() { line_count "$STUB_STATE/new-window"; }
check_count() { line_count "$STUB_STATE/targets"; }
# Prints field $1 of the first new-session call, or of the first call in file $2.
new_session_field() { cut -f"$1" "$STUB_STATE/${2:-new-session}" | head -1 | cut -d= -f2-; }
session_command() { cat "$STUB_STATE/command"; }
sessions() { cut -f1 "$STUB_STATE/panes" | sort -u | paste -sd' ' -; }
# Prints each distinct target that a has-session, list-panes, or new-window call named.
check_targets() { sort -u "$STUB_STATE/targets"; }
loaded() { cat "$STUB_STATE/loaded"; }
# Prints the plist's Label, RunAtLoad, KeepAlive, and ProcessType on one line, then its ProgramArguments, each ending
# in a NUL. CI runs on Linux, which has no plutil.
read_plist() {
  python3 -c '
import plistlib, sys
p = plistlib.load(open(sys.argv[1], "rb"))
print(p.get("Label", ""), str(p.get("RunAtLoad")).lower(), str(p.get("KeepAlive")).lower(), p.get("ProcessType", ""))
sys.stdout.write("".join(arg + "\0" for arg in p.get("ProgramArguments", [])))
' "$PLIST" 2>/dev/null
}

echo "script: defaults to the session rc and to absolute tool paths"
assert "script exists and is executable" test -x "$BIN"
assert "default session name is rc" grep -Eq 'REMOTE_CONTROL_SESSION:?[-=]rc\}' "$BIN"
assert "default tmux is Homebrew's" grep -Fq /opt/homebrew/bin/tmux "$BIN"
assert_not "script hardcodes no user folder" grep -Fq /Users/ "$BIN"

echo "plist: a valid agent that starts at load and restarts on exit"
assert "plist exists" test -f "$PLIST"
program=()
{
  read -r plist_label run_at_load keep_alive process_type || true
  while IFS= read -r -d '' arg; do program+=("$arg"); done
} < <(read_plist)
check_eq "label" "${plist_label-}" "$LABEL"
check_eq "RunAtLoad is true" "${run_at_load-}" true
check_eq "KeepAlive is true" "${keep_alive-}" true
# A Background job throttles the tmux server it starts, and every pane that server forks inherits the throttling.
check_eq "ProcessType is Interactive" "${process_type-}" Interactive
assert_not "plist hardcodes no user folder" grep -Fq /Users/ "$PLIST"

echo "plist: runs the script in ~/.dotfiles with no command and logs its output and errors under ~/Library/Logs"
setup plist
mkdir -p "$FAKE_HOME/.dotfiles/bin" "$FAKE_HOME/zshenv-bin"
# shellcheck disable=SC2016 # $HOME and $PATH expand when zsh reads the file.
echo 'export PATH="$HOME/zshenv-bin:$PATH"' >"$FAKE_HOME/.zshenv"
cat >"$FAKE_HOME/.dotfiles/bin/remote-control-server" <<'STUB'
#!/bin/sh
echo "args=[$*]" >"$HOME/ran"
echo "$PATH" >"$HOME/path"
echo "stdout-marker"
echo "stderr-marker" >&2
STUB
chmod +x "$FAKE_HOME/.dotfiles/bin/remote-control-server"
# The plist runs before the seam check below, so it gets the guard tools and a throwaway session. A plist that names
# a real home folder would run the real script, so the test does not run it.
run_program() {
  (cd / && env -i HOME="$FAKE_HOME" USER="${USER:-tester}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    TMUX_TMPDIR="$TESTTMP/tmux-tmpdir" REMOTE_CONTROL_SESSION="$SESSION" REMOTE_CONTROL_POLL_SECONDS=0 \
    REMOTE_CONTROL_TMUX="$GUARD/tmux" REMOTE_CONTROL_CAFFEINATE="$GUARD/caffeinate" \
    REMOTE_CONTROL_CLAUDE="$GUARD/claude" LAUNCHCTL="$GUARD/launchctl" \
    "${program[@]}") </dev/null >"$STUB_STATE/launchd-out" 2>&1
}
if [[ ${#program[@]} -gt 0 ]] && ! grep -Eq '/(Users|home)/' "$PLIST"; then
  run_bounded 10 run_program >/dev/null || true
fi
check_eq "plist runs the script with no command" "$(cat "$FAKE_HOME/ran" 2>/dev/null || true)" "args=[]"
assert "plist runs the script with the PATH that .zshenv sets" grep -Fq "$FAKE_HOME/zshenv-bin" "$FAKE_HOME/path"
logs=$(find "$FAKE_HOME/Library/Logs" -type f -exec cat {} + 2>/dev/null || true)
assert "log under ~/Library/Logs holds the output" grep -qx stdout-marker <<<"$logs"
assert "log under ~/Library/Logs holds the errors" grep -qx stderr-marker <<<"$logs"

echo "bootstrap: installs the agent"
assert "bootstrap runs remote-control-server install" grep -Fq 'bin/remote-control-server install' "$BOOTSTRAP"

missing=""
for seam in REMOTE_CONTROL_SESSION REMOTE_CONTROL_TMUX REMOTE_CONTROL_CAFFEINATE REMOTE_CONTROL_CLAUDE \
  REMOTE_CONTROL_PS REMOTE_CONTROL_POLL_SECONDS LAUNCHCTL LAUNCH_AGENTS; do
  grep -q "$seam" "$BIN" 2>/dev/null || missing+=" $seam"
done
if [[ -n "$missing" ]]; then
  echo "FAIL: $BIN is missing or does not read$missing. The tests that run it are skipped."
  failures=$((failures + 1))
  print_results
  exit
fi

echo "run: starts a detached session in ~/.dotfiles when none exists"
setup start
run_server
check_eq "exits 0 after the server exits" "$STATUS" 0
check_eq "one new session" "$(new_session_count)" 1
check_eq "session is detached" "$(new_session_field 1)" 1
check_eq "session has the given name" "$(new_session_field 2)" "$SESSION"
check_eq "session starts in ~/.dotfiles" "$(new_session_field 3)" "$DOTFILES"
check_eq "session runs claude under caffeinate" "$(session_command)" \
  "$(words /usr/bin/env -u CLAUDE_CONFIG_DIR "$CAFFEINATE" -i "$CLAUDE" remote-control --name dotfiles --spawn=same-dir)"
check_eq "every check names the session exactly" "$(check_targets)" "=$SESSION:"
check_eq "polls until the server exits" "$(sessions)" ""
assert "log names the session" grep -qF "$SESSION" <<<"$OUT"

echo "run: uses /usr/bin/caffeinate and \$HOME/.local/bin/claude by default"
setup defaults
CAFFEINATE=""
CLAUDE=""
run_cmd
assert "fails without claude" test "$STATUS" -ne 0
assert "error names the default claude" grep -qF "$FAKE_HOME/.local/bin/claude is not executable" <<<"$ERR"
cp "$STUBS/claude-recorder" "$FAKE_HOME/.local/bin/claude"
run_server
# Linux has no /usr/bin/caffeinate, so there the error shows the default path.
if [[ -x /usr/bin/caffeinate ]]; then
  check_eq "exits 0" "$STATUS" 0
  check_eq "session command" "$(session_command)" \
    "$(words /usr/bin/env -u CLAUDE_CONFIG_DIR /usr/bin/caffeinate -i "$FAKE_HOME/.local/bin/claude" remote-control --name dotfiles --spawn=same-dir)"
else
  assert "fails without caffeinate" test "$STATUS" -ne 0
  assert "error names the default caffeinate" grep -qF "/usr/bin/caffeinate is not executable" "$STUB_STATE/err"
fi

# Each row is a session before the run: its panes as "checks:after" words, then what the run must do. A server pane
# has a number of checks, and a pane with checks none is a shell with no server.
#   start: none (waits for the server that runs), session (new session), or window (new window in the session)
#   left:  the sessions that remain when the run ends
server_row() {
  local name=$1 panes=$2 start=$3 left=$4 pane
  echo "run: session with panes [$panes] starts $start"
  setup "row-$name"
  for pane in $panes; do add_pane "$SESSION" "${pane%:*}" "${pane#*:}"; done
  STUB_CHECKS=1
  run_server 5
  check_eq "$name: exits 0 after the server exits" "$STATUS" 0
  check_eq "$name: new sessions" "$(new_session_count)" "$([[ $start == session ]] && echo 1 || echo 0)"
  check_eq "$name: new windows" "$(new_window_count)" "$([[ $start == window ]] && echo 1 || echo 0)"
  check_eq "$name: sessions left" "$(sessions)" "${left:+$SESSION}"
  check_eq "$name: every check names the session exactly" "$(check_targets)" "=$SESSION:"
}
server_row absent "" session ""
server_row server-pane "3:close" none ""
server_row server-at-prompt "3:shell" none left
server_row server-pane-and-shell "3:close none:shell" none left
server_row shell-and-server-pane "none:shell 3:close" none left
server_row server-at-prompt-and-shell "3:shell none:shell" none left
server_row shell-only "none:shell" window left
server_row two-shells "none:shell none:shell" window left

echo "run: starts the server in a new window of a session that has none"
setup window
add_pane "$SESSION" none shell
run_server
check_eq "window is detached" "$(new_session_field 1 new-window)" 1
check_eq "window is in the session" "$(new_session_field 2 new-window)" "$SESSION"
check_eq "window starts in ~/.dotfiles" "$(new_session_field 3 new-window)" "$DOTFILES"
check_eq "window runs claude under caffeinate" "$(session_command)" \
  "$(words /usr/bin/env -u CLAUDE_CONFIG_DIR "$CAFFEINATE" -i "$CLAUDE" remote-control --name dotfiles --spawn=same-dir)"

echo "run: leaves a running server alone and waits until it exits"
setup existing
add_pane "$SESSION" 3 close
run_server
check_eq "exits 0 after the server exits" "$STATUS" 0
check_eq "no new session" "$(new_session_count)" 0
check_eq "polls until the server exits" "$(sessions)" ""
assert "checks at least four times" test "$(check_count)" -ge 4

echo "run: keeps running while the server lives and sleeps between checks"
setup alive
add_pane "$SESSION" -1 close
POLL=0.25
run_server 1
check_eq "still running at the deadline" "$STATUS" 124
assert "checks more than once" test "$(check_count)" -ge 2
assert "sleeps between checks" test "$(check_count)" -le 10

echo "run: matches the session name exactly"
setup prefix
other="$SESSION-other"
add_pane "$other" -1 close
STUB_CHECKS=1
run_server 5
check_eq "exits after its own server exits when $other runs" "$STATUS" 0
check_eq "starts its own session when $other runs" "$(new_session_field 2)" "$SESSION"
check_eq "leaves $other alone" "$(sessions)" "$other"

# tmux reads a period in a target as the start of a pane unless a colon ends the session name.
for name in "rc test $$" "rc.test.$$"; do
  echo "run: handles the session name '$name'"
  setup "name-$(tr ' .' sp <<<"$name")"
  SESSION=$name
  run_server
  check_eq "'$name': exits 0" "$STATUS" 0
  check_eq "'$name': session has the whole name" "$(new_session_field 2)" "$SESSION"
  check_eq "'$name': every check names the session exactly" "$(check_targets)" "=$SESSION:"
  check_eq "'$name': polls until the server exits" "$(sessions)" ""
done

# The pane of a tmux server that holds another account's CLAUDE_CONFIG_DIR must still run claude on the default login.
for start in session window; do
  for config in "" /secondary; do
    echo "run: the new $start runs claude with CLAUDE_CONFIG_DIR unset when tmux holds '${config:-nothing}'"
    setup "pane-$start-${config:+set}"
    CAFFEINATE="$SHIMS/caffeinate"
    CLAUDE="$STUBS/claude-recorder"
    if [[ $start == window ]]; then add_pane "$SESSION" none shell; fi
    run_server
    run_pane "$config" || true
    check_eq "$start, '$config': claude gets no config folder and each argument alone" \
      "$(cat "$STUB_STATE/claude-ran" 2>/dev/null || true)" \
      "$(words config=unset arg=remote-control arg=--name arg=dotfiles arg=--spawn=same-dir)"
  done
done

# tmux reports success before the pane runs its command, so the script checks the executables itself.
#   $2 and $3: "ok" when caffeinate and claude exist. $4: the session's pane before the run, or "" for no session.
missing_row() {
  local name=$1 caffeinate=$2 claude=$3 pane=$4
  echo "run: caffeinate $caffeinate, claude $claude, pane '$pane'"
  setup "missing-$name"
  [[ $caffeinate == ok ]] || CAFFEINATE="$FAKE_HOME/no-caffeinate"
  [[ $claude == ok ]] || CLAUDE="$FAKE_HOME/no-claude"
  [[ -z $pane ]] || add_pane "$SESSION" "${pane%:*}" "${pane#*:}"
  STUB_CHECKS=1
  run_server 5
  ERR=$(cat "$STUB_STATE/err")
  if [[ $pane == 1:close ]]; then
    check_eq "$name: waits for the running server and exits 0" "$STATUS" 0
    check_eq "$name: no error" "$ERR" ""
  else
    assert "$name: exits non-zero" test "$STATUS" -ne 0
    check_eq "$name: error names caffeinate" "$(grep -cF "$CAFFEINATE is not executable" <<<"$ERR" || true)" \
      "$([[ $caffeinate == ok ]] && echo 0 || echo 1)"
    check_eq "$name: error names claude" "$(grep -cF "$CLAUDE is not executable" <<<"$ERR" || true)" \
      "$([[ $claude == ok ]] && echo 0 || echo 1)"
  fi
  check_eq "$name: starts nothing" "$(new_session_count) $(new_window_count)" "0 0"
}
missing_row claude ok missing ""
missing_row caffeinate missing ok ""
missing_row both missing missing ""
missing_row claude-window ok missing none:shell
missing_row claude-running ok missing 1:close

# tmux reads a colon in a target as the end of the session name, so no target can name such a session.
echo "run: refuses a session name with a colon"
setup colon
SESSION="rc:test"
run_cmd
assert "exits non-zero" test "$STATUS" -ne 0
assert "error names the session" grep -qF "rc:test" <<<"$ERR"
check_eq "calls tmux for nothing" "$(line_count "$STUB_STATE/tmux.log")" 0

echo "run: rejects an unknown command without starting a session"
setup usage
run_cmd frobnicate
assert "exits non-zero" test "$STATUS" -ne 0
check_eq "no new session" "$(new_session_count)" 0

echo "install: links the agent and loads it once, even when run twice"
setup install linked
run_cmd install
check_eq "install exits 0" "$STATUS" 0
assert "plist is a link" test -L "$DEST"
check_eq "link points at the repo plist" "$(readlink -f "$DEST")" "$(readlink -f "$PLIST")"
assert "loads into the user's GUI domain" grep -qxF "launchctl bootstrap $UID_DOMAIN $DEST" "$STUB_STATE/launchctl.log"
check_eq "agent loaded once" "$(loaded)" "$LABEL"
check_eq "starts no session" "$(line_count "$STUB_STATE/tmux.log")" 0
: >"$STUB_STATE/launchctl.log"
run_cmd install
check_eq "second install exits 0" "$STATUS" 0
check_eq "second install unloads, then loads" \
  "$(awk '$2 == "bootout" || $2 == "bootstrap" { print $2 }' "$STUB_STATE/launchctl.log" | paste -sd' ' -)" "bootout bootstrap"
check_eq "agent still loaded once" "$(loaded)" "$LABEL"

# The plist passes no session name to the job, so install must not report the one in its own environment.
for name in "" "rc-test-$$"; do
  echo "install: reports only the label when its session name is '${name:-unset}'"
  setup "install-message-${name:+set}" linked
  SESSION=$name
  run_cmd install
  check_eq "'$name': message" "$OUT" "Loaded $LABEL."
done

echo "install: creates ~/Library/Logs, where the plist's command writes its log"
setup install-logs linked
rmdir "$FAKE_HOME/Library/Logs"
run_cmd install
check_eq "install exits 0" "$STATUS" 0
assert "Logs folder exists" test -d "$FAKE_HOME/Library/Logs"

echo "install: refuses to replace a regular file"
setup install-file linked
mkdir -p "$(dirname "$DEST")"
echo mine >"$DEST"
run_cmd install
assert "install fails" test "$STATUS" -ne 0
check_eq "file kept" "$(cat "$DEST")" mine
check_eq "agent not loaded" "$(loaded)" ""

echo "install: refuses when ~/.dotfiles has no plist"
setup install-noplist
run_cmd install
assert "install fails" test "$STATUS" -ne 0
assert_not "creates no link" test -L "$DEST"
check_eq "agent not loaded" "$(loaded)" ""

echo "uninstall: unloads and unlinks the agent"
setup uninstall linked
run_cmd install
run_cmd uninstall
check_eq "uninstall exits 0" "$STATUS" 0
assert_not "link removed" test -e "$DEST"
check_eq "agent unloaded" "$(loaded)" ""

# Each row is a command and what launchctl print answers. The agent counts as not loaded only for 113.
#   $3: the print status to force, "missing" for a launchctl that does not exist, or "" for the stub's own answer.
#   $4: "loaded" when the agent is loaded before the run. $5: the launchctl calls that must follow print.
#   $6: "ok" when the command must succeed. A command that fails must leave the link as it was.
unload_row() {
  local name=$1 command=$2 print=$3 before=$4 calls=$5 result=$6 link_before
  echo "$command: launchctl print answers '${print:-${before:-not loaded}}'"
  setup "unload-$name" linked
  if [[ $before == loaded ]]; then run_cmd install; fi
  if [[ $command == uninstall && ! -L "$DEST" ]]; then
    mkdir -p "$(dirname "$DEST")"
    ln -s "$PLIST" "$DEST"
  fi
  link_before=$(readlink "$DEST" 2>/dev/null || true)
  : >"$STUB_STATE/launchctl.log"
  if [[ $print == missing ]]; then LAUNCHCTL_BIN="$FAKE_HOME/no-launchctl"; else PRINT_STATUS=$print; fi
  run_cmd "$command"
  check_eq "$name: launchctl calls after print" \
    "$(awk '$2 != "print" { print $2 }' "$STUB_STATE/launchctl.log" 2>/dev/null | paste -sd' ' -)" "$calls"
  if [[ $result == ok ]]; then
    check_eq "$name: exits 0" "$STATUS" 0
    check_eq "$name: link" "$([[ -L "$DEST" ]] && echo linked || echo none)" \
      "$([[ $command == install ]] && echo linked || echo none)"
  else
    assert "$name: exits non-zero" test "$STATUS" -ne 0
    check_eq "$name: reports no success" "$OUT" ""
    check_eq "$name: link unchanged" "$(readlink "$DEST" 2>/dev/null || true)" "$link_before"
    check_eq "$name: agent as before" "$(loaded)" "${before:+$LABEL}"
  fi
}
unload_row uninstall-loaded uninstall "" loaded bootout ok
unload_row uninstall-not-loaded uninstall "" "" "" ok
unload_row uninstall-print-fails uninstall 1 loaded "" fail
unload_row uninstall-no-launchctl uninstall missing loaded "" fail
unload_row install-loaded install "" loaded "bootout bootstrap" ok
unload_row install-not-loaded install "" "" bootstrap ok
unload_row install-print-fails install 1 loaded "" fail
unload_row install-print-fails-unlinked install 1 "" "" fail
unload_row install-no-launchctl install missing "" "" fail

echo "guard: no run reached the real tmux, launchctl, caffeinate, or claude"
check_eq "no guard tool ran" "$(cat "$UNEXPECTED")" ""

print_results
