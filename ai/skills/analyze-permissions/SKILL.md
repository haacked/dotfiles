---
name: analyze-permissions
description: Analyze accumulated permissions and suggest smart wildcard patterns. Only invoke when the user explicitly runs /analyze-permissions or asks to analyze their Claude Code permissions.
compatibility: Designed for Claude Code (or similar products)
argument-hint: [analyze|apply|cleanup]
model: sonnet
metadata:
  execution-tier: balanced
---

# Analyze Claude Code Permissions

Analyze accumulated permissions in `settings.local.json` and suggest smart wildcard patterns to add to the shared configuration.

## Arguments (parsed from user input)

- **action**: What to do - `analyze` (default), `apply`, or `cleanup`

Example invocations:

- `/analyze-permissions` → analyze and suggest patterns
- `/analyze-permissions apply` → apply suggested patterns to shared config
- `/analyze-permissions cleanup` → just run the cleanup script

## Your Task

### Step 1: Read Current Permissions

Read these files:

1. **Project-local**: `<project-root>/.claude/settings.local.json` - accumulated "Always allow" permissions (per-project, not at `~/.claude/`)
2. **Global**: `~/.claude/settings.json` - shared/base permissions managed by the configure script
3. **Configure script**: `~/.dotfiles/ai/configure-tool-permissions.sh` - canonical source for global permissions

Note: `settings.local.json` is project-specific. Each repo has its own at `<repo>/.claude/settings.local.json`. The global `~/.claude/settings.json` is shared across all projects.

### Step 2: Analyze Patterns

For each entry in `settings.local.json`:

1. **Check if already covered** - Is there a wildcard in `settings.json` that covers this?
   - `Bash(git commit -m "Fix bug")` is covered by `Bash(git commit:*)`
   - `Bash(gh pr view 12)` is covered by `Bash(gh pr view:*)`

2. **Identify pattern opportunities** - Group similar commands:
   - Multiple `kubectl get` commands → suggest `Bash(kubectl get:*)`
   - Multiple `docker ps` commands → suggest `Bash(docker ps:*)`
   - Multiple WebFetch for same domain → suggest `WebFetch(https://example.com/*)`

3. **Decide global vs local** - Where should the pattern live?
   - **Global (configure script)**: General-purpose tools used across projects (`rg`, `pytest`, `gh pr view`, etc.)
   - **Local (settings.local.json)**: Project-specific commands, or write operations you only want for that project (e.g., `git push` for a personal repo)

4. **Assess safety** - Consider if the pattern is safe for auto-approval:
   - An allow rule skips auto mode's classifier, so the rule must be safe for every command it matches
   - Read-only commands: Generally safe
   - Commands with side effects: Flag for review; consider keeping them per-project in local settings (e.g. `git push` for a personal repo)
   - Overly broad patterns: Warn about security implications
   - Never suggest a rule in `RETIRED_RULES` in the configure script, or another rule that lets a command run arbitrary code (`python`, `npx`, `bash`, `ssh`) or delete work that nothing can restore (`git reset`, `git checkout`)
   - Never suggest auto-approving `sudo`, permission-loosening patterns like `chmod 777`, or anything that could expose credentials or secrets

### Step 3: Present Analysis

Output a structured report:

```markdown
## Permission Analysis

### Settings Overview
- settings.local.json: X entries
- settings.json: Y entries (Z wildcards)

### Already Covered (can be removed)
These entries in settings.local.json are redundant:

| Entry | Covered by |
|-------|------------|
| Bash(git commit -m "...") | Bash(git commit:*) |

### Suggested New Patterns
These patterns would consolidate multiple specific entries:

| Pattern | Covers | Safety |
|---------|--------|--------|
| Bash(kubectl get:*) | 4 entries | ✅ Safe (read-only) |
| Bash(docker network:*) | 3 entries | ⚠️ Review (can modify) |

### Uncategorized
These entries don't fit a pattern (one-offs):

- Bash(some-specific-command)
```

### Step 4: Handle Actions

Based on the action argument:

**analyze (default):**

- Present the report
- Ask if user wants to apply suggestions

**apply:**

- For each suggested pattern, ask for confirmation
- Add approved patterns to `configure-tool-permissions.sh` in the PERMISSIONS_CONFIG section
- Run the cleanup script to remove now-redundant entries

**cleanup:**

- Just run `scripts/cleanup-settings-local.sh`

### Step 5: Update Shared Config (if applying)

When adding patterns to `configure-tool-permissions.sh`:

1. Add new entries to the `PERMISSIONS_CONFIG` JSON array
2. Run the script to apply changes: `~/.dotfiles/ai/configure-tool-permissions.sh`
3. Run cleanup to remove now-redundant entries from the current project's local settings: `scripts/cleanup-settings-local.sh`

**Important**: The configure script *merges* new entries into `settings.json` and removes only the allow rules in its `RETIRED_RULES` list and the auto mode environment entries that it replaces. This means `settings.json` also accumulates "don't ask again" entries over time. The cleanup script only cleans `settings.local.json`. To fully clean `settings.json`, remove redundant entries by hand, or add a rule to `RETIRED_RULES` to remove it on every machine.
