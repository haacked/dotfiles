#!/bin/sh

export ZSH=$HOME/.dotfiles

# Source helper functions
. $ZSH/ai/helpers/output.sh
. $ZSH/ai/helpers/json-settings.sh

info "Configuring MCP permissions…"

SETTINGS_FILE="$HOME/.claude/settings.json"

# Define comprehensive MCP permissions configuration
# Auto-approve safe read-only operations while requiring approval for write/dangerous operations
PERMISSIONS_CONFIG=$(cat <<'EOF'
{
  "permissions": {
    "allow": [
      "mcp__github__get_file_contents",
      "mcp__github__get_issue",
      "mcp__github__get_pull_request",
      "mcp__github__get_pull_request_comments",
      "mcp__github__get_pull_request_files",
      "mcp__github__get_pull_request_reviews",
      "mcp__github__get_pull_request_status",
      "mcp__github__list_commits",
      "mcp__github__list_issues",
      "mcp__github__list_pull_requests",
      "mcp__github__search_code",
      "mcp__github__search_issues",
      "mcp__github__search_repositories",
      "mcp__github__search_users",
      "mcp__posthog-db__*",
      "mcp__chrome-devtools__*",
      "mcp__grafana__list_datasources",
      "mcp__grafana__query_prometheus",
      "WebFetch(domain:*)",
      "WebSearch",
      "Fetch(*)",
      "Read(/tmp/**)",
      "Read(~/.claude/**)",
      "Read(//Users/haacked/dev/**)",
      "Bash([ -d :*)",
      "Bash([ -e :*)",
      "Bash([ -f :*)",
      "Bash(test -d :*)",
      "Bash(test -e :*)",
      "Bash(test -f :*)",
      "Bash(ai/bin/*)",
      "Bash(./ai/bin/*)",
      "Bash(bin/fmt:*)",
      "Bash(./bin/fmt:*)",
      "Bash(bin/ruff.sh:*)",
      "Bash(./bin/ruff.sh:*)",
      "Bash(~/.claude/bin/*)",
      "Bash(~/.claude/skills/*)",
      "Bash(~/.dotfiles/ai/skills/*)",
      "Bash(awk:*)",
      "Bash(brew info:*)",
      "Bash(brew list:*)",
      "Bash(cargo :*)",
      "Bash(cat:*)",
      "Bash(chmod:*)",
      "Bash(docker compose:*)",
      "Bash(docker network:*)",
      "Bash(echo:*)",
      "Bash(flox activate:*)",
      "Bash(gawk:*)",
      "Bash(gh auth status:*)",
      "Bash(gh issue list:*)",
      "Bash(gh issue view:*)",
      "Bash(gh pr checks:*)",
      "Bash(gh pr checkout:*)",
      "Bash(gh pr create:*)",
      "Bash(gh pr diff:*)",
      "Bash(gh pr list:*)",
      "Bash(gh pr status:*)",
      "Bash(gh pr view:*)",
      "Bash(gh release list:*)",
      "Bash(gh release view:*)",
      "Bash(gh repo clone:*)",
      "Bash(gh repo fork:*)",
      "Bash(gh repo list:*)",
      "Bash(gh repo view:*)",
      "Bash(gh run list:*)",
      "Bash(gh run view:*)",
      "Bash(gh run watch:*)",
      "Bash(gh search:*)",
      "Bash(gh status:*)",
      "Bash(gh workflow list:*)",
      "Bash(gh workflow view:*)",
      "Bash(git --version:*)",
      "Bash(git add:*)",
      "Bash(git blame:*)",
      "Bash(git branch:*)",
      "Bash(git check-ignore:*)",
      "Bash(git cherry-pick:*)",
      "Bash(git commit:*)",
      "Bash(git config:*)",
      "Bash(git diff:*)",
      "Bash(git fetch:*)",
      "Bash(git log:*)",
      "Bash(git merge:*)",
      "Bash(git pull:*)",
      "Bash(git rebase:*)",
      "Bash(git reflog:*)",
      "Bash(git remote:*)",
      "Bash(git rev-list:*)",
      "Bash(git rev-parse:*)",
      "Bash(git shortlog:*)",
      "Bash(git show:*)",
      "Bash(git stash apply:*)",
      "Bash(git stash list:*)",
      "Bash(git stash push:*)",
      "Bash(git stash show:*)",
      "Bash(git switch:*)",
      "Bash(git tag:*)",
      "Bash(git worktree add:*)",
      "Bash(git worktree list:*)",
      "Bash(grep:*)",
      "Bash(head:*)",
      "Bash(ln:*)",
      "Bash(ls:*)",
      "Bash(markdownlint:*)",
      "Bash(mypy --version && mypy -p posthog | mypy-baseline filter:*)",
      "Bash(mypy:*)",
      "Bash(npm:*)",
      "Bash(openssl:*)",
      "Bash(pbcopy:*)",
      "Bash(pip:*)",
      "Bash(pip3:*)",
      "Bash(pnpm:*)",
      "Bash(pyenv:*)",
      "Bash(pytest:*)",
      "Bash(python -m mypy:*)",
      "Bash(python -m pytest:*)",
      "Bash(rg:*)",
      "Bash(ruff:*)",
      "Bash(sb ls:*)",
      "Bash(sb summary:*)",
      "Bash(sed:*)",
      "Bash(snob:*)",
      "Bash(sort:*)",
      "Bash(swift:*)",
      "Bash(tail:*)",
      "Bash(tmux:*)",
      "Bash(wc:*)",
      "Bash(which:*)",
      "Bash(xattr:*)"
    ]
  },
  "autoMode": {
    "allow": [
      "$defaults",
      "Local shell or script processing (jq, python, grep, cut, awk, cat, head, wc) of files that an earlier, already-approved posthog-cli, hog, or execute-sql call against production wrote to disk. For example, building a --keep-ids-file from a saved query result. The production read already happened, so reading that local file back is not a new production access."
    ],
    "environment": [
      "$defaults",
      "**Organization**: PostHog (github.com/PostHog). The user is an engineer there and also maintains personal projects under github.com/haacked.",
      "**Primary use of Claude Code**: software development in PostHog repositories (the main app, the feature flags service, the SDKs, infrastructure config, and docs) and in the user's personal repositories.",
      "**Source control**: The user works in repositories owned by github.com/PostHog and github.com/haacked, often in several during one session. This entry replaces the default Source control entry. It does not clear any content for a public repository.",
      "**Repository visibility**: Mixed. PostHog/posthog, PostHog/posthog.com, the PostHog SDK repositories, and haacked/dotfiles are public. Treat any other repository as public unless the transcript shows that it is private.",
      "**Default / protected branches**: `master` or `main`, whichever the repository uses as its default branch.",
      "**Org-specific CLIs**: hogli (PostHog's developer CLI), posthog-cli, hog (PostHog's CLI on dev boxes), and sb (the user's session manager)."
    ]
  }
}
EOF
)

