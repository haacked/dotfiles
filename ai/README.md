# AI Settings

This directory contains shared configuration for Claude Code and Codex. Skills, agent instructions, global guidance, and MCP server definitions have one canonical source; the installers handle each platform's file layout and metadata.

## Installation

Run `install.sh` to configure both platforms:

```sh
ai/install.sh
```

Install one platform with `--claude-only` or `--codex-only`. Component flags such as `--skills-only`, `--agents-only`, `--mcp-only`, `--instructions-only`, and `--no-mcp` are forwarded to the selected installers. The platform installers can also be run directly as `install-claude.sh` and `install-codex.sh`.

Re-run `ai/install.sh` after pulling. Skills reach repo binaries and each other through `~/.dotfiles/ai/skills/…`, and the matching tool-permission entry only lands when the installer runs; until then those calls prompt for approval.

The installers preserve regular files and unmanaged symlinks in the destination directories, and report any destination they could not claim. Uninstall removes only links and generated agent files owned by this repository; MCP servers and hand-written configuration remain in place.

## Automation account

The scheduled jobs in `bin/` (standup, sprint-status, triage, ops-report, vault-ingest, pr-followups, and the Claude engine of review-all-prs) can run under a second Claude account, so their usage counts against that account's limits instead of the default login's. That account has its own config directory, `~/.claude-automation`. Before each job runs `claude`, it checks that the directory is signed in, sets `CLAUDE_CONFIG_DIR` to it, and logs the account's email and organization. When the directory is missing or not signed in, the job runs on the default login and logs a warning. The `review-code --fix` child that `/go` starts runs on the accounts that docket's `config.toml` lists, so naming this directory in its `claude_config_dir` runs those reviews on this account too.

`install-claude-automation.sh` creates the directory, links `CLAUDE.md`, `agents`, `commands`, `plugins`, `settings.json`, and `skills` back to `~/.claude`, and installs the MCP servers into it. The automation account keeps its own session transcripts in `~/.claude-automation/projects`, so a session resumes only under that account. When a job ran under a non-default config directory, its DM footer and its service script's `status` print the resume command with `CLAUDE_CONFIG_DIR` set to that directory. The service script's `resume` command runs under the account the job ran under. After the script runs, sign the directory in:

```sh
CLAUDE_CONFIG_DIR=~/.claude-automation claude
```

Run `/login` with the automation account and confirm it with `/status`. The jobs send Slack messages through the claude.ai Slack connector, so that account must have Slack connected on claude.ai; on a Team plan, an org owner may have to allow the connector first. `CLAUDE_CONFIG_DIR=~/.claude-automation claude mcp list` shows `claude.ai Slack` as connected once it is ready, and `/mcp` authenticates any other server that asks. A `claude setup-token` token does not work for this account, because it cannot load claude.ai connectors.

## Shared sources

- `AGENTS.md` contains global instructions and is linked as `~/.claude/CLAUDE.md` and `~/.codex/AGENTS.md`.
- `skills/` is linked into both `~/.claude/skills/` and `~/.agents/skills/`. A skill refers to its own scripts relative to its directory so it resolves under either agent; an absolute `~/.dotfiles/…` path means it reaches outside itself, to a repo binary or another skill. Codex exclusions live in `codex/excluded-skills.txt`; they cover configuration workflows, orchestrators that still depend on Claude-only slash commands or external Claude skills, and skills whose `allowed-tools` fence matters because they read untrusted input, since Codex has no per-skill tool scoping.
- `codex/skills/` is linked into `~/.agents/skills/` only. It holds skills that exist because Claude bundles its own workflow under that name, so shipping ours to Claude would override the bundled one. Both roots land in the same destination directory, so a name may appear in only one of them.
- `agents/` contains the canonical Markdown agent definitions. Claude consumes them directly and `bin/render-codex-agents.py` converts them to Codex TOML.
- `mcp-servers.sh` defines the MCP inventory once while each installer uses its platform's registration command.
- `config/github-accounts.tsv` records, per GitHub org, which accounts are bots and which are humans when `bin/lib/github-accounts.sh` can't tell on its own. That helper treats a `[bot]` login as a bot and a member of one of the org's teams as a human. `/sync-branch` asks about any other account and adds the answer here.

