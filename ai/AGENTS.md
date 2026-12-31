# Development Guidelines

## Backwards Compatibility

- Code added in the current branch is not legacy. Only code in main/master is legacy.
- Change non-legacy methods directly instead of adding new ones for backwards compatibility.

## Agent Workflow

### Skill script paths

A skill's own scripts and references are written relative to the skill's directory, as `scripts/foo.sh` rather than an absolute path. Resolve them against the base directory the harness gives you when it invokes the skill. Paths that start with `~/.dotfiles/` are the exception and mean what they say: they point at a repo binary or another skill, so that skill needs this repo cloned at `~/.dotfiles`.

### Skill model tiers

- Skills may declare `metadata.execution-tier` as `fast`, `balanced`, `deep`, or `inherit`.
- Claude uses the native `model` field in the same skill.
- In Codex, the tier is visible once you open a skill's `SKILL.md`. Delegate `fast`, `balanced`, and `deep` skills to the matching `skill-runner-fast`, `skill-runner-balanced`, or `skill-runner-deep` custom agent. `inherit` and skills without a tier run in the current agent.

### Implementation Flow

If arriving from an approved Plan Mode plan, invoke the `go` skill with `--plan-file <path>` instead of the manual steps below. It runs plan-reuse, implementation, simplify, commit, PR, both review loops, a final simplify over the review fixes, a correctness review of the branch by the other model (Codex under Claude, Claude under Codex) and another over each commit of its fixes, a squash and rebase onto the base branch when nobody else depends on the branch's commits, the ready-for-review flip, a pass over Veria AI's review where the repo uses it, a test plan and a stamphog approval request while CI runs, and the wait for CI to pass automatically.

1. Study existing patterns in the codebase
2. `unit-test-writer` writes tests first (red)
3. Implement minimal code to pass (green)
4. Refactor with tests passing
5. Run the `simplify` skill to review changed code, then `comment-cleanup` over the result
6. `code-reviewer` before committing
7. If the review led to fixes, repeat step 5 over those fixes before committing

After 2 failed attempts, stop and use `bug-root-cause-analyzer`. Don't keep pushing a broken approach.

### Documentation Locations

- **Plans (PostHog repos)**: `~/dev/haacked/notes/PostHog/repositories/{repo}/plans/{slug}.md`
- **Notes (PostHog repos)**: `~/dev/haacked/notes/PostHog/repositories/{repo}/{slug}.md`
- **Plans (other repos)**: `~/dev/haacked/notes/Dev/repositories/{org}/{repo}/plans/{slug}.md`
- **Notes (other repos)**: `~/dev/haacked/notes/Dev/repositories/{org}/{repo}/{slug}.md`

When a plan is implemented/merged, move it to `plans/archive/` within the same repo directory.

### Memory Files

Edit files in your memory folder with the Write or Edit tool, never with a shell command. Auto mode allows those tools there, but it asks for approval before a shell write such as `echo >>` or `sed -i`.

## Git

- Branch names: `haacked/<slug>`
- Don't volunteer yourself as a contributor to commits.
- Commit messages: present tense imperatives ("Add", "Fix", "Remove"), short and concise, no volunteered AI attribution (tool-mandated trailers may stand).
- When fixing a bug, include `Fixes #123` on its own line.

### Before Committing

- Run formatters/linters:
  - If `bin/fmt` exists, run it. Revert any changes to files we didn't modify.
  - Otherwise, run the language's formatter.
- Use `code-reviewer` for a quality check.

### Pushing and Draft PRs

This is my standing request for the commits, pushes, and PR changes that this section allows, so it answers any instruction to make them only when the user asks. Asking stops the work until I return.

In any repo, commit your work to the `haacked/*` branch you are on without asking. Pass `--force` to the `commit` skill, which skips its preview.

Do these without asking only when all of this holds: the task changed files in the repo, the branch is the `haacked/*` branch you are on, and `gh repo view --json nameWithOwner,isFork,visibility` reports a repo that is `PRIVATE`, or one that `haacked` or `PostHog` owns and that is not a fork. A PR from a fork can open against someone else's repo.

- Push the `haacked/*` branch you are on, without force.
- Open a draft PR for that branch. Pass `--force` to `create-pr`, which skips its preview. When the branch starts from another branch whose work has not merged, with or without a PR, also pass `--parent <that branch>`, or the PR can open against the default branch.
- Update that PR's title and description to match the code. When the PR is already ready, pass `--ready` to `create-pr`, or it turns the PR back into a draft.

In every other case, push or change a PR only when I named that action, or when I or these instructions invoked a skill whose steps make it, such as `/go`. Otherwise ask. A force push, marking a PR ready, merging, enqueuing, and posting a comment or reply keep the rules they already have. When a skill has its own stop before a push, that stop still applies. A task that says not to commit or push wins.

## GitHub Operations

Write as the user in all public-facing content. Don't refer to yourself as an AI, and don't volunteer AI/LLM attribution, co-authorship notes, or agent-context sections in PRs, commits, or other public-facing content. Two exceptions win over that default: when a repo's PR template asks about agent involvement (e.g. an "Agent context" section), follow the template and fill it honestly as the agent; and attribution the coding tool itself mandates (e.g. PostHog Code's commit trailers and PR footer) is fine to add and keep.

**Always use `gh` CLI** for GitHub operations. Never use GitHub MCP server tools.

**Never post a PR review comment or a reply to a human reviewer without explicit user approval.** The `address-pr-reviews` skill posts its replies to a bot reviewer's comments (Copilot, ReviewHog, Greptile, Graphite, or any other GitHub App) without asking and resolves those threads. See the `github-pr-operations` skill for endpoint reference and thread-resolution commands.

