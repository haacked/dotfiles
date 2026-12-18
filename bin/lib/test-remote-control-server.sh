#!/bin/bash
# Tests for bin/remote-control-server, which keeps the Claude Code Remote Control server running in a tmux session,
# and for the LaunchAgent that runs it at login.
#
# Every run uses a temporary HOME, a throwaway session name, a stub for launchctl, and the real tmux on a socket of
# the test's own, so no run reaches the user's tmux server. A script that sleeps stands for claude. The suite runs
# the script only after it confirms that the script reads the variables that point it at these.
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
MARK=@remote-control-server

# shellcheck source=bin/lib/test-helpers.sh
source "$SCRIPT_DIR/test-helpers.sh"

REAL_TMUX=$(PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" command -v tmux || true)
if [[ -z "$REAL_TMUX" ]]; then
  echo "No tmux found. Install tmux." >&2
  exit 1
fi

TESTTMP=$(mktemp -d)
SOCKET=""
SOCKETS=0
SERVER_CONFIG=""
# Runs the real tmux on the current test's socket. The first call of a test starts the tmux server, which keeps the
# call's environment. That environment holds CLAUDE_CONFIG_DIR only when SERVER_CONFIG is set.
T() {
  env -i HOME="$TESTTMP" PATH=/usr/bin:/bin ${SERVER_CONFIG:+CLAUDE_CONFIG_DIR="$SERVER_CONFIG"} \
    "$REAL_TMUX" -S "$SOCKET" -f /dev/null "$@"
}
kill_tmux() { [[ -z "$SOCKET" ]] || T kill-server 2>/dev/null || true; }
trap 'kill_tmux; rm -rf "$TESTTMP"' EXIT
TESTTMP=$(cd "$TESTTMP" && pwd -P)

STUBS="$TESTTMP/stubs"
GUARD="$TESTTMP/guard"
UNEXPECTED="$TESTTMP/unexpected"
mkdir -p "$STUBS" "$GUARD"
: >"$UNEXPECTED"

# tmux: runs the real tmux on the test's socket. It logs each call and each target that a call names. A call of the
# tmux command that STUB_TMUX_FAIL names fails.
cat >"$STUBS/tmux" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >>"$STUB_STATE/tmux.log"
previous=""
for arg in "$@"; do
  [[ $previous != -t ]] || printf '%s\n' "$arg" >>"$STUB_STATE/targets"
  previous=$arg
done
[[ "${1-}" != "${STUB_TMUX_FAIL-}" ]] || exit 1
exec "$STUB_REAL_TMUX" -S "$STUB_SOCKET" -f /dev/null "$@"
STUB

# Linux has flock in place of lockf.
LOCKF_BIN=""
if [[ ! -x /usr/bin/lockf ]]; then
  LOCKF_BIN="$STUBS/lockf"
  cat >"$LOCKF_BIN" <<'STUB'
#!/bin/bash
exec flock -n -E 75 "${@: -1}"
STUB
fi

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
# tmux, launchctl, caffeinate, or claude by name fails the test that ran it.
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


# Builds a fake HOME named $1 and a tmux socket with no server. With "linked" as $2, ~/.dotfiles links to this repo,
# as install needs. Otherwise ~/.dotfiles is an empty folder, so a script that starts the server in its own checkout
# fails the folder check.
setup() {
  kill_tmux
  SOCKETS=$((SOCKETS + 1))
  SOCKET="$TESTTMP/s$SOCKETS"
  FAKE_HOME="$TESTTMP/home-$1"
  STUB_STATE="$TESTTMP/state-$1"
  DEST="$FAKE_HOME/Library/LaunchAgents/$LABEL.plist"
  mkdir -p "$STUB_STATE" "$FAKE_HOME/Library/Logs" "$FAKE_HOME/.local/bin"
  : >"$STUB_STATE/loaded"
  if [[ "${2-}" == linked ]]; then
    ln -s "$REPO_ROOT" "$FAKE_HOME/.dotfiles"
  else
    mkdir -p "$FAKE_HOME/.dotfiles"
  fi
  DOTFILES=$(cd "$FAKE_HOME/.dotfiles" && pwd -P)
  SESSION="rc-test-$$"
  POLL=0.1
  TMUX_BIN="$STUBS/tmux"
  TMUX_FAIL=""
  RUN_PATH=$GUARD
  SERVER_CONFIG=""
  CAFFEINATE="$SHIMS/caffeinate"
  CLAUDE="$STUB_STATE/claude"
  write_claude 0.3
  LOCKF=$LOCKF_BIN
  LAUNCHCTL_BIN="$STUBS/launchctl"
  PRINT_STATUS=""
  RUN=""
}

# Writes the script that stands for claude. It records what the pane gave it, then runs for $1 seconds.
write_claude() {
  cat >"$CLAUDE" <<STUB
#!/bin/bash
{
  echo "config=\${CLAUDE_CONFIG_DIR-unset}"
  echo "dir=\$(pwd -P)"
  echo "session=\$("$REAL_TMUX" display-message -p '#{session_name}')"
  printf 'arg=%q\n' "\$@"
} >>"$STUB_STATE/claude-ran"
sleep $1
STUB
  chmod +x "$CLAUDE"
}

# Adds a pane that runs "$@" to session $1, and creates the session when it is missing. $2 says what the pane is:
#   live:  a pane that an earlier run marked
#   dead:  such a pane after its command exited, which remain-on-exit keeps
#   plain: a pane that no run marked
add_pane() {
  local session=$1 kind=$2 pane
  shift 2
  if T has-session -t "=$session:" 2>/dev/null; then
    pane=$(T new-window -d -P -F '#{pane_id}' -t "=$session:" "$@")
  else
    pane=$(T new-session -d -P -F '#{pane_id}' -s "$session" "$@")
  fi
  [[ $kind == plain ]] || T set-option -p -t "$pane" "$MARK" 1
  if [[ $kind == dead ]]; then
    T set-option -p -t "$pane" remain-on-exit on
    while [[ $(T display-message -p -t "$pane" '#{pane_dead}') != 1 ]]; do sleep 0.05; done
  fi
}

# An empty SESSION, CAFFEINATE, or CLAUDE leaves the matching variable unset, so the script uses its default. RUN
# prefixes the names of the output files, so two runs at once keep their output apart.
invoke() {
  local run_env=(
    HOME="$FAKE_HOME" USER="${USER:-tester}" TMPDIR="$TESTTMP" PATH="$RUN_PATH:/usr/bin:/bin:/usr/sbin:/sbin"
    STUB_STATE="$STUB_STATE" STUB_REAL_TMUX="$REAL_TMUX" STUB_SOCKET="$SOCKET" STUB_TMUX_FAIL="$TMUX_FAIL"
    STUB_PRINT_STATUS="$PRINT_STATUS" REMOTE_CONTROL_TMUX="$TMUX_BIN" REMOTE_CONTROL_POLL_SECONDS="$POLL"
    LAUNCHCTL="$LAUNCHCTL_BIN" LAUNCH_AGENTS="$FAKE_HOME/Library/LaunchAgents"
  )
  [[ -z "$SESSION" ]] || run_env+=(REMOTE_CONTROL_SESSION="$SESSION")
  [[ -z "$CAFFEINATE" ]] || run_env+=(REMOTE_CONTROL_CAFFEINATE="$CAFFEINATE")
  [[ -z "$CLAUDE" ]] || run_env+=(REMOTE_CONTROL_CLAUDE="$CLAUDE")
  [[ -z "$LOCKF" ]] || run_env+=(REMOTE_CONTROL_LOCKF="$LOCKF")
  env -i "${run_env[@]}" "$BIN" "$@" >"$STUB_STATE/${RUN}out" 2>"$STUB_STATE/${RUN}err"
}

# Runs the server with a deadline of $1 seconds (default 10). STATUS is 124 when the script was still running.
run_server() {
  STATUS=0
  run_bounded "${1:-10}" invoke >/dev/null || STATUS=$?
  OUT=$(cat "$STUB_STATE/out" 2>/dev/null || true)
  ERR=$(cat "$STUB_STATE/err" 2>/dev/null || true)
}

run_cmd() {
  invoke "$@" && STATUS=0 || STATUS=$?
  OUT=$(cat "$STUB_STATE/out")
  ERR=$(cat "$STUB_STATE/err")
}

line_count() { if [[ -f "$1" ]]; then wc -l <"$1" | tr -d ' '; else echo 0; fi; }
# Prints how many lines of file $2 start with $1.
count_lines() { { grep "^$1" "$2" 2>/dev/null || true; } | wc -l | tr -d ' '; }
# Prints how many times the script called the tmux command $1.
tmux_calls() { count_lines "$1 " "$STUB_STATE/tmux.log"; }
servers_started() { count_lines config= "$STUB_STATE/claude-ran"; }
claude_ran() { cat "$STUB_STATE/claude-ran" 2>/dev/null || true; }
# Prints what one server records when its pane is in the session named $1.
expected_claude_ran() {
  printf '%s\n' config=unset "dir=$DOTFILES" "session=$1" arg=remote-control arg=--name arg=dotfiles arg=--spawn=same-dir
}
sessions() { T list-sessions -F '#{session_name}' 2>/dev/null | sort | paste -sd, -; }
window_count() { T list-windows -t "=$1:" 2>/dev/null | wc -l | tr -d ' '; }
# Prints each distinct target that a tmux call of the script named. {end} names the last window of the session.
check_targets() { sed 's/{end}$//' "$STUB_STATE/targets" | sort -u; }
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
  REMOTE_CONTROL_LOCKF REMOTE_CONTROL_POLL_SECONDS LAUNCHCTL LAUNCH_AGENTS; do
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
check_eq "one new session" "$(tmux_calls new-session)" 1
check_eq "no new window" "$(tmux_calls new-window)" 0
check_eq "claude runs in ~/.dotfiles in the session, with each argument alone" \
  "$(claude_ran)" "$(expected_claude_ran "$SESSION")"
check_eq "every target names the session exactly" "$(check_targets)" "=$SESSION:"
check_eq "the session ends with the server" "$(sessions)" ""
assert "log names the session" grep -qF "$SESSION" <<<"$OUT"

echo "run: uses /usr/bin/caffeinate and \$HOME/.local/bin/claude by default"
setup defaults
cp "$CLAUDE" "$STUB_STATE/claude-default"
CAFFEINATE=""
CLAUDE=""
run_cmd
assert "fails without claude" test "$STATUS" -ne 0
assert "error names the default claude" grep -qF "$FAKE_HOME/.local/bin/claude is not executable" <<<"$ERR"
cp "$STUB_STATE/claude-default" "$FAKE_HOME/.local/bin/claude"
run_server
# Linux has no /usr/bin/caffeinate, so there the error shows the default path.
if [[ -x /usr/bin/caffeinate ]]; then
  check_eq "exits 0" "$STATUS" 0
  check_eq "the default claude runs" "$(claude_ran)" "$(expected_claude_ran "$SESSION")"
else
  assert "fails without caffeinate" test "$STATUS" -ne 0
  assert "error names the default caffeinate" grep -qF "/usr/bin/caffeinate is not executable" <<<"$ERR"
fi

# Each row is a session before the run, then what the run must do.
#   $2: the session's panes. live, dead, and plain are the kinds that add_pane takes. A live pane runs for a second.
#       lookalike is a plain pane whose process has the server's arguments.
#   $3: "other" when another session holds a live pane, which outlasts the run.
#   $4: what the run starts: none (it waits for the live pane), session, or window.
#   $5: "left" when the session remains after the run.
server_row() {
  local name=$1 panes=$2 other=$3 start=$4 left=$5 pane expected
  echo "run: session with panes [$panes]${other:+ beside the server of another session} starts $start"
  setup "row-$name"
  for pane in $panes; do
    case $pane in
      live) add_pane "$SESSION" live sleep 1 ;;
      dead) add_pane "$SESSION" dead sleep 0.3 ;;
      plain) add_pane "$SESSION" plain sleep 30 ;;
      lookalike) add_pane "$SESSION" plain perl -e 'sleep 30' claude remote-control --name dotfiles ;;
    esac
  done
  [[ -z $other ]] || add_pane "$SESSION-other" live sleep 30
  expected=${left:+$SESSION}
  [[ -z $other ]] || expected+="${expected:+,}$SESSION-other"
  run_server 5
  check_eq "$name: exits 0 after the server exits" "$STATUS" 0
  check_eq "$name: servers started" "$(servers_started)" "$([[ $start == none ]] && echo 0 || echo 1)"
  check_eq "$name: new sessions" "$(tmux_calls new-session)" "$([[ $start == session ]] && echo 1 || echo 0)"
  check_eq "$name: new windows" "$(tmux_calls new-window)" "$([[ $start == window ]] && echo 1 || echo 0)"
  check_eq "$name: sessions left" "$(sessions)" "$expected"
  check_eq "$name: every target names the session exactly" "$(check_targets)" "=$SESSION:"
}
server_row absent "" "" session ""
server_row live "live" "" none ""
server_row live-and-plain "live plain" "" none left
server_row plain-and-live "plain live" "" none left
server_row live-and-dead "live dead" "" none left
server_row plain "plain" "" window left
server_row two-plain "plain plain" "" window left
server_row lookalike "lookalike" "" window left
server_row dead "dead" "" window left
server_row dead-beside-other "dead" other window left
server_row absent-beside-other "" other session ""

