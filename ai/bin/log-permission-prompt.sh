#!/usr/bin/env bash
# Claude Code PermissionRequest hook that records each permission prompt Phil
# sees. bin/claude-interventions counts the records.
#
# PermissionRequest fires only when a call is about to prompt. A call that an
# allow rule or auto mode approves does not fire it.
#
# Writes one JSON object per line to $PERMISSION_PROMPT_LOG (default
# ~/.local/state/permission-prompts/prompts.jsonl). A record holds the time,
# repo, session ID, account, permission mode, tool name, and for Bash the name
# of the first program after any leading `cd`. It never holds the command, its
# arguments, or any other tool input, because those can hold secrets.
#
# Best-effort by contract: every path exits 0 and prints nothing. Claude Code
# reads this event's stdout as a permission decision.

set -uo pipefail
exec 2> /dev/null

# A print-mode run fires this event too, but nobody sees a prompt there.
[ "${CLAUDE_CODE_SESSION_ATTENDED:-1}" != "0" ] || exit 0
command -v jq > /dev/null || exit 0

INPUT=$(cat)

# The word is the first one after any leading `cd <folder>` that ends in `&&`,
# `;`, or a newline, because an agent often starts a command that way. It must
# end at whitespace, a separator, or the end of the command, so an assignment
# such as TOKEN=x or a quoted word yields nothing.
# The unit separator keeps empty fields apart, which a tab in IFS would not.
IFS=$'\x1f' read -r event tool word cwd < <(
    printf '%s' "$INPUT" | jq -r '
        [ .hook_event_name // "",
          .tool_name // "",
          (if .tool_name == "Bash"
           then ((.tool_input.command // "") | capture("^\\s*(cd\\s+[^\\s;|&]+[ \\t]*(&&|;|\\n)\\s*)*(?<w>[A-Za-z0-9_.+/~-]+)(?=[\\s;|&]|$)").w) // ""
           else "" end),
          .cwd // ""
        ] | join("\u001f")'
)

[ "${event:-}" = "PermissionRequest" ] && [ -n "$tool" ] || exit 0
# The transcripts already record every question prompt.
[ "$tool" != "AskUserQuestion" ] || exit 0

repo=""
if [ -n "$cwd" ] && cd "$cwd"; then
    # shellcheck source=../helpers/repo-context.sh
    . "${BASH_SOURCE[0]%/*}/../helpers/repo-context.sh" && derive_org_repo && repo="${REPO_ORG}/${REPO_REPO}"
fi

# Only a word that names a real program or a builtin such as `cd` is recorded.
# Any other word could be part of a secret.
program=""
case "$word" in
    "") ;;
    */*)
        path="${word/#\~\//$HOME/}"
        [ -f "$path" ] && [ -x "$path" ] && program="${word##*/}"
        ;;
    *) case "$(type -t -- "$word")" in file | builtin) program="$word" ;; esac ;;
esac

account="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
account="${account%/}"
log_file="${PERMISSION_PROMPT_LOG:-$HOME/.local/state/permission-prompts/prompts.jsonl}"

umask 077
[ -d "${log_file%/*}" ] || mkdir -p "${log_file%/*}" || exit 0
printf '%s' "$INPUT" | jq -c \
    --arg repo "$repo" \
    --arg account "${account##*/}" \
    --arg program "$program" \
    '{ts: (now | todate), repo: $repo, session: (.session_id // ""), account: $account,
      mode: (.permission_mode // ""), tool: .tool_name}
     + (if $program == "" then {} else {program: $program} end)' \
    >> "$log_file"

exit 0
