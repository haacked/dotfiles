#!/bin/bash
# Tests for bin/claude-memory-history, which keeps a local Git history of the memory folders under
# ~/.claude/projects. Every test runs against a temporary HOME. A launchctl stub stands in for launchd.
#
# Usage: test-claude-memory-history.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$SCRIPT_DIR/../claude-memory-history"
PLIST="$SCRIPT_DIR/../../macos/LaunchAgents/com.haacked.claude-memory-history.plist"

# shellcheck source=bin/lib/test-helpers.sh
source "$SCRIPT_DIR/test-helpers.sh"

TESTTMP=$(mktemp -d)
trap 'rm -rf "$TESTTMP"' EXIT
TESTTMP=$(cd "$TESTTMP" && pwd -P)

# The real XDG git config would otherwise apply on top of the fake HOME's.
unset XDG_CONFIG_HOME GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

STUBS="$TESTTMP/stubs"
mkdir -p "$STUBS"
# launchctl: $STUB_STATE/loaded holds one loaded label per line.
cat >"$STUBS/launchctl" <<'STUB'
#!/bin/bash
echo "launchctl $*" >>"$STUB_STATE/log"
case "$1" in
  print) grep -qxF "${2##*/}" "$STUB_STATE/loaded" ;;
  bootout) grep -vxF "${2##*/}" "$STUB_STATE/loaded" >"$STUB_STATE/loaded.tmp" || true
    mv "$STUB_STATE/loaded.tmp" "$STUB_STATE/loaded" ;;
  bootstrap) basename "$3" .plist >>"$STUB_STATE/loaded" ;;
esac
STUB
# A hook that fails. It stands in for a global or system config whose hooks a snapshot must not run.
# update-ref runs the reference-transaction hook, the only hook a snapshot can reach.
mkdir -p "$STUBS/hooks"
cat >"$STUBS/hooks/reference-transaction" <<'STUB'
#!/bin/bash
echo "unexpected call: $0 $*" >&2
exit 1
STUB
# git: runs the real git, except that $GIT_STUB_MODE changes one step of a snapshot.
#   touch-memory: update-index changes a memory file and fails, as a session writing during the read would.
#   rewrite-memory: update-index succeeds, then a memory file changes, as a rewrite after git's lstat would.
#   move-head: update-ref first moves HEAD, as a git command run by hand during the snapshot would.
#   swap-memory: update-index first replaces a memory folder with a folder prepared earlier.
#   overlap: a second snapshot runs to its end right after update-ref.
mkdir -p "$STUBS/git-stub"
REAL_GIT=$(command -v git)
export REAL_GIT
cat >"$STUBS/git-stub/git" <<'STUB'
#!/bin/bash
case "$GIT_STUB_MODE $*" in
  touch-memory*update-index*) touch "$PROJECTS/-repo/memory/fact.md"; exit 128 ;;
  rewrite-memory*update-index*)
    "$REAL_GIT" "$@" || exit
    echo "rewritten" >"$PROJECTS/-repo/memory/fact.md"
    exit 0 ;;
  move-head*update-ref*)
    moved=$("$REAL_GIT" -C "$PROJECTS" commit-tree -p HEAD -m moved "$("$REAL_GIT" -C "$PROJECTS" rev-parse 'HEAD^{tree}')")
    "$REAL_GIT" -C "$PROJECTS" update-ref HEAD "$moved" ;;
  swap-memory*update-index*)
    mv "$PROJECTS/-repo/memory" "$PROJECTS/-repo/memory.old"
    mv "$PROJECTS/-repo/prepared" "$PROJECTS/-repo/memory" ;;
  overlap*update-ref*)
    "$REAL_GIT" "$@" || exit
    echo "second" >"$PROJECTS/-repo/memory/fact.md"
    GIT_STUB_MODE="" "$BIN" snapshot >/dev/null
    exit 0 ;;