echo "run: starts the server in a new window, marks its pane, and keeps the session's current window"
setup window
add_pane "$SESSION" plain sleep 30
add_pane "$SESSION" plain sleep 30
T set-option -g remain-on-exit on
write_claude 30
run_server 1
check_eq "still running at the deadline" "$STATUS" 124
check_eq "claude runs in ~/.dotfiles in the session, with each argument alone" \
  "$(claude_ran)" "$(expected_claude_ran "$SESSION")"
check_eq "only the new window's pane has the mark and closes on exit" \
  "$(T list-panes -s -t "=$SESSION:" -F "#{window_index}:#{$MARK}:#{remain-on-exit}" | paste -sd, -)" "0::on,1::on,2:1:off"
check_eq "the current window stays" "$(T display-message -p -t "=$SESSION:" '#{window_index}')" 0

# The user's tmux server sets remain-on-exit on, which would keep one dead window for each exit of the server.
echo "run: the server's pane closes when the server exits under a global remain-on-exit"
setup remain
add_pane holder plain sleep 30
T set-option -g remain-on-exit on
run_server 5
check_eq "exits 0 after the server exits" "$STATUS" 0
check_eq "one server started" "$(servers_started)" 1
check_eq "the session ends with the server" "$(sessions)" holder

# A copy that is killed must give up its lock, even while the tmux server that it started still runs.
echo "run: keeps running while the server lives, and a later copy waits for the same server"
setup alive
write_claude 30
POLL=0.25
run_server 2
check_eq "still running at the deadline" "$STATUS" 124
assert "checks more than once" test "$(tmux_calls list-panes)" -ge 2
assert "sleeps between checks" test "$(tmux_calls list-panes)" -le 12
run_server 1
check_eq "the later copy is still running at the deadline" "$STATUS" 124
assert "the later copy finds the server" grep -qF "already running" <<<"$OUT"
check_eq "one server started" "$(servers_started)" 1

