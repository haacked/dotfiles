#!/bin/sh
# PreToolUse hook for bin/daily-brief-run and bin/slack-digest-run.
#
# Usage: daily-brief-tool-gate.sh <allowed-tool>...
#
# The hook lets the session call the tools named in its arguments and blocks
# every other tool. Exit status 2 blocks the call. Claude Code lets a call
# through when the hook fails in any other way. So every path that does not
# name an allowed tool exits 2.

tool=$(jq -r '.tool_name // empty' 2>/dev/null) || exit 2
if [ -n "$tool" ]; then
  for allowed in "$@"; do
    [ "$tool" = "$allowed" ] && exit 0
  done
fi
echo "This session may call only $*; ${tool:-an unnamed tool} is blocked." >&2
exit 2