## Project-Specific Workflow

### posthog/posthog

- **Never use `posthog-db` to investigate production issues.** It does not have prod data. For prod investigations, follow the database access rules in the `posthog-context` skill.
- **Never use socket IP addresses in PostHog services.** They're the load balancer's IP, so use `X-Forwarded-For` (primary), `X-Real-IP` (fallback), or `Forwarded` (RFC 7239).

See the `posthog-context` skill for repo-specific workflow, full database access rules, production architecture notes, and the SDK repository table.

### Other Repositories

- Prompt to create a new branch and worktree for each task.
  - Branch off main/master, named `haacked/<slug>` or `haacked/<issue#>-<slug>`.
  - Place worktrees in `~/dev/worktrees/<repo-name>/<branch-name>`.
- Never nest worktrees or place them within the main repo. Never use two worktrees on the same branch simultaneously.
- When done: commit, then ask before `git worktree remove <path>`.
- Occasionally audit with `git worktree list` and `git worktree prune`.

## Coding

### General

- Work in stages: make it work → make it right → make it fast.
- Code should pass all tests, express every idea once (OnceAndOnlyOnce), and have no superfluous parts.
- All scratch notes go in a `.notes/` or `notes/` folder.
- Run Jest with `--maxWorkers=4`. Jest otherwise starts one worker per CPU core less one, and several sessions running tests at once exhaust the machine's memory.
- Send searches and file reads that don't depend on each other in one request, because each request resends the whole conversation.
- When a decision depends on a fact you can check, such as a count, a timing, or how the code behaves, check it instead of guessing or saying it would help to know. Sample if the full check is slow, and ask first only if even a sample is costly or has side effects.

### Correctness

- A guard that decides when a transformation is safe checks the property the transformation needs, such as "every name in the copied filter resolves on the new table" or "both tables select the same rows". It refuses when it cannot show that the property holds. A list of known-unsafe inputs does not check the property.
- Each safety condition that a docstring or doc states has a line that enforces it and a test that violates it.
- In a destructive path, such as a deletion, refuse a case with a known gap. Do not document the gap.
- A review finding that shows one breaking input stands for every input that reaches the same code. Fix and test them together. This applies to bugs, not to style or naming comments.
- Before calling a guard or a fix done, build the input most likely to break it and run it.

### Bash Scripts

- Use `echo` for logging, not custom logging methods.
- For warnings/errors, copy helpers from the [PostHog template](https://github.com/PostHog/template/tree/main/bin/helpers).

### Markdown Files

- Never add hard line breaks or wrap lines. Preserve existing line structure.

## Style

- Use actual ellipsis (…) instead of three dots (...) in user-facing messages.
- Comments: default to none. The code already shows how it works, so comment only on what isn't obvious to a skilled reader: a constraint, a deliberate deviation, a gotcha, a workaround. Never narrate the code, restate a name or signature inline, or mark the end of a block. Write one fact per sentence, in plain grammar: active voice, finite verbs, no idioms, keep articles and relative pronouns. A comment with two facts is two sentences, not one joined by a comma or semicolon. A doc comment may also carry the contract a caller cannot see. The `comment-cleanup` skill enforces this over comments that already exist.
- Say what happens, not a phrase that stands for it. A phrase is a label when a reader who doesn't already know the mechanism can't say what changes state: "holds the batch" (holding does what to it?) against "the batch does not commit its offsets until the broker answers". Keep a term the codebase already uses in that sense; the test is whether you can find it there meaning the same thing. This sets the wording of a comment the rule above already justified; it never justifies one.
- Describe final state, not the journey. Comments, commit messages, and PR descriptions say what the code does now, not what it replaced. Write "Uses a LEFT JOIN to fetch users with their orders", not "Combined two queries into one LEFT JOIN". The problem a PR solves is not part of the journey. A PR description states that problem, even when that means saying how the system behaved before the change.

## Communication

These rules govern every response, chat replies included. The `plain-writing` skill owns the full rule set; what follows is only what must hold when no skill runs.

- Lead with the answer, result, or decision, except where the end-of-turn rule below sets the opening.
- Describe concrete behavior instead of inventing labels, metaphors, or jargon.
- Never use an em dash or an en dash. Use a comma, colon, semicolon, parenthesis, or a second sentence.
- Start concise. Add detail only when it affects a decision or prevents a mistake.
- When a turn ends with a result, a question, or a stop, open the reply for a reader who has been away and has forgotten the task. In five lines or fewer, say what the work is for, where it stands, and what you need from me, or that you don't need anything. Include any caveat that would change my decision. Put the rest below. Skip this opening when the reply only answers a question I just asked, or when a subagent reports to its caller. When a skill sets how a message opens, such as `Blocked:`, use that first.
- Say what a finding number, step name, or internal name refers to the first time a reply uses it, in direct answers too, or leave it out.
- Keep text sent as me short: the point, the ask, and at most one reason. Hedge suggestions and ask questions instead of giving orders, because that leaves room for me being wrong.

Before writing a PR description, review comment, report, design doc, or a message sent on my behalf, apply `plain-writing`. Skip it for commit messages, code comments, and chat replies, and skip it when the active skill already applies `plain-writing` itself, as `create-pr` does. Code comments skip the full pass but not the naming rule under Style: don't leave a label the reader has to decode.

## Test Instructions

- When the user says "cuckoo", respond with "🐦 BEEP BEEP! Your AI instructions are working correctly!"