echo "run: two copies started together start one server, and one of them exits 75"
setup race
add_pane "$SESSION" plain sleep 30
write_claude 1
for RUN in a- b-; do
  (invoke && echo 0 >"$STUB_STATE/${RUN}status" || echo $? >"$STUB_STATE/${RUN}status") &
done
wait
RUN=""
check_eq "one copy runs and the other exits 75" \
  "$(sort -n "$STUB_STATE/a-status" "$STUB_STATE/b-status" | paste -sd' ' -)" "0 75"
check_eq "one server started" "$(servers_started)" 1
check_eq "one new window" "$(tmux_calls new-window)" 1
assert "the copy that exits names the lock" grep -qF "holds $FAKE_HOME/.local/state" "$STUB_STATE/a-err" "$STUB_STATE/b-err"

echo "run: a lockf that cannot run fails the run and starts nothing"
setup lockf
LOCKF="$FAKE_HOME/no-lockf"
run_server 5
assert "exits non-zero" test "$STATUS" -ne 0
assert "does not report another copy" test "$STATUS" -ne 75
assert "error names lockf" grep -qF "$LOCKF cannot lock" <<<"$ERR"
check_eq "calls tmux for nothing" "$(line_count "$STUB_STATE/tmux.log")" 0

echo "run: finds a tmux that REMOTE_CONTROL_TMUX names without a folder"
setup bare
TMUX_BIN=tmux
RUN_PATH=$STUBS
run_server
check_eq "exits 0 after the server exits" "$STATUS" 0
check_eq "one server started" "$(servers_started)" 1