esac
exec "$REAL_GIT" "$@"
STUB
chmod +x "$STUBS"/launchctl "$STUBS"/hooks/* "$STUBS"/git-stub/git

# Builds a fake HOME named $1 whose projects folder holds memory, transcripts, tool results, and Finder
# litter, plus a git config that runs a failing hook. The script must ignore it as both global and system config.
setup() {
  FAKE_HOME="$TESTTMP/home-$1"
  PROJECTS="$FAKE_HOME/.claude/projects"
  STUB_STATE="$TESTTMP/state-$1"
  DEST="$FAKE_HOME/Library/LaunchAgents/com.haacked.claude-memory-history.plist"
  rm -rf "$FAKE_HOME" "$STUB_STATE"
  mkdir -p "$STUB_STATE" "$PROJECTS/-repo/memory/sub" "$PROJECTS/-repo/abc/tool-results" "$PROJECTS/-/memory" "$PROJECTS/-other/memory"
  : >"$STUB_STATE/loaded"
  ln -s "$(cd "$SCRIPT_DIR/../.." && pwd)" "$FAKE_HOME/.dotfiles"
  echo '{"type":"user"}' >"$PROJECTS/-repo/abc.jsonl"
  echo "result" >"$PROJECTS/-repo/abc/tool-results/x.txt"
  echo "# Memory" >"$PROJECTS/-repo/memory/MEMORY.md"
  echo "fact" >"$PROJECTS/-repo/memory/fact.md"
  echo "nested" >"$PROJECTS/-repo/memory/sub/x.md"
  echo "# Other" >"$PROJECTS/-other/memory/MEMORY.md"
  echo '{"type":"user"}' >"$PROJECTS/-/root.jsonl"
  echo "# Root" >"$PROJECTS/-/memory/MEMORY.md"
  echo "stray" >"$PROJECTS/stray.txt"
  : >"$PROJECTS/.DS_Store"
  : >"$PROJECTS/-repo/.DS_Store"
  : >"$PROJECTS/-repo/memory/.DS_Store"
  cat >"$FAKE_HOME/.gitconfig" <<EOF
[user]
  name = Global User
  email = global@example.com
[core]
  hooksPath = $STUBS/hooks
EOF
  export STUB_STATE PROJECTS BIN
}

# The decoy GIT_DIR and the system config check that the script ignores both.
run() {
  OUT=$(env HOME="$FAKE_HOME" GIT_DIR="$TESTTMP/decoy.git" GIT_CONFIG_SYSTEM="$FAKE_HOME/.gitconfig" LAUNCHCTL="$STUBS/launchctl" LAUNCH_AGENTS="$FAKE_HOME/Library/LaunchAgents" \
    "$BIN" "$@" 2>"$TESTTMP/stderr") && STATUS=0 || STATUS=$?
  ERR=$(cat "$TESTTMP/stderr")
}

g() { HOME="$FAKE_HOME" git -C "$PROJECTS" "$@"; }
commit_count() { g rev-list --count HEAD; }
tracked() { g ls-tree -r --name-only HEAD | tr '\n' ' '; }
loaded() { cat "$STUB_STATE/loaded"; }

EXPECTED_TRACKED="-/memory/MEMORY.md -other/memory/MEMORY.md -repo/memory/MEMORY.md -repo/memory/fact.md -repo/memory/sub/x.md "

echo "init: tracks exactly the memory files"
setup init
run init
check_eq "init exits 0" "$STATUS" 0
check_eq "tracked set" "$(tracked)" "$EXPECTED_TRACKED"
check_eq "one commit" "$(commit_count)" 1
check_eq "working tree is clean" "$(g status --porcelain)" ""
check_eq "commit author is local" "$(g log -1 --format='%an <%ae>')" "Claude memory snapshot <claude-memory-history@localhost>"
check_eq "no remote" "$(g remote)" ""

echo "init: a second run changes nothing"
run init
check_eq "second init exits 0" "$STATUS" 0
check_eq "still one commit" "$(commit_count)" 1

echo "init: refuses a missing projects folder"
setup missing
rm -rf "$PROJECTS"
run init
check_eq "init fails" "$STATUS" 1
assert "error names the folder" grep -q "$PROJECTS" <<<"$ERR"
assert_not "creates no folder" test -e "$PROJECTS"

echo "init: refuses a repo it did not create"
setup foreign
g -c core.hooksPath=/dev/null init -q
g -c core.hooksPath=/dev/null commit -q --allow-empty -m foreign
run init
check_eq "init fails" "$STATUS" 1
check_eq "changes no config" "$(g config --local --get user.name || true)" ""
run snapshot
check_eq "snapshot fails" "$STATUS" 1
check_eq "foreign repo keeps its one commit" "$(commit_count)" 1

echo "snapshot: refuses before init"
setup noinit
run snapshot
check_eq "snapshot fails" "$STATUS" 1
assert "error says to run init" grep -q "init" <<<"$ERR"
assert_not "creates no repo" test -e "$PROJECTS/.git"

echo "snapshot: does not write to an enclosing repo"
setup enclosing
HOME="$FAKE_HOME" git -C "$FAKE_HOME" -c core.hooksPath=/dev/null init -q
HOME="$FAKE_HOME" git -C "$FAKE_HOME" config claude-memory-history.managed true
run snapshot
check_eq "snapshot fails" "$STATUS" 1
assert_not "enclosing repo gets no commit" env HOME="$FAKE_HOME" git -C "$FAKE_HOME" rev-parse -q --verify HEAD

echo "snapshot: commits nothing when nothing changed"
setup unchanged
run init
run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
check_eq "still one commit" "$(commit_count)" 1

echo "snapshot: records additions, edits, and deletions in memory only"
setup changes
run init
echo "new" >"$PROJECTS/-repo/memory/new.md"
echo "changed" >"$PROJECTS/-repo/memory/fact.md"
rm "$PROJECTS/-other/memory/MEMORY.md"
mkdir -p "$PROJECTS/-fresh/memory" "$PROJECTS/-fresh/def"
echo "# Fresh" >"$PROJECTS/-fresh/memory/MEMORY.md"
echo '{}' >"$PROJECTS/-fresh/def.jsonl"
echo "result" >"$PROJECTS/-fresh/def/out.txt"
run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
check_eq "two commits" "$(commit_count)" 2
check_eq "tracked set" "$(tracked)" "-/memory/MEMORY.md -fresh/memory/MEMORY.md -repo/memory/MEMORY.md -repo/memory/fact.md -repo/memory/new.md -repo/memory/sub/x.md "
check_eq "edit recorded" "$(g show HEAD:-repo/memory/fact.md)" changed
check_eq "working tree is clean" "$(g status --porcelain)" ""
assert "commit message lists the deletion" grep -q "D.*-other/memory/MEMORY.md" <<<"$(g log -1 --format=%B)"

echo "snapshot: never commits a file outside memory"
setup leak
run init
printf '!abc.jsonl\n*\n' >"$PROJECTS/-repo/.gitignore"
printf '!*\n' >"$PROJECTS/.gitignore"
printf '!/*/*\n' >>"$PROJECTS/.git/info/exclude"
g add -f -- -repo/abc/tool-results/x.txt
echo "new" >"$PROJECTS/-repo/memory/new.md"
run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
check_eq "tracked set" "$(tracked)" "-/memory/MEMORY.md -other/memory/MEMORY.md -repo/memory/MEMORY.md -repo/memory/fact.md -repo/memory/new.md -repo/memory/sub/x.md "

