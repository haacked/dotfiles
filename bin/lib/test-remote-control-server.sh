#!/bin/bash
# Tests for bin/remote-control-server, which keeps the Claude Code Remote Control server running in a tmux session,
# and for the LaunchAgent that runs it at login.
#
# Every run uses a temporary HOME, a throwaway session name, a tmux stub, and a launchctl stub. The tmux stub records
# the command that new-session receives and never runs it, so no test starts caffeinate or claude. The suite runs the
# script only after it confirms that the script reads the variables that point it at the stubs.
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

# tmux: $STUB_STATE/sessions holds one "name<TAB>checks" line per session. checks is how many more has-session calls
# succeed before the session ends. -1 means that the session never ends.
cat >"$STUBS/tmux" <<'STUB'
#!/bin/bash
sessions="$STUB_STATE/sessions"
touch "$sessions"
printf '%s\n' "$*" >>"$STUB_STATE/tmux.log"

# Prints the session that target $1 names. As in tmux, a leading = accepts only an exact match. A bare name falls
# back to the one session whose name starts with it.
resolve() {
  local target=$1 exact="" name checks found="" count=0
  if [[ $target == =* ]]; then exact=1; target=${target#=}; fi
  target=${target%:}
  while IFS=$'\t' read -r name checks; do
    if [[ $name == "$target" ]]; then printf '%s\n' "$name"; return 0; fi
  done <"$sessions"
  [[ -z $exact ]] || return 1
  while IFS=$'\t' read -r name checks; do
    if [[ $name == "$target"* ]]; then found=$name; count=$((count + 1)); fi
  done <"$sessions"
  [[ $count -eq 1 ]] || return 1
  printf '%s\n' "$found"
}

# An empty $2 removes session $1.
set_checks() {
  awk -F'\t' -v OFS='\t' -v n="$1" -v c="$2" '$1 != n { print; next } c != "" { print $1, c }' "$sessions" >"$sessions.tmp"
  mv "$sessions.tmp" "$sessions"
}

while [[ ${1-} == -* ]]; do
  case $1 in -L | -S | -f) shift 2 ;; *) shift ;; esac
done
command=${1-}
shift || true
case $command in
  has-session | has)
    target=""
    while getopts t: opt; do
      if [[ $opt == t ]]; then target=$OPTARG; fi
    done
    printf '%s\n' "$target" >>"$STUB_STATE/has-session"
    name=$(resolve "$target") || exit 1
    checks=$(awk -F'\t' -v n="$name" '$1 == n { print $2 }' "$sessions")
    if [[ $checks == 0 ]]; then set_checks "$name" ""; exit 1; fi
    [[ $checks == -1 ]] || set_checks "$name" $((checks - 1))
    exit 0
    ;;
  new-session | new)
    detached=0 name="" dir=""
    while getopts AdDEPXc:e:f:F:n:s:t:x:y: opt; do
      case $opt in d) detached=1 ;; s) name=$OPTARG ;; c) dir=$OPTARG ;; esac
    done
    shift $((OPTIND - 1))
    [[ -n $dir ]] || dir=$PWD
    printf 'detached=%s\tname=%s\tdir=%s\n' "$detached" "$name" "$(cd "$dir" 2>/dev/null && pwd -P)" >>"$STUB_STATE/new-session"
    # tmux passes a single argument to sh -c and runs several arguments as they are. The stub records the words.
    if [[ $# -eq 1 ]]; then printf '%s' "$1" | xargs printf '%s\n'; else printf '%s\n' "$@"; fi >"$STUB_STATE/command"
    if resolve "=$name" >/dev/null; then echo "duplicate session: $name" >&2; exit 1; fi
    printf '%s\t%s\n' "$name" "${STUB_CHECKS:-2}" >>"$sessions"
    exit 0
    ;;
  *)
    echo "tmux $command $*" >>"$STUB_STATE/unexpected-tmux"
    exit 1
    ;;
esac
STUB

# launchctl: $STUB_STATE/loaded holds one loaded label per line.
cat >"$STUBS/launchctl" <<'STUB'
#!/bin/bash
echo "launchctl $*" >>"$STUB_STATE/launchctl.log"
case "$1" in
  print) grep -qxF "${2##*/}" "$STUB_STATE/loaded" ;;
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

# Builds a fake HOME named $1. With "linked" as $2, ~/.dotfiles links to this repo, as install needs. Otherwise
# ~/.dotfiles is an empty folder, so a script that starts the server in its own checkout fails the folder check.
setup() {
  FAKE_HOME="$TESTTMP/home-$1"
  STUB_STATE="$TESTTMP/state-$1"
  DEST="$FAKE_HOME/Library/LaunchAgents/$LABEL.plist"
  mkdir -p "$STUB_STATE" "$FAKE_HOME/Library/Logs" "$FAKE_HOME/.local/bin"
  : >"$STUB_STATE/loaded"
  : >"$STUB_STATE/sessions"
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
}