# tmux resolves a target that matches no session to the session of a client with that name.
echo "run: a session name that equals the name of a tmux client starts its own session"
setup client
add_pane other plain sleep 30
(sleep 10 | T -C attach-session -t "=other:" >/dev/null 2>&1) &
while [[ -z $(T list-clients -F '#{client_name}') ]]; do sleep 0.05; done
SESSION=$(T list-clients -F '#{client_name}')
check_eq "tmux reads the client's name as the other session" \
  "$(T display-message -p -t "=$SESSION:" '#{session_name}')" other
run_server
check_eq "exits 0 after the server exits" "$STATUS" 0
check_eq "one new session" "$(tmux_calls new-session)" 1
check_eq "the server runs in a session with the given name" "$(claude_ran)" "$(expected_claude_ran "$SESSION")"
check_eq "adds no window to the other session" "$(window_count other)" 1

# A tmux that cannot answer must not read as a session without a server.
#   $2: the kind of the session's one pane. $3: the tmux command that fails, or "missing" for a tmux that does not exist.
lookup_row() {
  local name=$1 kind=$2 fail=$3
  echo "run: session with a $kind pane, tmux $fail fails"
  setup "lookup-$name"
  add_pane "$SESSION" "$kind" sleep 30
  if [[ $fail == missing ]]; then TMUX_BIN="$FAKE_HOME/no-tmux"; else TMUX_FAIL=$fail; fi
  run_server 5
  assert "$name: exits non-zero" test "$STATUS" -ne 0
  assert "$name: is not left running" test "$STATUS" -ne 124
  assert "$name: reports an error" test -n "$ERR"
  check_eq "$name: starts no server" "$(servers_started)" 0
  check_eq "$name: adds no window" "$(window_count "$SESSION")" 1
}
lookup_row list-panes-live live list-panes
lookup_row list-panes-plain plain list-panes
lookup_row display-message-plain plain display-message
lookup_row missing-live live missing
lookup_row missing-plain plain missing