echo "snapshot: drops a file outside memory that a commit made by hand holds"
setup leak-committed
run init
g add -f -- -repo/abc.jsonl
g -c core.hooksPath=/dev/null commit -q -m "by hand"
echo "new" >"$PROJECTS/-repo/memory/new.md"
run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
check_eq "tracked set" "$(tracked)" "-/memory/MEMORY.md -other/memory/MEMORY.md -repo/memory/MEMORY.md -repo/memory/fact.md -repo/memory/new.md -repo/memory/sub/x.md "

echo "snapshot: records a file replaced by a folder and a folder replaced by a file"
setup replace
echo "topic" >"$PROJECTS/-repo/memory/topic"
run init
rm "$PROJECTS/-repo/memory/topic"
mkdir "$PROJECTS/-repo/memory/topic"
echo "note" >"$PROJECTS/-repo/memory/topic/note.md"
rm -r "$PROJECTS/-repo/memory/sub"
echo "flat" >"$PROJECTS/-repo/memory/sub"
run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
check_eq "file inside the new folder recorded" "$(g show HEAD:-repo/memory/topic/note.md)" note
check_eq "file that replaced the folder recorded" "$(g show HEAD:-repo/memory/sub)" flat
check_eq "working tree is clean" "$(g status --porcelain)" ""