# Claude Code reads a "*" before a trailing ":*" as a literal character. A rule like "Bash(dir/*:*)" never matches.
# The merge below only adds entries. This step rewrites those rules to "Bash(dir/*)" in place.
# It also deletes retired rules. "Bash(cd :* && cargo:*)" matches no command. "Bash(cargo :*)" already allows cargo.
# "Bash(gh api:*)" would let POST and DELETE requests skip auto mode's check, because an allow rule bypasses that check.
# The bash, zsh, curl, python, node, source, npx and xargs rules let any command that starts with those programs skip that check, including a command that a page or a PR comment told the agent to run.
# "Bash(claude:*)" would also let the agent start a nested session with --dangerously-skip-permissions.
# "Bash(* > /tmp/*)" matches any command that writes to /tmp, such as "bash -c '…' > /tmp/x".
# "Bash(DJANGO_SETTINGS_MODULE=:*)" requires a space after the "=", so it matches no command.
# The find, ssh and osascript rules also let any command run, through "find -exec", a remote shell and "do shell script".
# The "git checkout", "git reset", "git stash", "git worktree", "redis-cli" and "docker rm" rules let a command delete work or data that nothing can restore.
# The Grafana Loki tools no longer return logs, because Grafana's Loki datasources refuse reads.
RETIRED_RULES='["Bash(cd :* && cargo:*)", "Bash(* > /tmp/*)", "Bash(DJANGO_SETTINGS_MODULE=:*)", "Bash(gh api:*)", "Bash(bash:*)", "Bash(zsh:*)", "Bash(curl:*)", "Bash(python:*)", "Bash(python3:*)", "Bash(node:*)", "Bash(python -c:*)", "Bash(source:*)", "Bash(npx:*)", "Bash(xargs:*)", "Bash(claude:*)", "Bash(find:*)", "Bash(ssh:*)", "Bash(osascript:*)", "Bash(git checkout:*)", "Bash(git reset:*)", "Bash(git stash:*)", "Bash(git worktree:*)", "Bash(redis-cli:*)", "Bash(docker rm:*)", "mcp__grafana__list_loki_label_names", "mcp__grafana__list_loki_label_values", "mcp__grafana__query_loki_logs", "mcp__grafana-eu__list_loki_label_names", "mcp__grafana-eu__list_loki_label_values", "mcp__grafana-eu__query_loki_logs"]'
if command -v jq > /dev/null 2>&1 && \
   jq -e --argjson retired "$RETIRED_RULES" '.permissions.allow[]? | select(test("\\*:\\*\\)$") or IN($retired[]))' "$SETTINGS_FILE" > /dev/null 2>&1; then
    if jq --argjson retired "$RETIRED_RULES" '.permissions.allow |= (map(select(IN($retired[]) | not) | sub("\\*:\\*\\)$"; "*)")) | unique)' "$SETTINGS_FILE" > "${SETTINGS_FILE}.tmp"; then
        mv "${SETTINGS_FILE}.tmp" "$SETTINGS_FILE"
        success "Fixed or removed retired permission rules"
    else
        rm -f "${SETTINGS_FILE}.tmp"
        warning "Could not fix or remove retired permission rules"
    fi