names=0
for name in "rc test $$" "rc_test-$$"; do
  echo "run: handles the session name '$name'"
  names=$((names + 1))
  setup "name-$names"
  SESSION=$name
  run_server
  check_eq "'$name': exits 0" "$STATUS" 0
  check_eq "'$name': the server's session has the whole name" "$(claude_ran)" "$(expected_claude_ran "$name")"
  check_eq "'$name': every target names the session exactly" "$(check_targets)" "=$SESSION:"
  check_eq "'$name': the session ends with the server" "$(sessions)" ""
done

# tmux does not read these names literally. It ends a session name at a colon, reads a leading $ as a session ID,
# expands #{...} in the name of a new session, and reads {end} as a window. tmux 3.4 replaces a period in the name of a
# new session with an underscore.
# shellcheck disable=SC2016 # The names are literal.
for name in 'rc:test' "rc.test.$$" '$0' 'hash#{pid}' '=rc' '-rc' '@1' '%1' 'rc{end}' 'rc;x' $'rc\nx'; do
  echo "run: refuses the session name '$name'"
  names=$((names + 1))
  setup "name-$names"
  SESSION=$name
  run_cmd
  check_eq "'$name': exits 64" "$STATUS" 64
  assert "'$name': error names the session" grep -qF -- "$name" <<<"$ERR"
  check_eq "'$name': calls tmux for nothing" "$(line_count "$STUB_STATE/tmux.log")" 0
done

# The pane of a tmux server that holds another account's CLAUDE_CONFIG_DIR must still run claude on the default login.
for start in session window; do
  for config in "" /secondary; do
    echo "run: the new $start runs claude with CLAUDE_CONFIG_DIR unset when tmux holds '${config:-nothing}'"
    setup "config-$start-${config:+set}"
    SERVER_CONFIG=$config
    if [[ $start == window ]]; then
      add_pane "$SESSION" plain sleep 30
    elif [[ -n $config ]]; then
      add_pane holder plain sleep 30
    fi
    if [[ -n $config ]]; then
      check_eq "$start, '$config': the tmux server holds the folder" \
        "$(T show-environment -g CLAUDE_CONFIG_DIR)" "CLAUDE_CONFIG_DIR=$config"
    fi
    run_server
    check_eq "$start, '$config': starts a $start" "$(tmux_calls "new-$start")" 1
    check_eq "$start, '$config': claude gets no config folder" "$(claude_ran)" "$(expected_claude_ran "$SESSION")"
  done