## Portable skills

A cloud agent run uploads one skill folder into a sandbox that has no clone of this repo, so a skill listed in `ai/helpers/portable-skills.sh` has to work with nothing but its own directory. Such a skill carries a copy of every helper it calls under its `scripts/` and a copy of every skill it hands a pass to under its `references/`, and its `SKILL.md` names no path outside that folder. The same `SKILL.md` also names no other skill with a leading slash, because PostHog Desktop reads `/other-skill` as a dependency and refuses the upload when that skill is a symlink the user did not select. A step that reads the bundled copy never raises that dependency, and it runs the same way whether or not the harness has the skill installed. `wait-for-pr-reviews` and `address-pr-reviews` are portable today.

Edit a helper or a vendored skill where the table says it comes from, then run `ai/bin/sync-portable-skills.sh` and commit the refreshed copies. Editing the copy instead loses the edit to the next sync, so `--check` names the source file to open. A copy and a hand-maintained file sit side by side and look alike, so `PORTABLE_SKILL_OWN_FILES` in the same table file lists the files a skill owns. Both lists write each path relative to the skill's own directory. Anything in the folder that neither list names is what a renamed or deleted row leaves behind: `--check` reports it, and a plain run deletes it. The reverse also fails: a file added to a vendored skill that no row copies is reported, because every other check starts from the table and would pass while the bundle fell behind. A source skill's own tests and its `__pycache__` are the two things that never travel.

A `references/<skill>/` copy keeps the source skill's folder shape, so a relative path written inside its `SKILL.md` resolves against the copy. The copy is verbatim, which is what lets `--check` compare it with `cmp`, so whatever the source skill names outside itself travels with it: a `~/.dotfiles/` path behind an argument this caller never passes, or a file such as `AGENTS.md` that the skill reads when the run has one. A skill worth vendoring says what to do when that file is absent, because the sandbox holds nothing but the folder. The lint below scans the folder's own root `SKILL.md` alone, which is also the one file PostHog Desktop reads for dependencies.

CI enforces all three rules: the same script with `--check` rejects a copy that is missing, stale, wrongly permissioned, or undeclared, and a source file that no copy carries, `ai/tests/test-portable-skills.sh` rejects a `SKILL.md` that reaches outside its folder, and each skill's `scripts/tests/test-portable-skill.sh` runs the copied folder with an empty environment so anything left reaching outside it fails there. Those last two guards have tests of their own, `ai/tests/test-portable-skills-lint.sh` and `ai/tests/test-portable-sync.sh`, which drive them over fixture trees so their reject branches run.

## Staged implementation

When `implementation-planner` marks a plan with two or more stages `**Execution**: staged`, `go` implements it one stage at a time. The planner marks a plan staged only when one session would run out of context before it finished the work, and `go --staged` or `--single-pass` overrides its choice. A fresh agent writes each stage, a second fresh agent checks it against the stage's success criteria and `Check` command, and the parent commits it, so an interrupted run resumes in the stage it stopped in. `implementation-planner` writes the `Check` command and a `## Decisions` section that the stage agents follow.

## Fresh review processes