fi

# "/auto-mode-setup" writes environment entries that describe only the repository it runs in.
# This step deletes the entries with these labels, and the merge below adds the ones from PERMISSIONS_CONFIG.
# It also deletes the "None configured" entries and the headings, because "$defaults" supplies them.
# It prints each entry that it deletes.
REPLACED_ENVIRONMENT_LABELS='["Organization", "Primary use of Claude Code", "Source control", "Trusted repo", "Repository visibility", "Default / protected branches", "Org-specific CLIs"]'
STALE_ENVIRONMENT=$(jq -c --argjson labels "$REPLACED_ENVIRONMENT_LABELS" --argjson new "$PERMISSIONS_CONFIG" '
    [.autoMode.environment[]? | strings
        | select(IN($new.autoMode.environment[]) | not)
        | select(((capture("^\\*\\*(?<label>[^*]+)\\*\\*:") | IN(.label; $labels[])) // false)
            or startswith("### ") or test("^\\*\\*[^*]+\\*\\*: None configured"))]' "$SETTINGS_FILE" 2> /dev/null)
if [ -n "$STALE_ENVIRONMENT" ] && [ "$STALE_ENVIRONMENT" != "[]" ]; then
    if jq --argjson stale "$STALE_ENVIRONMENT" '.autoMode.environment -= $stale' "$SETTINGS_FILE" > "${SETTINGS_FILE}.tmp"; then
        mv "${SETTINGS_FILE}.tmp" "$SETTINGS_FILE"
        info "Removed these auto mode environment entries:"
        printf '%s\n' "$STALE_ENVIRONMENT" | jq -r '.[] | "  " + .'
    else
        rm -f "${SETTINGS_FILE}.tmp"
        warning "Could not replace the auto mode environment entries"
    fi
fi

# Always merge. A check that skips the merge when some rules exist would keep new rules from landing.
if merge_json_settings "$SETTINGS_FILE" "$PERMISSIONS_CONFIG" "MCP permissions"; then
    success "Configured tool permissions and the auto mode environment"
fi