echo "snapshot: records a rename that changes only the case of a name"
setup case
run init
if [[ -e "$PROJECTS/-REPO" ]]; then
  mv "$PROJECTS/-repo/memory/fact.md" "$PROJECTS/-repo/memory/FACT.md"
  run snapshot
  check_eq "snapshot exits 0" "$STATUS" 0
  check_eq "tracked set" "$(tracked)" "-/memory/MEMORY.md -other/memory/MEMORY.md -repo/memory/FACT.md -repo/memory/MEMORY.md -repo/memory/sub/x.md "
fi

echo "snapshot: commits more changed paths than one argument can hold"
setup many
long=$(printf '%0220d' 0)
mkdir -p "$PROJECTS/-repo/memory/$long/$long/$long"
for ((n = 1; n <= 1600; n++)); do
  : >"$PROJECTS/-repo/memory/$long/$long/$long/$n.md"
done
run init
check_eq "init exits 0" "$STATUS" 0
check_eq "one commit" "$(commit_count)" 1
check_eq "every file recorded" "$(g ls-tree -r --name-only HEAD | grep -c "$long")" 1600

echo "snapshot: keeps a change staged by hand when it commits nothing"
setup staged
run init
echo "staged" >"$PROJECTS/-repo/memory/fact.md"
g add -- -repo/memory/fact.md
echo "fact" >"$PROJECTS/-repo/memory/fact.md"
run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
check_eq "still one commit" "$(commit_count)" 1
check_eq "staged version kept" "$(g show :-repo/memory/fact.md)" staged

echo "snapshot: keeps the index of a snapshot that finished after its own commit"
setup overlap
run init
echo "first" >"$PROJECTS/-repo/memory/fact.md"
PATH="$STUBS/git-stub:$PATH" GIT_STUB_MODE=overlap run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
check_eq "three commits" "$(commit_count)" 3
check_eq "HEAD holds the later snapshot" "$(g show HEAD:-repo/memory/fact.md)" second
check_eq "index matches HEAD" "$(g status --porcelain)" ""

echo "snapshot: commits while another git process holds the index lock"
setup lock
run init
echo "new" >"$PROJECTS/-repo/memory/new.md"
: >"$PROJECTS/.git/index.lock"
run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
check_eq "new commit" "$(commit_count)" 2
assert "says it committed" grep -q "Committed" <<<"$OUT"
assert "leaves the lock in place" test -e "$PROJECTS/.git/index.lock"

echo "snapshot: waits for another git command to release a ref lock"
setup reflock
run init
echo "new" >"$PROJECTS/-repo/memory/new.md"
: >"$PROJECTS/.git/refs/heads/main.lock"
(sleep 1 && rm "$PROJECTS/.git/refs/heads/main.lock") &
run snapshot
wait
check_eq "snapshot exits 0" "$STATUS" 0
check_eq "new commit" "$(commit_count)" 2