`go` supports Claude Code and Codex. It passes its current harness explicitly to `skills/go/scripts/run-review.py`, which starts a fresh review in the same checkout. Claude uses print mode; Codex uses `exec`. Both save the review result under the checkout's `.notes/` directory so the parent can resume at validation after a context clear. The runner requires Python 3.11 or later and the selected CLI on `PATH`; it never substitutes the other harness. The installed `review-code` skill must support `REVIEW_CODE_REVIEW_DIR`; update it from its source repository with `bin/setup` if the runner reports an older installation. Review sessions, reports, temporary checkouts, and hook files stay under each attempt in `.notes/go-reviews/`. The Codex child receives no write grants for shared review caches. After success, the parent copies the report into the shared review history, where it survives removal of the implementation worktree. A Claude review runs on the accounts that docket's `config.toml` names in `claude_config_dir` and `claude_fallback_config_dirs`, in the order docket's rotation picks them. The runner skips each account that a usage limit in docket's `limits.jsonl` still applies to. A limit applies to every config directory signed in to the login (one account in one organization) that docket recorded it with. `run-review.py accounts` prints that rotation, the limits docket recorded, and the order a review would try the accounts in now, as JSON, and `usage-all` shows it below each account's usage. Without a docket config, the review runs on the current account. The runner refuses an account that is not signed in or has no `review-code` skill. When an account hits its usage limit before the review edits any files, the runner reviews again on the next account that is signed in to a different login, and then on the current account if the list leaves it out. A run with `--since-run <run-id>` copies that earlier run's report into its own attempt and asks `review-code` for an `--append` review of the changes since that report. After a successful review, the runner copies the review's token-usage rows into the shared `token-usage.jsonl` with the `go` run IDs added, because the copy under `.notes/go-reviews/` is deleted with the worktree.

After Address reviews and Final simplify, `go` runs a correctness review on the model that isn't running `go`: Codex when Claude runs it, and Claude when Codex runs it. `skills/go/scripts/correctness-review.py` takes the reviewer as `--reviewer`, runs it at the reasoning effort `--effort` names (max by default; `go` passes max or high from `review-tier.py --purpose review-depth`) with skills and plugins turned off, and gives it `skills/go/scripts/correctness-review-prompt.md` with the commit range and the PR's title and body. `--reviewer codex` starts `codex exec` on the GPT-6.2-Astra model in Codex's read-only sandbox, with skills (`skills.include_instructions=false` and `--disable skill_search`), plugins, and subagents turned off. `--reviewer claude` starts `claude -p` on Fable, with Opus as its fallback, with settings files, skills, plugins, and MCP servers turned off and only the read and search tools. Its prompt carries the commit log and the diff, because a shell would let it write files, so it cannot run the tests. The reviewer returns findings as JSON (file, line, severity, what breaks, and the input that breaks it). The runner fails the review when the reviewer edits the checkout or returns findings that do not match the schema, and it stops with an error when the reviewer's CLI is missing or signed out and no `--fallback-reviewer` can run in its place. `go` verifies each finding, fixes the confirmed ones itself, and then runs a second review over only those fixes. Each finished correctness review writes a `correctness-review` record for `/ran`, where the row is optional. `skills/go/scripts/review_runner.py` holds the process, lock, and file-safety helpers that `run-review.py` and `correctness-review.py` share.

`address-pr-reviews` runs the same runner over the commits it makes whenever it changes code, from copies of `correctness-review.py`, `review_runner.py`, and the prompt in its own `scripts/`, and it picks the reviewer the same way. It passes `--effort high`, because its fixes are small, and `--base` as the commit the pass started at, so a second pass by `wait-for-pr-reviews` reviews only its own commits. It also passes `--fallback-reviewer` with its own harness and `--session-model` with its own model. When the reviewer's CLI is missing or signed out, the runner then reviews on the harness's own CLI with a model other than the session's, and returns a `warning` that the skill puts at the top of its summary. It passes `--namespace address-pr-reviews`, which keeps its state in `.notes/address-pr-reviews-correctness-review-state.json` so it never replaces the state of a `go` review, and `--allow-detached`, because an agent harness checks the PR head out detached. It fixes the findings it confirms before it pushes, and the reviewer does not review those fixes again. When neither CLI can run, the checkout carries changes the skill didn't make, or the review fails twice, the skill skips the review and names the reason at the end of its summary. `go` passes `--no-correctness-review`, because its own correctness review reads the same commits later.

