#!/usr/bin/env bash
# Behavioral tests for the shared Claude and Codex installers.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
CLAUDE_INSTALLER="${REPO_ROOT}/ai/install-claude.sh"
CODEX_INSTALLER="${REPO_ROOT}/ai/install-codex.sh"
DISPATCHER="${REPO_ROOT}/ai/install.sh"
RENDERER="${REPO_ROOT}/ai/bin/render-codex-agents.py"

passes=0
failures=0
TEST_ROOT=$(mktemp -d) || exit 1
FAKE_HOME="${TEST_ROOT}/home"
mkdir -p "$FAKE_HOME"
ln -s "$REPO_ROOT" "$FAKE_HOME/.dotfiles"

cleanup() {
	rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

pass() {
	passes=$((passes + 1))
}

fail() {
	echo "FAIL: $1"
	failures=$((failures + 1))
}

check() { # description command [args...]
	local description="$1"
	shift
	if "$@"; then
		pass
	else
		fail "$description"
	fi
}

check_eq() { # description actual expected
	if [[ "$2" == "$3" ]]; then
		pass
	else
		fail "$1"
		echo "  expected [$3], got [$2]"
	fi
}

run_installer() { # installer [args...]
	local installer="$1"
	shift
	HOME="$FAKE_HOME" "$installer" "$@" >/dev/null 2>&1
}

fresh_home() { # name
	local home="${TEST_ROOT}/$1"
	mkdir -p "$home"
	ln -s "$REPO_ROOT" "$home/.dotfiles"
	printf '%s\n' "$home"
}

run_dispatcher() { # home [args...]
	local home="$1"
	shift
	HOME="$home" "$DISPATCHER" "$@" >/dev/null 2>&1
}

symlink_target() {
	readlink "$1" 2>/dev/null || true
}

resolved_target() {
	python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"
}

file_has() { # path fixed-string
	grep -Fq "$2" "$1"
}

file_lacks() { # path fixed-string
	# The file must exist: grep against a missing file also exits non-zero, which
	# would make every "lacks" assertion pass for a file the renderer never wrote.
	[[ -f "$1" ]] && ! grep -Fq "$2" "$1"
}

path_absent() { # path
	# A dangling symlink fails -e, so both tests are needed to call a path absent.
	[[ ! -e "$1" && ! -L "$1" ]]
}

CODEX_EXCLUSIONS="${REPO_ROOT}/ai/codex/excluded-skills.txt"

# shellcheck source=/dev/null
. "${REPO_ROOT}/ai/helpers/excluded-skills.sh"

# The subject of every "installs a skill" assertion below, so it has to be a shared
# skill both platforms ship.
first_enabled_skill() {
	local skill name
	for skill in "${REPO_ROOT}"/ai/skills/*; do
		[[ -d "$skill" ]] || continue
		name=$(basename "$skill")
		if ! is_excluded_skill "$name" "$CODEX_EXCLUSIONS"; then
			printf '%s\n' "$name"
			return
		fi
	done
}

# Skills only Codex gets, because Claude bundles its own under the same name.
first_codex_only_skill() {
	local skill
	for skill in "${REPO_ROOT}"/ai/codex/skills/*; do
		[[ -d "$skill" ]] || continue
		basename "$skill"
		return
	done
}

if run_installer "$CLAUDE_INSTALLER" --claude-md-only; then
	check "Claude instructions are a symlink" test -L "$FAKE_HOME/.claude/CLAUDE.md"
	check_eq "Claude uses the canonical global instructions" \
		"$(resolved_target "$FAKE_HOME/.claude/CLAUDE.md")" \
		"${REPO_ROOT}/ai/AGENTS.md"
else
	fail "Claude instruction installation succeeds"
fi

# Existing installations used the old canonical filename. Upgrade it in place.
rm -f "$FAKE_HOME/.claude/CLAUDE.md"
ln -s "$FAKE_HOME/.dotfiles/ai/CLAUDE.md" "$FAKE_HOME/.claude/CLAUDE.md"
if run_installer "$CLAUDE_INSTALLER" --claude-md-only; then
	check_eq "Claude migrates the legacy instruction symlink" \
		"$(resolved_target "$FAKE_HOME/.claude/CLAUDE.md")" \
		"${REPO_ROOT}/ai/AGENTS.md"
else
	fail "Claude legacy instruction migration succeeds"
fi

# The migration above passes even with ai/CLAUDE.md deleted, because a symlink to a
# missing target still satisfies -L. Machines that never re-run the installer keep
# pointing at ai/CLAUDE.md, so assert the shim itself still resolves.
check_eq "Legacy ai/CLAUDE.md resolves to the canonical instructions" \
	"$(resolved_target "${REPO_ROOT}/ai/CLAUDE.md")" \
	"${REPO_ROOT}/ai/AGENTS.md"

if run_installer "$CODEX_INSTALLER" --instructions-only; then
	check "Codex instructions are a symlink" test -L "$FAKE_HOME/.codex/AGENTS.md"
	check_eq "Codex uses the canonical global instructions" \
		"$(resolved_target "$FAKE_HOME/.codex/AGENTS.md")" \
		"${REPO_ROOT}/ai/AGENTS.md"
else
	fail "Codex instruction installation succeeds"
fi

enabled_skill=$(first_enabled_skill)
if [[ -n "$enabled_skill" ]] && run_installer "$CODEX_INSTALLER" --skills-only; then
	check "Codex installs enabled skills as symlinks" \
		test -L "$FAKE_HOME/.agents/skills/$enabled_skill"
	check_eq "Codex skill symlinks point at the canonical source" \
		"$(resolved_target "$FAKE_HOME/.agents/skills/$enabled_skill")" \
		"${REPO_ROOT}/ai/skills/$enabled_skill"
	check "Codex installs explain-open" \
		test -L "$FAKE_HOME/.agents/skills/explain-open"
	check "Codex installs go" \
		test -L "$FAKE_HOME/.agents/skills/go"
else
	fail "Codex skill installation succeeds"
fi

if [[ -f "$CODEX_EXCLUSIONS" ]]; then
	while IFS= read -r excluded; do
		is_excluded_skill "$excluded" "$CODEX_EXCLUSIONS" || continue
		if [[ ! -e "$FAKE_HOME/.agents/skills/$excluded" && ! -L "$FAKE_HOME/.agents/skills/$excluded" ]]; then
			pass
		else
			fail "Codex excludes skill $excluded"
		fi
	done <"$CODEX_EXCLUSIONS"
else
	fail "Codex exclusions are declared"
fi

# A second install must leave the same links in place and succeed.
before_instruction=$(symlink_target "$FAKE_HOME/.codex/AGENTS.md")
before_skill=$(symlink_target "$FAKE_HOME/.agents/skills/$enabled_skill")
if run_installer "$CODEX_INSTALLER" --no-mcp && run_installer "$CODEX_INSTALLER" --no-mcp; then
	check_eq "Repeated install preserves the instruction target" \
		"$(symlink_target "$FAKE_HOME/.codex/AGENTS.md")" "$before_instruction"
	check_eq "Repeated install preserves the skill target" \
		"$(symlink_target "$FAKE_HOME/.agents/skills/$enabled_skill")" "$before_skill"
else
	fail "Codex installation is idempotent"
fi

check "Codex install renders canonical custom agents" test -f "$FAKE_HOME/.codex/agents/code-reviewer.toml"

# Uninstall removes files owned by the installer but preserves neighboring user files.
mkdir -p "$FAKE_HOME/.agents/skills" "$FAKE_HOME/.codex/agents"
unmanaged_skill_target="${TEST_ROOT}/personal-skill"
mkdir -p "$unmanaged_skill_target"
ln -s "$unmanaged_skill_target" "$FAKE_HOME/.agents/skills/personal-skill"
echo 'name = "personal"' >"$FAKE_HOME/.codex/agents/personal.toml"
# A skill deleted or renamed in the repo leaves a link whose target no longer resolves,
# so the sweep has to recognize it by prefix rather than by -e.
ln -s "$FAKE_HOME/.dotfiles/ai/skills/removed-skill" "$FAKE_HOME/.agents/skills/removed-skill"
uninstalled_codex_only_skill=$(first_codex_only_skill)
if [[ -n "$uninstalled_codex_only_skill" ]]; then
	# Assert the link is here first, or the removal check below passes on a link
	# the installer never created.
	check "Codex installed its Codex-only skill before uninstall" \
		test -L "$FAKE_HOME/.agents/skills/$uninstalled_codex_only_skill"
fi
if run_installer "$CODEX_INSTALLER" --uninstall; then
	check "Codex uninstall removes its instruction symlink" test ! -L "$FAKE_HOME/.codex/AGENTS.md"
	check "Codex uninstall removes its managed skill symlink" test ! -L "$FAKE_HOME/.agents/skills/$enabled_skill"
	if [[ -n "$uninstalled_codex_only_skill" ]]; then
		# The second prefix the sweep passes is only reached by a skill from this root.
		check "Codex uninstall removes its managed Codex-only skill symlink" \
			test ! -L "$FAKE_HOME/.agents/skills/$uninstalled_codex_only_skill"
	else
		fail "A Codex-only skill exists to uninstall"
	fi
	check "Codex uninstall removes a managed symlink whose target is gone" \
		path_absent "$FAKE_HOME/.agents/skills/removed-skill"
	check "Codex uninstall removes its generated agent file" test ! -e "$FAKE_HOME/.codex/agents/code-reviewer.toml"
	check "Codex uninstall preserves an unmanaged skill symlink" test -L "$FAKE_HOME/.agents/skills/personal-skill"
	check "Codex uninstall preserves an unmanaged agent file" test -f "$FAKE_HOME/.codex/agents/personal.toml"
else
	fail "Codex uninstall succeeds"
fi

# Claude must likewise leave unmanaged symlinks alone.
mkdir -p "$FAKE_HOME/.claude/skills"
ln -s "$unmanaged_skill_target" "$FAKE_HOME/.claude/skills/personal-skill"
if run_installer "$CLAUDE_INSTALLER" --skills-only && run_installer "$CLAUDE_INSTALLER" --uninstall --skills-only; then
	check "Claude uninstall preserves an unmanaged skill symlink" test -L "$FAKE_HOME/.claude/skills/personal-skill"
else
	fail "Claude skill install and uninstall succeed"
fi

# Render a minimal fixture so every provider-tier mapping is checked directly.
fixture_agents="${TEST_ROOT}/agents"
rendered_agents="${TEST_ROOT}/rendered"
mkdir -p "$fixture_agents" "$rendered_agents"
for mapping in fast:haiku balanced:sonnet deep:opus inherited:inherit; do
	name=${mapping%%:*}
	tier=${mapping#*:}
	printf '%s\n' '---' "name: $name" "description: Fixture $name agent." "model: $tier" '---' '' "Instructions for $name." >"$fixture_agents/$name.md"
done

if python3 "$RENDERER" "$fixture_agents" "$rendered_agents" >/dev/null 2>&1; then
	check "Haiku maps to Luna" file_has "$rendered_agents/fast.toml" 'model = "gpt-5.6-luna"'
	check "Haiku uses low reasoning" file_has "$rendered_agents/fast.toml" 'model_reasoning_effort = "low"'
	check "Sonnet maps to Terra" file_has "$rendered_agents/balanced.toml" 'model = "gpt-5.6-terra"'
	check "Sonnet uses medium reasoning" file_has "$rendered_agents/balanced.toml" 'model_reasoning_effort = "medium"'
	check "Opus maps to Sol" file_has "$rendered_agents/deep.toml" 'model = "gpt-5.6-sol"'
	check "Opus uses high reasoning" file_has "$rendered_agents/deep.toml" 'model_reasoning_effort = "high"'
	check "Inherit omits a model override" file_lacks "$rendered_agents/inherited.toml" 'model = '
	check "Inherit omits a reasoning override" file_lacks "$rendered_agents/inherited.toml" 'model_reasoning_effort = '

	# ai/AGENTS.md routes every tiered skill to skill-runner-<tier>, so the generated
	# name has to match the filename Codex registers it under. Commit 5f3314c fixed a
	# mismatch here and shipped without a regression test.
	check "Fast runner name matches its filename" \
		file_has "$rendered_agents/skill-runner-fast.toml" 'name = "skill-runner-fast"'
	check "Balanced runner name matches its filename" \
		file_has "$rendered_agents/skill-runner-balanced.toml" 'name = "skill-runner-balanced"'
	check "Deep runner name matches its filename" \
		file_has "$rendered_agents/skill-runner-deep.toml" 'name = "skill-runner-deep"'
	check "Fast runner carries its tier's model" \
		file_has "$rendered_agents/skill-runner-fast.toml" 'model = "gpt-5.6-luna"'
	check "Deep runner carries its tier's model" \
		file_has "$rendered_agents/skill-runner-deep.toml" 'model = "gpt-5.6-sol"'
	check "Deep runner carries its tier's reasoning effort" \
		file_has "$rendered_agents/skill-runner-deep.toml" 'model_reasoning_effort = "high"'
else
	fail "Codex custom agents render"
fi

# Claude must preserve an unmanaged agent link and an unmanaged CLAUDE.md too.
# The agent glob requires a dot in the filename, so the fixture is named accordingly.
mkdir -p "$FAKE_HOME/.claude/agents"
unmanaged_agent_target="${TEST_ROOT}/personal-agent.md"
echo "Personal agent." >"$unmanaged_agent_target"
ln -s "$unmanaged_agent_target" "$FAKE_HOME/.claude/agents/personal.md"
if run_installer "$CLAUDE_INSTALLER" --agents-only && run_installer "$CLAUDE_INSTALLER" --uninstall --agents-only; then
	check "Claude uninstall preserves an unmanaged agent symlink" \
		test -L "$FAKE_HOME/.claude/agents/personal.md"
else
	fail "Claude agent install and uninstall succeed"
fi

# An agent deleted from the repo leaves its link dangling on every machine that
# installed it.
ln -s "$FAKE_HOME/.dotfiles/ai/agents/removed-agent.md" "$FAKE_HOME/.claude/agents/removed-agent.md"
ln -s "${TEST_ROOT}/moved-personal-agent.md" "$FAKE_HOME/.claude/agents/moved-personal.md"
if run_installer "$CLAUDE_INSTALLER" --agents-only; then
	check "Claude install removes the link to an agent the repo deleted" \
		path_absent "$FAKE_HOME/.claude/agents/removed-agent.md"
	check "Claude install preserves a dangling unmanaged agent symlink" \
		test -L "$FAKE_HOME/.claude/agents/moved-personal.md"
	check "Claude install links the repo's agents" test -L "$FAKE_HOME/.claude/agents/code-reviewer.md"
	check "Claude install preserves an unmanaged agent symlink" test -L "$FAKE_HOME/.claude/agents/personal.md"
else
	fail "Claude agent install over a removed agent succeeds"
fi

unmanaged_instructions="${TEST_ROOT}/personal-CLAUDE.md"
echo "Personal instructions." >"$unmanaged_instructions"
rm -f "$FAKE_HOME/.claude/CLAUDE.md"
ln -s "$unmanaged_instructions" "$FAKE_HOME/.claude/CLAUDE.md"
if run_installer "$CLAUDE_INSTALLER" --claude-md-only; then
	check_eq "Claude install leaves an unmanaged CLAUDE.md pointing where it was" \
		"$(symlink_target "$FAKE_HOME/.claude/CLAUDE.md")" "$unmanaged_instructions"
else
	fail "Claude instruction install tolerates an unmanaged link"
fi
if run_installer "$CLAUDE_INSTALLER" --uninstall --claude-md-only; then
	check "Claude uninstall preserves an unmanaged CLAUDE.md" \
		test -L "$FAKE_HOME/.claude/CLAUDE.md"
else
	fail "Claude instruction uninstall tolerates an unmanaged link"
fi
rm -f "$FAKE_HOME/.claude/CLAUDE.md"

# The command-log hooks are the only pair this repo registers on two different
# events for one script, and merge_json_settings is add-only: a second install
# that appended duplicates would fire the hook twice per prompt.
settings_hook_count() { # event pattern
	jq --arg event "$1" --arg pattern "$2" \
		'[.hooks[$event][]?.hooks[]? | select((.command // "") | test($pattern))] | length' \
		"$FAKE_HOME/.claude/settings.json" 2>/dev/null || echo 0
}
edit_settings() { # jq_filter
	local tmp
	tmp=$(mktemp) || return 1
	if jq "$1" "$FAKE_HOME/.claude/settings.json" > "$tmp"; then
		mv "$tmp" "$FAKE_HOME/.claude/settings.json"
	else
		rm -f "$tmp"
		return 1
	fi
}
if run_installer "$CLAUDE_INSTALLER" --hooks-only; then
	check_eq "Command log registers a UserPromptSubmit hook" "$(settings_hook_count UserPromptSubmit log-command)" "1"
	check_eq "Command log registers a PostToolUse hook" "$(settings_hook_count PostToolUse log-command)" "1"
	check_eq "Install registers the shell guard hook" "$(settings_hook_count PreToolUse shell-guard)" "1"
	check_eq "Install registers the permission prompt log hook" "$(settings_hook_count PermissionRequest log-permission-prompt)" "1"
	if run_installer "$CLAUDE_INSTALLER" --hooks-only; then
		check_eq "Reinstalling adds no duplicate UserPromptSubmit hook" "$(settings_hook_count UserPromptSubmit log-command)" "1"
		check_eq "Reinstalling adds no duplicate PostToolUse hook" "$(settings_hook_count PostToolUse log-command)" "1"
		check_eq "Reinstalling adds no duplicate shell guard hook" "$(settings_hook_count PreToolUse shell-guard)" "1"
	else
		fail "Claude hook install is repeatable"
	fi
	# `unique` collapses byte-identical elements only, so an identical reinstall
	# converges for free and proves nothing. Editing a shipped value is the case
	# that would leave the old hook firing beside the new one.
	if edit_settings '(.hooks.UserPromptSubmit[].hooks[] | select(.command | test("log-command")) | .timeout) = 99'; then
		if run_installer "$CLAUDE_INSTALLER" --hooks-only; then
			check_eq "Reinstalling replaces an edited hook instead of doubling it" \
				"$(settings_hook_count UserPromptSubmit log-command)" "1"
			check_eq "Reinstalling restores the shipped timeout" \
				"$(jq '[.hooks.UserPromptSubmit[].hooks[] | select(.command | test("log-command")) | .timeout] | first' "$FAKE_HOME/.claude/settings.json")" \
				"5"
		else
			fail "Claude hook install converges on an edited hook"
		fi
	else
		fail "Could not stage an edited hook for the convergence check"
	fi
	# Older installs registered the Supacode resume script on SessionStart and SessionEnd.
	old_resume_hook='[{matcher: "", hooks: [{type: "command", command: "~/.dotfiles/ai/bin/supacode-claude-resume.sh hook", timeout: 5}]}]'
	if edit_settings ".hooks.SessionStart += $old_resume_hook | .hooks.SessionEnd += $old_resume_hook"; then
		if run_installer "$CLAUDE_INSTALLER" --hooks-only; then
			check_eq "Reinstalling removes the Supacode resume SessionStart hook" \
				"$(settings_hook_count SessionStart supacode-claude-resume)" "0"
			check_eq "Reinstalling removes the Supacode resume SessionEnd hook" \
				"$(settings_hook_count SessionEnd supacode-claude-resume)" "0"
		else
			fail "Claude hook install prunes the Supacode resume hooks"
		fi
	else
		fail "Could not stage the old Supacode resume hooks"
	fi
	if run_installer "$CLAUDE_INSTALLER" --uninstall --hooks-only; then
		check_eq "Claude uninstall removes the UserPromptSubmit command-log hook" "$(settings_hook_count UserPromptSubmit log-command)" "0"
		check_eq "Claude uninstall removes the PostToolUse command-log hook" "$(settings_hook_count PostToolUse log-command)" "0"
	else
		fail "Claude hook uninstall succeeds"
	fi
else
	fail "Claude hook install succeeds"
fi

# Older installs registered inline lint hooks that read $CLAUDE_FILE_PATHS, which
# Claude Code never sets. The merge only adds. The prune has to remove them.
cat >"$FAKE_HOME/.claude/settings.json" <<'JSON'
{"hooks": {"PostToolUse": [{"matcher": "Edit", "hooks": [
  {"type": "command", "command": "if [ -n \"$CLAUDE_FILE_PATHS\" ]; then markdownlint $CLAUDE_FILE_PATHS; fi", "timeout": 30},
  {"type": "command", "command": "my-own-hook", "timeout": 5}
]}]}}
JSON
if run_installer "$CLAUDE_INSTALLER" --hooks-only; then
	check_eq "Install removes inline hooks that read CLAUDE_FILE_PATHS" "$(settings_hook_count PostToolUse CLAUDE_FILE_PATHS)" "0"
	check_eq "Install keeps a hand-added hook beside a removed one" "$(settings_hook_count PostToolUse '^my-own-hook$')" "1"
	check_eq "Install registers the lint hook once" "$(settings_hook_count PostToolUse lint-edited-file)" "1"
else
	fail "Claude hook install over inline lint hooks succeeds"
fi

# The prune keeps inline hooks. If the installer's cargo fmt group differs from
# the group that older installs registered, both groups stay.
cat >"$FAKE_HOME/.claude/settings.json" <<'JSON'
{"hooks": {"Stop": [{"hooks": [
  {"type": "command", "command": "if [ -f Cargo.toml ]; then cargo fmt 2>/dev/null || true; fi", "timeout": 30}
]}]}}
JSON
if run_installer "$CLAUDE_INSTALLER" --hooks-only; then
	check_eq "Install registers the unverified-claims hook" "$(settings_hook_count Stop check-unverified-claims)" "1"
	check_eq "Install over an older Stop hook keeps one cargo fmt hook" "$(settings_hook_count Stop 'cargo fmt')" "1"
else
	fail "Claude hook install over an older Stop hook succeeds"
fi

for scenario in '{}=true' '{"autoDreamEnabled": false}=false'; do
	settings="${scenario%=*}" expected="${scenario##*=}"
	printf '%s\n' "$settings" >"$FAKE_HOME/.claude/settings.json"
	if run_installer "$CLAUDE_INSTALLER" --hooks-only; then
		check_eq "Install over $settings leaves autoDreamEnabled $expected" \
			"$(jq '.autoDreamEnabled' "$FAKE_HOME/.claude/settings.json")" "$expected"
	else
		fail "Claude hook install over $settings succeeds"
	fi
done

printf '%s\n' '{"skillOverrides": {"my-skill": "on"}}' >"$FAKE_HOME/.claude/settings.json"
if run_installer "$CLAUDE_INSTALLER" --skills-only; then
	check_eq "Skill install turns off a skill the repo keeps disabled" \
		"$(jq -r '.skillOverrides["babysit-prs"]' "$FAKE_HOME/.claude/settings.json")" "off"
	check_eq "Skill install keeps a hand-set skill override" \
		"$(jq -r '.skillOverrides["my-skill"]' "$FAKE_HOME/.claude/settings.json")" "on"
else
	fail "Claude skill install with existing overrides succeeds"
fi

# The permission merge only adds rules. A rule the repo retires stays allowed
# until the script deletes it.
allowed() { # rule
	jq -e --arg rule "$1" '.permissions.allow | index($rule)' "$FAKE_HOME/.claude/settings.json" >/dev/null
}
retired_rules=('Bash(gh api:*)' 'Bash(bash:*)' 'Bash(zsh:*)' 'Bash(curl:*)' 'Bash(python:*)' 'Bash(python3:*)' 'Bash(node:*)'
	'Bash(python -c:*)' 'Bash(source:*)' 'Bash(npx:*)' 'Bash(xargs:*)' 'Bash(claude:*)'
	'Bash(find:*)' 'Bash(ssh:*)' 'Bash(osascript:*)' 'Bash(git checkout:*)' 'Bash(git reset:*)' 'Bash(git stash:*)'
	'Bash(git worktree:*)' 'Bash(redis-cli:*)' 'Bash(docker rm:*)'
	'Bash(* > /tmp/*)' 'Bash(DJANGO_SETTINGS_MODULE=:*)')
jq -n --args '{"permissions": {"allow": ($ARGS.positional + ["Bash(my-own-tool:*)"])}}' "${retired_rules[@]}" >"$FAKE_HOME/.claude/settings.json"
if run_installer "${REPO_ROOT}/ai/configure-tool-permissions.sh"; then
	for rule in "${retired_rules[@]}"; do
		if allowed "$rule"; then
			fail "Permissions remove the retired rule $rule"
		else
			pass
		fi
	done
	check "Permissions keep a hand-added rule" allowed 'Bash(my-own-tool:*)'
	check "Permissions add the shipped rules" allowed 'Bash(git log:*)'
else
	fail "Permission configuration succeeds"
fi

# Prints how many auto mode environment entries match a pattern.
environment_count() { # regex
	jq --arg regex "$1" '[.autoMode.environment[] | select(test($regex))] | length' "$FAKE_HOME/.claude/settings.json"
}
cat >"$FAKE_HOME/.claude/settings.json" <<'JSON'
{
  "permissions": {"allow": ["mcp__posthog-db__*", "mcp__chrome-devtools__*", "Bash(git log:*)"], "deny": ["Bash(my-denied-tool:*)"]},
  "autoMode": {
    "allow": ["$defaults", "My own rule"],
    "environment": [
      "### Org-wide",
      "**Organization**: OldOrg",
      "**Source control**: OldOrg/one-repo only",
      "**Trusted repo**: OldOrg/one-repo",
      "**Network posture**: None configured",
      "**Key internal services**: my-service.example.com",
      "my own note"
    ]
  }
}
JSON
if run_installer "${REPO_ROOT}/ai/configure-tool-permissions.sh"; then
	check_eq "Permissions keep the default auto mode environment" "$(environment_count '^[$]defaults$')" "1"
	check_eq "Permissions replace environment entries for one repository" "$(environment_count 'OldOrg')" "0"
	check_eq "Permissions remove environment entries that the defaults supply" "$(environment_count '^###|None configured')" "0"
	check_eq "Permissions write one source control entry" "$(environment_count '^[*]+Source control')" "1"
	check_eq "Permissions keep hand-added environment entries" "$(environment_count 'my-service|my own note')" "2"
	check_eq "Permissions keep a hand-added auto mode rule" \
		"$(jq '.autoMode.allow | index("My own rule") != null' "$FAKE_HOME/.claude/settings.json")" "true"
	check_eq "Permissions keep a deny rule" "$(jq -r '.permissions.deny[0]' "$FAKE_HOME/.claude/settings.json")" "Bash(my-denied-tool:*)"
	check "Permissions add new rules beside existing ones" allowed 'Bash(git stash list:*)'
	cp "$FAKE_HOME/.claude/settings.json" "${TEST_ROOT}/permissions-first-run.json"
	run_installer "${REPO_ROOT}/ai/configure-tool-permissions.sh"
	check "A second permission run changes nothing" cmp -s "$FAKE_HOME/.claude/settings.json" "${TEST_ROOT}/permissions-first-run.json"
else
	fail "Permission configuration over a generated environment succeeds"
fi

# The MCP env helpers are the one place the shared inventory forks per platform,
# and no install path above reaches them because every run passes --no-mcp.
# shellcheck source=/dev/null
if source "${REPO_ROOT}/ai/mcp-servers.sh"; then
	check_eq "Claude MCP env args use -e" \
		"$(set_server_env posthog-db)" \
		"-e DATABASE_URI=postgresql://posthog:posthog@localhost:5432/posthog "
	check_eq "Codex MCP env args use --env" \
		"$(set_codex_server_env posthog-db)" \
		"--env DATABASE_URI=postgresql://posthog:posthog@localhost:5432/posthog "
	check_eq "A server with no env values produces no args" \
		"$(set_codex_server_env no-such-server)" ""

	# The pins work around postgres-mcp 0.3.0. An install that drops one leaves a
	# server that fails at import.
	pipx_bin="${TEST_ROOT}/pipx-bin"
	pipx_log="${TEST_ROOT}/pipx-calls"
	stdio_command="${TEST_ROOT}/stdio/postgres-mcp"
	mkdir -p "$pipx_bin"
	# The shim logs the constraint file's contents in place of its temporary path.
	cat >"$pipx_bin/pipx" <<SHIM
#!/usr/bin/env bash
args=()
for arg in "\$@"; do
	case "\$arg" in
	--pip-args=--constraint=*) args+=("constraint:\$(cat "\${arg#--pip-args=--constraint=}")") ;;
	*) args+=("\$arg") ;;
	esac
done
printf '%s\n' "\${args[*]}" >>"$pipx_log"
mkdir -p "${TEST_ROOT}/stdio" && touch "$stdio_command" && chmod +x "$stdio_command"
SHIM
	chmod +x "$pipx_bin/pipx"
	: >"$pipx_log"
	saved_path="$PATH"
	PATH="${pipx_bin}:${PATH}"
	if ensure_stdio_command no-such-server "$stdio_command"; then
		fail "A server with no install recipe stays unavailable"
	else
		pass
	fi
	check_eq "A server with no install recipe runs no pipx" "$(cat "$pipx_log")" ""
	check "posthog-db installs its missing command" ensure_stdio_command posthog-db "$stdio_command"
	check_eq "postgres-mcp installs on Python 3.12 with mcp below 2" "$(cat "$pipx_log")" \
		"install --python python3.12 constraint:mcp<2 postgres-mcp==0.3.0"
	: >"$pipx_log"
	check "An available command needs no install" ensure_stdio_command posthog-db "$stdio_command"
	check_eq "An available command runs no pipx" "$(cat "$pipx_log")" ""
	PATH="$saved_path"
else
	fail "MCP server inventory sources cleanly"
fi

inventory_url() { awk -F'|' -v name="$1" '$1 == name { print $4 }' <<<"$CODEX_ONLY_MCP_SERVERS"; }

# Claude agents declare their own Grafana servers. The Claude installer therefore
# drops a user-scope registration. Codex has no agent-scoped servers and keeps them. Stubs
# stand in for both CLIs and log every call except `mcp list`. The Codex stub lists
# the servers in $codex_servers.
mcp_home=$(fresh_home mcp)
mcp_bin="${TEST_ROOT}/mcp-bin"
mcp_log="${TEST_ROOT}/mcp-calls"
codex_servers="${TEST_ROOT}/codex-servers.json"
mkdir -p "$mcp_bin" "$mcp_home/.local/bin"
touch "$mcp_home/.local/bin/postgres-mcp"
chmod +x "$mcp_home/.local/bin/postgres-mcp"
cat >"$mcp_bin/claude" <<SHIM
#!/usr/bin/env bash
if [[ "\$*" == "mcp list" ]]; then
	printf '%s\n' 'grafana: /wrapper - ✓ Connected' 'posthog-db: /postgres-mcp - ✓ Connected'
	exit 0
fi
printf 'claude %s\n' "\$*" >>"$mcp_log"
SHIM
cat >"$mcp_bin/codex" <<SHIM
#!/usr/bin/env bash
if [[ "\$*" == "mcp list --json" ]]; then
	cat "$codex_servers"
	exit 0
fi
printf 'codex %s\n' "\$*" >>"$mcp_log"
SHIM
chmod +x "$mcp_bin/claude" "$mcp_bin/codex"

: >"$mcp_log"
if PATH="${mcp_bin}:${PATH}" HOME="$mcp_home" "$CLAUDE_INSTALLER" --mcp-only >/dev/null 2>&1; then
	check "Claude MCP install removes a user-scope Grafana server" \
		file_has "$mcp_log" "claude mcp remove --scope user grafana"
	check "Claude MCP install removes only registered Grafana servers" \
		file_lacks "$mcp_log" "remove --scope user grafana-"
	check "Claude MCP install registers no Grafana server" file_lacks "$mcp_log" "claude mcp add"
else
	fail "Claude MCP install succeeds"
fi

: >"$mcp_log"
printf '%s\n' '[{"name": "posthog-db", "transport": {"type": "stdio"}}]' >"$codex_servers"
if PATH="${mcp_bin}:${PATH}" HOME="$mcp_home" "$CODEX_INSTALLER" --mcp-only >/dev/null 2>&1; then
	while IFS='|' read -r name transport _ url; do
		[[ "$transport" == http ]] || continue
		check "Codex MCP install registers $name at its URL" file_has "$mcp_log" "codex mcp add $name --url $url"
	done <<<"$CODEX_ONLY_MCP_SERVERS"
	check "Codex MCP install skips a registered server" file_lacks "$mcp_log" "codex mcp add posthog-db"
	check "Codex MCP install removes nothing" file_lacks "$mcp_log" "codex mcp remove"
else
	fail "Codex MCP install succeeds"
fi

# The installer replaces an http server registered as stdio or at another URL. It
# keeps one registered at its URL. The posthog-db entry holds a JSON escape, which the installer
# must pass to jq unchanged.
: >"$mcp_log"
cat >"$codex_servers" <<JSON
[
  {"name": "grafana", "transport": {"type": "stdio", "command": "/wrapper"}},
  {"name": "grafana-eu", "transport": {"type": "streamable_http", "url": "https://old.example/mcp"}},
  {"name": "grafana-dev", "transport": {"type": "streamable_http", "url": "$(inventory_url grafana-dev)"}},
  {"name": "posthog-db", "transport": {"type": "stdio", "env": {"A": "x\ny"}}}
]
JSON
if PATH="${mcp_bin}:${PATH}" HOME="$mcp_home" "$CODEX_INSTALLER" --mcp-only >/dev/null 2>&1; then
	check "Codex MCP install removes a stdio registration of an http server" \
		grep -Fxq "codex mcp remove grafana" "$mcp_log"
	check "Codex MCP install re-adds grafana at its URL" file_has "$mcp_log" \
		"codex mcp add grafana --url $(inventory_url grafana)"
	check "Codex MCP install removes an http server registered at another URL" \
		file_has "$mcp_log" "codex mcp remove grafana-eu"
	check "Codex MCP install re-adds grafana-eu at its URL" file_has "$mcp_log" \
		"codex mcp add grafana-eu --url $(inventory_url grafana-eu)"
	check "Codex MCP install keeps an http server registered at its URL" \
		file_lacks "$mcp_log" "grafana-dev"
	check "Codex MCP install keeps a registered stdio server" file_lacks "$mcp_log" "posthog-db"
else
	fail "Codex MCP install replaces stale servers"
fi

# An agent that declares a Grafana server must use the inventory's URL. The hosted
# servers allow writes. The agent must therefore remove each write tool by exact
# name, because agent frontmatter ignores a glob.
grafana_servers=$(awk -F'|' '$1 ~ /^grafana/ { print $1 }' <<<"$CODEX_ONLY_MCP_SERVERS")
grafana_agents=0
grafana_write_tools="create_annotation create_datasource create_folder create_snapshot delete_annotation delete_snapshot update_annotation update_dashboard update_datasource"
for agent in "${REPO_ROOT}"/ai/agents/*.md; do
	mcp_line=$(grep -m1 '^mcpServers:' "$agent" || true)
	deny_line=$(grep -m1 '^disallowedTools:' "$agent" || true)
	declared=false
	problems=""
	for server in $grafana_servers; do
		[[ "$mcp_line" == *"\"$server\":"* ]] || continue
		declared=true
		[[ "$mcp_line" == *"\"$server\": {\"type\": \"http\", \"url\": \"$(inventory_url "$server")\"}"* ]] ||
			problems+=" url:$server"
		for tool in $grafana_write_tools; do
			[[ "$deny_line" =~ [\[\ ]mcp__${server}__${tool}[],] ]] || problems+=" mcp__${server}__${tool}"
		done
	done
	# A reformatted mcpServers line can miss the exact match above. The loop then
	# finds no server in an agent that declares one.
	if ! $declared && [[ "$mcp_line" == *grafana* ]]; then
		fail "$(basename "$agent") declares a Grafana server in a form the check can't read"
	fi
	if $declared; then
		grafana_agents=$((grafana_agents + 1))
		check_eq "$(basename "$agent") uses inventory URLs and removes Grafana write tools" "$problems" ""
	fi
done
check "The Grafana agent check reads investigator and ops-reporter" test "$grafana_agents" -ge 2

# A second render with one source removed must prune the stale output, and must
# leave a hand-written TOML alone. Only the first render runs above.
rm -f "$fixture_agents/deep.md"
printf '%s\n' 'name = "handwritten"' >"$rendered_agents/handwritten.toml"
if python3 "$RENDERER" "$fixture_agents" "$rendered_agents" >/dev/null 2>&1; then
	check "Re-render prunes output whose source is gone" test ! -e "$rendered_agents/deep.toml"
	check "Re-render keeps output whose source remains" test -f "$rendered_agents/fast.toml"
	check "Re-render leaves an unmanaged TOML alone" test -f "$rendered_agents/handwritten.toml"
else
	fail "Codex custom agents re-render"
fi

# Codex scans ~/.codex/agents recursively and does not skip dot-directories, so a
# staging directory in there registers every agent twice. Installs predating the
# move must also be migrated off the old layout.
staging_home=$(fresh_home staging)
mkdir -p "$staging_home/.codex/agents/.dotfiles"
printf '%s\n' '# Managed by ~/.dotfiles/ai/install-codex.sh.' 'name = "code-reviewer"' \
	>"$staging_home/.codex/agents/.dotfiles/code-reviewer.toml"
ln -s "$staging_home/.codex/agents/.dotfiles/code-reviewer.toml" \
	"$staging_home/.codex/agents/code-reviewer.toml"
if HOME="$staging_home" "$CODEX_INSTALLER" --agents-only >/dev/null 2>&1; then
	check_eq "Codex stages no agent TOML below ~/.codex/agents" \
		"$(find "$staging_home/.codex/agents" -mindepth 2 -name '*.toml' | wc -l | tr -d ' ')" "0"
	check "Codex removes a legacy staging directory" \
		test ! -d "$staging_home/.codex/agents/.dotfiles"
	check "Codex repoints a legacy agent symlink" \
		test -f "$staging_home/.codex/agents/code-reviewer.toml"
else
	fail "Codex agent install migrates the legacy staging layout"
fi

# ai/install.sh is what both READMEs tell people to run, so its routing needs
# coverage independent of the platform installers.
claude_only_home=$(fresh_home dispatch-claude)
if run_dispatcher "$claude_only_home" --claude-only --claude-md-only; then
	check "Dispatcher --claude-only installs Claude" test -L "$claude_only_home/.claude/CLAUDE.md"
	check "Dispatcher --claude-only leaves Codex alone" test ! -d "$claude_only_home/.codex"
	check "Dispatcher --claude-only leaves shared skills alone" test ! -d "$claude_only_home/.agents"
else
	fail "Dispatcher --claude-only succeeds"
fi

codex_only_home=$(fresh_home dispatch-codex)
if run_dispatcher "$codex_only_home" --codex-only --instructions-only; then
	check "Dispatcher --codex-only installs Codex" test -L "$codex_only_home/.codex/AGENTS.md"
	check "Dispatcher --codex-only leaves Claude alone" test ! -d "$codex_only_home/.claude"
else
	fail "Dispatcher --codex-only succeeds"
fi

# A Claude-only component flag must route to Claude from any position. Forwarding
# it to the Codex installer would abort the run after Claude had already finished.
trailing_flag_home=$(fresh_home dispatch-trailing)
if run_dispatcher "$trailing_flag_home" --claude-md-only &&
	run_dispatcher "$trailing_flag_home" --uninstall --claude-md-only; then
	check "Dispatcher routes a trailing Claude-only flag to Claude" \
		test ! -L "$trailing_flag_home/.claude/CLAUDE.md"
	check "Dispatcher routes a trailing Claude-only flag away from Codex" \
		test ! -d "$trailing_flag_home/.codex"
else
	fail "Dispatcher accepts a Claude-only flag in a trailing position"
fi

rule_flag_home=$(fresh_home dispatch-rule)
if run_dispatcher "$rule_flag_home" --instructions-only --instructions-as-rule; then
	check "Dispatcher --instructions-as-rule installs the Claude rule" \
		test -L "$rule_flag_home/.claude/rules/dotfiles.md"
	check "Dispatcher --instructions-as-rule still installs Codex" \
		test -L "$rule_flag_home/.codex/AGENTS.md"
else
	fail "Dispatcher forwards --instructions-as-rule without aborting the Codex install"
fi

# With no routing flag the dispatcher runs both installers. Every case above routes
# to exactly one, so a regression in the fall-through would ship Codex uninstalled.
both_home=$(fresh_home dispatch-both)
if run_dispatcher "$both_home" --skills-only; then
	check "Dispatcher with no routing flag installs Claude skills" \
		test -L "$both_home/.claude/skills/$enabled_skill"
	check "Dispatcher with no routing flag installs Codex skills" \
		test -L "$both_home/.agents/skills/$enabled_skill"
	# Running both installers over one home is the only place the two platforms can be
	# seen disagreeing about a name: Codex gets ours, Claude keeps its bundled one.
	codex_only_skill=$(first_codex_only_skill)
	if [[ -n "$codex_only_skill" ]]; then
		check "Codex installs Codex-only skill $codex_only_skill" \
			test -L "$both_home/.agents/skills/$codex_only_skill"
		check "Claude leaves its bundled $codex_only_skill skill alone" \
			path_absent "$both_home/.claude/skills/$codex_only_skill"
	else
		fail "A Codex-only skill exists to test"
	fi
else
	fail "Dispatcher runs both installers by default"
fi

# The guard that refuses to replace a real file or directory is what replaced the old
# rm -rf. Every unmanaged fixture above is a symlink, so that branch never runs there.
claude_dir_home=$(fresh_home guard-claude)
mkdir -p "$claude_dir_home/.claude/skills/$enabled_skill"
echo "hand-written" >"$claude_dir_home/.claude/skills/$enabled_skill/SKILL.md"
if HOME="$claude_dir_home" "$CLAUDE_INSTALLER" --skills-only >/dev/null 2>&1; then
	check "Claude install leaves a hand-written skill directory in place" \
		test ! -L "$claude_dir_home/.claude/skills/$enabled_skill"
	check_eq "Claude install preserves a hand-written skill's contents" \
		"$(cat "$claude_dir_home/.claude/skills/$enabled_skill/SKILL.md")" "hand-written"
else
	fail "Claude skill install tolerates a hand-written directory"
fi

codex_dir_home=$(fresh_home guard-codex)
mkdir -p "$codex_dir_home/.agents/skills/$enabled_skill"
echo "hand-written" >"$codex_dir_home/.agents/skills/$enabled_skill/SKILL.md"
if HOME="$codex_dir_home" "$CODEX_INSTALLER" --skills-only >/dev/null 2>&1; then
	check "Codex install leaves a hand-written skill directory in place" \
		test ! -L "$codex_dir_home/.agents/skills/$enabled_skill"
	check_eq "Codex install preserves a hand-written skill's contents" \
		"$(cat "$codex_dir_home/.agents/skills/$enabled_skill/SKILL.md")" "hand-written"
else
	fail "Codex skill install tolerates a hand-written directory"
fi

echo ""
echo "Results: $passes passed, $failures failed"
[[ "$failures" -eq 0 ]]