# An empty CAFFEINATE or CLAUDE leaves the matching variable unset, so the script uses its default.
invoke() {
  local run_env=(
    HOME="$FAKE_HOME" USER="${USER:-tester}" TMPDIR="$TESTTMP"
    TMUX_TMPDIR="$TESTTMP/tmux-tmpdir" PATH="$GUARD:/usr/bin:/bin:/usr/sbin:/sbin"
    STUB_STATE="$STUB_STATE" STUB_CHECKS="$STUB_CHECKS"
    REMOTE_CONTROL_SESSION="$SESSION" REMOTE_CONTROL_TMUX="$STUBS/tmux" REMOTE_CONTROL_POLL_SECONDS="$POLL"
    LAUNCHCTL="$STUBS/launchctl" LAUNCH_AGENTS="$FAKE_HOME/Library/LaunchAgents"
  )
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
}

line_count() { if [[ -f "$1" ]]; then wc -l <"$1" | tr -d ' '; else echo 0; fi; }
new_session_count() { line_count "$STUB_STATE/new-session"; }
has_session_count() { line_count "$STUB_STATE/has-session"; }
new_session_field() { cut -f"$1" "$STUB_STATE/new-session" | head -1 | cut -d= -f2-; }
session_command() { paste -sd' ' - <"$STUB_STATE/command"; }
sessions() { cut -f1 "$STUB_STATE/sessions" | paste -sd' ' -; }
# Prints each distinct has-session target without tmux's exact-match prefix.
has_session_targets() { sed -e 's/^=//' -e 's/:$//' "$STUB_STATE/has-session" | sort -u; }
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
  REMOTE_CONTROL_POLL_SECONDS LAUNCHCTL LAUNCH_AGENTS; do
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
check_eq "exits 0 after the session ends" "$STATUS" 0
check_eq "one new session" "$(new_session_count)" 1
check_eq "session is detached" "$(new_session_field 1)" 1
check_eq "session has the given name" "$(new_session_field 2)" "$SESSION"
check_eq "session starts in ~/.dotfiles" "$(new_session_field 3)" "$DOTFILES"
check_eq "session runs claude under caffeinate" "$(session_command)" \
  "$CAFFEINATE -i $CLAUDE remote-control --name dotfiles --spawn=same-dir"
check_eq "every check names the session" "$(has_session_targets)" "$SESSION"
check_eq "polls until the session ends" "$(sessions)" ""
assert "log names the session" grep -qF "$SESSION" <<<"$OUT"

echo "run: uses /usr/bin/caffeinate and \$HOME/.local/bin/claude by default"
setup defaults
CAFFEINATE=""
CLAUDE=""
run_server
check_eq "exits 0" "$STATUS" 0
check_eq "session command" "$(session_command)" \
  "/usr/bin/caffeinate -i $FAKE_HOME/.local/bin/claude remote-control --name dotfiles --spawn=same-dir"

echo "run: leaves a running session alone and waits until it ends"
setup existing
printf '%s\t3\n' "$SESSION" >"$STUB_STATE/sessions"
run_server
check_eq "exits 0 after the session ends" "$STATUS" 0
check_eq "no new session" "$(new_session_count)" 0
check_eq "polls until the session ends" "$(sessions)" ""
assert "checks at least four times" test "$(has_session_count)" -ge 4

echo "run: keeps running while the session lives and sleeps between checks"
setup alive
printf '%s\t-1\n' "$SESSION" >"$STUB_STATE/sessions"
POLL=0.25
run_server 1
check_eq "still running at the deadline" "$STATUS" 124
assert "checks more than once" test "$(has_session_count)" -ge 2
assert "sleeps between checks" test "$(has_session_count)" -le 10

echo "run: matches the session name exactly"
setup prefix
other="$SESSION-other"
printf '%s\t-1\n' "$other" >"$STUB_STATE/sessions"
STUB_CHECKS=1
run_server 5
check_eq "exits after its own session ends when $other runs" "$STATUS" 0
check_eq "starts its own session when $other runs" "$(new_session_field 2)" "$SESSION"
check_eq "leaves $other alone" "$(sessions)" "$other"

echo "run: handles a session name with a space"
setup spaced
SESSION="rc test $$"
run_server
check_eq "exits 0" "$STATUS" 0
check_eq "session has the whole name" "$(new_session_field 2)" "$SESSION"
check_eq "every check names the session" "$(has_session_targets)" "$SESSION"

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

echo "guard: no run reached the real tmux, launchctl, caffeinate, or claude"
check_eq "no guard tool ran" "$(cat "$UNEXPECTED")" ""

print_results