`skills/go/scripts/review-tier.py` decides whether three late steps run, and how deep go's reviews go. Its `review-depth` purpose returns `deep` for a risky path, an uncertain change, an added data-deletion line in a code file (test files often add `rm -rf` to clean up), more than 300 changed code lines, or a plan whose `**Review depth**` line holds anything but `standard`, and `standard` otherwise. A brief or a plan with no such line lets the diff decide, and a plan it cannot read gives `deep`. It never skips. go sizes the ReviewHog round and Correctness review from its answer over the branch: a Deep round and max effort for `deep`, a Standard round and high effort for `standard`. Correctness fix review asks it again over only the fix commits, so its effort can differ from Correctness review's. Correctness fix review skips its review only for a small change to docs or tests that touches no risky path (such as a migration, a public API, auth, or infra) and makes no uncertain change (such as a rename or a deleted file). Final simplify skips its pass when the review fixes change a few lines or only docs. Test plan writes a manual test plan only for a change of more than 20 code lines that touches a UI file, a HogQL file, or at least three components. A change whose only signal is the component count skips the plan when it adds at least as many test lines as code lines. Prompt files, such as a `SKILL.md` or any file under `skills/`, count as code, and so does any file the script does not recognize as docs or tests. The line limits are constants at the top of the script. The Report step lists every skipped step and the commits no reviewer read.

On PostHog/posthog in Claude Code, the Test plan step runs the plan in a visible Chrome through the `test-plan-runner` agent. `skills/go/scripts/devbox-stack.py` serves the branch's stack from the labeled devbox that `bin/hogli devbox:worktree` created for the worktree. The step never creates or destroys a devbox, and it never commits or edits the PR. `configure-tool-permissions.sh` allows the `mcp__chrome-devtools__*` tools, so an unattended run meets no permission prompt.

## Model tiers

Skills retain Claude's native `model` field and declare a provider-neutral `metadata.execution-tier`. Codex global instructions route pinned skills through the corresponding custom runner:

| Tier | Claude | Codex | Reasoning effort |
| --- | --- | --- | --- |
| `fast` | Haiku | `gpt-5.6-luna` | `low` |
| `balanced` | Sonnet | `gpt-5.6-terra` | `medium` |
| `deep` | Opus | `gpt-5.6-sol` | `high` |
| `inherit` | Parent model | Parent model | Parent effort |

The machine-readable mapping lives in `codex/model-tiers.conf`. The agent renderer uses it for both converted Markdown subagents and generated skill-runner agents.

## Switchboard

When `SB_SESSION_ID` is set, the session runs under Switchboard. `ci-monitor` and `wait-for-pr-reviews` then call `sb wait` and end the turn instead of polling, and `sbd` resumes the session when the wait resolves. They block in a loop instead when `sb wait` fails, and `ci-monitor` also does on an unattended run or after a check fails. The loop calls `sb wait --block`, and falls back to the `gh-events` daemon outside Switchboard or when `sb` can't reach `sbd`. `/sessions` reads `sb ls --json` for the sessions that `sbd` manages. `ai/tests/test-switchboard-skills.sh` checks that each skill names both paths.

## Tests

Run every test in the repo with:

```sh
script/test
```

`script/test [dir]` runs the tests under one directory instead, for example `script/test ai`. The runner finds every `test-*.sh` and `test_*.py` that git tracks or would track, runs shell tests with bash and Python tests with pytest, and exits non-zero when any test fails. CI runs it in `.github/workflows/test.yml`, so a new test runs in CI without a change to the workflow. `script/test` skips the helper files in its `excluded` list, which match the pattern but hold no tests. Add a new sourced helper there. CI also runs `ai/bin/sync-portable-skills.sh --check`, which is a check rather than a test.

`test-skill-spec.sh` validates every skill against the agentskills.io spec: directory name equals the frontmatter `name`, `description` is 1–1024 characters, and frontmatter only uses spec keys plus this repo's own extensions (`argument-hint`, `model`, `color`). Skills listed in `codex/excluded-skills.txt` also carry `compatibility: Designed for Claude Code (or similar products)` so spec-aware clients know they are Claude-only.