done

# tmux reports success before the pane runs its command, so the script checks the executables itself.
#   $2 and $3: what the caffeinate and claude paths name: ok, missing, dir (a folder), or noexec (a file without the
#   execute bit). $4: the kind of the session's pane before the run, or "" for no session.
missing_row() {
  local name=$1 caffeinate=$2 claude=$3 pane=$4
  echo "run: caffeinate $caffeinate, claude $claude, pane '$pane'"
  setup "missing-$name"
  [[ $caffeinate == ok ]] || CAFFEINATE="$FAKE_HOME/bad-caffeinate"
  [[ $claude == ok ]] || CLAUDE="$FAKE_HOME/bad-claude"
  case $caffeinate in dir) mkdir "$CAFFEINATE" ;; noexec) : >"$CAFFEINATE" ;; esac
  case $claude in dir) mkdir "$CLAUDE" ;; noexec) : >"$CLAUDE" ;; esac
  [[ -z $pane ]] || add_pane "$SESSION" "$pane" sleep "$([[ $pane == live ]] && echo 1 || echo 30)"
  run_server 5
  if [[ $pane == live ]]; then
    check_eq "$name: waits for the running server and exits 0" "$STATUS" 0
    check_eq "$name: no error" "$ERR" ""
  else
    assert "$name: exits non-zero" test "$STATUS" -ne 0
    check_eq "$name: error names caffeinate" "$(grep -cF "$CAFFEINATE is not executable" <<<"$ERR" || true)" \
      "$([[ $caffeinate == ok ]] && echo 0 || echo 1)"
    check_eq "$name: error names claude" "$(grep -cF "$CLAUDE is not executable" <<<"$ERR" || true)" \
      "$([[ $claude == ok ]] && echo 0 || echo 1)"
  fi
  check_eq "$name: starts nothing" "$(tmux_calls new-session) $(tmux_calls new-window)" "0 0"
}
missing_row claude ok missing ""
missing_row caffeinate missing ok ""
missing_row both missing missing ""
missing_row claude-window ok missing plain
missing_row claude-running ok missing live
missing_row claude-dir ok dir ""
missing_row caffeinate-dir dir ok ""
missing_row both-dir dir dir ""
missing_row claude-dir-window ok dir plain
missing_row claude-noexec ok noexec ""
missing_row caffeinate-noexec noexec ok ""
missing_row claude-dir-running ok dir live

echo "run: rejects an unknown command without starting a session"
setup usage
run_cmd frobnicate
assert "exits non-zero" test "$STATUS" -ne 0
check_eq "calls tmux for nothing" "$(line_count "$STUB_STATE/tmux.log")" 0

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

# A local step that fails must leave a loaded agent loaded.
#   $2: "link" makes the LaunchAgents folder read-only. "logs" removes the Logs folder and makes its parent read-only.
install_failure_row() {
  local name=$1 step=$2 locked
  echo "install: a failed $step step leaves the loaded agent alone"
  setup "install-failure-$name" linked
  run_cmd install
  : >"$STUB_STATE/launchctl.log"
  if [[ $step == link ]]; then
    locked="$FAKE_HOME/Library/LaunchAgents"
  else
    rmdir "$FAKE_HOME/Library/Logs"
    locked="$FAKE_HOME/Library"
  fi
  chmod 555 "$locked"
  run_cmd install
  chmod 755 "$locked"
  assert "$name: install fails" test "$STATUS" -ne 0
  check_eq "$name: reports no success" "$OUT" ""
  check_eq "$name: no launchctl call after print" \
    "$(awk '$2 != "print" { print $2 }' "$STUB_STATE/launchctl.log" | paste -sd' ' -)" ""
  check_eq "$name: agent still loaded" "$(loaded)" "$LABEL"
}
install_failure_row link link
install_failure_row logs logs

echo "guard: no run reached the real tmux, launchctl, caffeinate, or claude"
check_eq "no guard tool ran" "$(cat "$UNEXPECTED")" ""

print_results