echo "snapshot: fails on a stale ref lock"
setup stale
run init
echo "new" >"$PROJECTS/-repo/memory/new.md"
: >"$PROJECTS/.git/refs/heads/main.lock"
touch -t 202001010000 "$PROJECTS/.git/refs/heads/main.lock"
run snapshot
check_eq "snapshot fails" "$STATUS" 1
assert "error names the lock" grep -q "main.lock" <<<"$ERR"
check_eq "no new commit" "$(commit_count)" 1

echo "snapshot: skips when another git command moves HEAD"
setup moved
run init
echo "new" >"$PROJECTS/-repo/memory/new.md"
PATH="$STUBS/git-stub:$PATH" GIT_STUB_MODE=move-head run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
assert "says it skipped" grep -q "Skipped" <<<"$OUT"
check_eq "HEAD keeps the other commit" "$(g log -1 --format=%s)" moved

echo "snapshot: skips when a memory file changes after staging read it"
setup rewritten
run init
echo "new" >"$PROJECTS/-repo/memory/new.md"
PATH="$STUBS/git-stub:$PATH" GIT_STUB_MODE=rewrite-memory run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
assert "says it skipped" grep -q "Skipped" <<<"$OUT"
check_eq "no new commit" "$(commit_count)" 1
run snapshot
check_eq "next snapshot exits 0" "$STATUS" 0
check_eq "next snapshot records the rewrite" "$(g show HEAD:-repo/memory/fact.md)" rewritten

echo "snapshot: skips when a memory folder is replaced after staging listed it"
setup swapped
run init
mkdir "$PROJECTS/-repo/prepared"
echo "new" >"$PROJECTS/-repo/prepared/new.md"
touch -t 202001010000 "$PROJECTS/-repo/prepared/new.md" "$PROJECTS/-repo/prepared"
PATH="$STUBS/git-stub:$PATH" GIT_STUB_MODE=swap-memory run snapshot
check_eq "snapshot exits 0" "$STATUS" 0
assert "says it skipped" grep -q "Skipped" <<<"$OUT"
check_eq "no new commit" "$(commit_count)" 1
run snapshot
check_eq "next snapshot exits 0" "$STATUS" 0
check_eq "next snapshot records the new folder" "$(g ls-tree -r --name-only HEAD -- -repo | tr '\n' ' ')" "-repo/memory/new.md "

echo "snapshot: tolerates a concurrent writer"
setup concurrent
run init
# The writer deletes and recreates 50 files until the snapshots finish, so a snapshot often finds a file
# gone between listing the folder and reading the file.
(
  i=0
  while [[ ! -e "$TESTTMP/stop" ]]; do
    i=$((i + 1))
    rm -f "$PROJECTS"/-repo/memory/churn-*.md
    for ((n = 1; n <= 50; n++)); do
      echo "$i" >"$PROJECTS/-repo/memory/churn-$n.md"
    done
  done
) &
writer=$!
statuses=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  run snapshot
  statuses+="$STATUS"
done
touch "$TESTTMP/stop"
wait "$writer"
check_eq "every snapshot exits 0" "$statuses" 0000000000
run snapshot
check_eq "the final content is recorded" "$(g show HEAD:-repo/memory/churn-50.md)" "$(cat "$PROJECTS/-repo/memory/churn-50.md")"
check_eq "working tree is clean" "$(g status --porcelain)" ""

echo "snapshot: fails on a memory file it cannot read"
setup unreadable
run init
echo "secret" >"$PROJECTS/-repo/memory/locked.md"
chmod 000 "$PROJECTS/-repo/memory/locked.md"
touch -t 202001010000 "$PROJECTS/-repo/memory/locked.md" "$PROJECTS/-repo/memory"
if [[ $EUID -ne 0 ]]; then
  run snapshot
  check_eq "snapshot fails" "$STATUS" 1
  assert "error names the file" grep -q "locked.md" <<<"$ERR"
  check_eq "no new commit" "$(commit_count)" 1
fi
chmod 644 "$PROJECTS/-repo/memory/locked.md"

echo "snapshot: fails on a memory folder it cannot read"
setup unreadable-dir
run init
mkdir "$PROJECTS/-repo/memory/private"
echo "note" >"$PROJECTS/-repo/memory/private/note.md"
for dir in private sub; do
  chmod 000 "$PROJECTS/-repo/memory/$dir"
  touch -t 202001010000 "$PROJECTS/-repo/memory/$dir" "$PROJECTS/-repo/memory"
  if [[ $EUID -ne 0 ]]; then
    run snapshot
    check_eq "snapshot fails on $dir" "$STATUS" 1
    assert "error names $dir" grep -q "memory/$dir" <<<"$ERR"
    check_eq "no new commit" "$(commit_count)" 1
  fi
  chmod 755 "$PROJECTS/-repo/memory/$dir"
  rm -rf "$PROJECTS/-repo/memory/private"
done

echo "install: initializes, links the agent, and loads it"
setup install
run install
check_eq "install exits 0" "$STATUS" 0
check_eq "repo initialized" "$(tracked)" "$EXPECTED_TRACKED"
assert "plist is a link" test -L "$DEST"
check_eq "link points at the repo plist" "$(readlink -f "$DEST")" "$(readlink -f "$PLIST")"
check_eq "agent loaded once" "$(loaded)" com.haacked.claude-memory-history
run install
check_eq "second install exits 0" "$STATUS" 0
check_eq "agent still loaded once" "$(loaded)" com.haacked.claude-memory-history
assert "second install unloads before loading" grep -q "bootout" "$STUB_STATE/log"

echo "install: loads the agent when its first snapshot skips"
setup install-skip
PATH="$STUBS/git-stub:$PATH" GIT_STUB_MODE=touch-memory run install
check_eq "install exits 0" "$STATUS" 0
assert "says it skipped" grep -q "Skipped" <<<"$OUT"
check_eq "agent loaded" "$(loaded)" com.haacked.claude-memory-history

echo "install: refuses when ~/.dotfiles has no plist"
setup install-nodotfiles
rm "$FAKE_HOME/.dotfiles"
run install
check_eq "install fails" "$STATUS" 1
assert "error names the plist" grep -q ".dotfiles/macos/LaunchAgents" <<<"$ERR"
assert_not "creates no repo" test -e "$PROJECTS/.git"
check_eq "agent not loaded" "$(loaded)" ""

echo "install: refuses to replace a regular file"
setup install-file
mkdir -p "$(dirname "$DEST")"
echo mine >"$DEST"
run install
check_eq "install fails" "$STATUS" 1
check_eq "file kept" "$(cat "$DEST")" mine
check_eq "agent not loaded" "$(loaded)" ""

echo "uninstall: unloads and unlinks the agent and keeps the history"
setup uninstall
run install
run uninstall
check_eq "uninstall exits 0" "$STATUS" 0
assert_not "plist link removed" test -e "$DEST"
check_eq "agent unloaded" "$(loaded)" ""
check_eq "history kept" "$(commit_count)" 1

echo "usage: rejects an unknown command"
setup usage
run frobnicate
check_eq "exits 2" "$STATUS" 2

echo "plist: runs snapshot hourly"
if command -v plutil >/dev/null; then
  assert "plist is valid" plutil -lint -s "$PLIST"
fi
assert "plist runs snapshot" grep -q "claude-memory-history\" snapshot" "$PLIST"
check_eq "plist runs at minute 17" "$(grep -A1 -F '<key>Minute</key>' "$PLIST" | grep -cF '<integer>17</integer>')" 1

print_results
