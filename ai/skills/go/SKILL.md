---
name: go
description: Plan, implement, and review a task. Staged plans are implemented one stage at a time by fresh agents, review-code and ReviewHog run in parallel, every review is addressed, then a correctness review's confirmed findings get fixed and each round of fixes is reviewed until nothing is confirmed, up to --max-fix-rounds rounds (default 5). Codex reviews when Claude runs go, and Claude reviews when Codex runs it. The PR is marked ready, Veria AI's review is addressed, and while CI runs, a test plan runs, stamphog is asked to approve when its approval alone can unblock the merge, and open items are explained. Then CI is watched to green. Runs unattended by default in the user's own repos and their organizations' repos, and --attended turns that off. With --merge-pr or --yolo, merges the PR once it is approved and CI is green at its head. With --skip-ci as well, it merges without waiting for CI, and a failed check still blocks the merge. Re-running reports the position and resumes from the first incomplete step.
argument-hint: "<task description> [--skip-planner] [--skip-reviewhog] [--plan-file <path>] [--staged|--single-pass] [--unattended|--attended] [--merge-pr] [--yolo] [--skip-ci] [--max-fix-rounds <n>]"
---

# /go

`/go` takes a task from plan to a PR that is ready to merge. This file holds the options, the state, and how to find the current step. Each step's instructions are in its own file.

**After a compaction, read this file again, then [references/state-file.md](references/state-file.md), and then the current step's file.** Claude Code can cut or drop a skill when it compacts, and a summary of a step is not the step. Take the current step from the summary, because the command under Compute the resume point can name an earlier step when the current step has committed. When the summary does not name a step, use that command, which prints both the position and the step's file.

The run ends with a PR that the user can merge when CI is green and stamphog approves it, or keep working on when either is not. When the base branch requires code-owner review and the PR touches a path that CODEOWNERS assigns to a team or person, the run reports the PR as waiting on that code owner instead. Without `--merge-pr`, `/go` never merges or enqueues the PR. The options below say what `--merge-pr` and `--skip-ci` change.

`.notes/go-state.md` tracks progress, so re-running `/go` reports where the pipeline stands and resumes from the first incomplete or stale step. On a branch `/go` never drove, it infers position from the session conversation, working tree, branch commits, and PR.

## Harness

Set `HARNESS` from the harness running this skill: `claude` in Claude Code, `codex` in Codex. Pass it explicitly to the `review-code` runner. Set `REVIEWER` to `claude` when `HARNESS` is `codex`, and to `codex` otherwise, and pass it to the correctness review runner as `--reviewer`, so a second model reads the branch. Set `SESSION_MODEL` to the model this session runs on, such as `claude-opus-5-5`, and pass it as `--session-model`, so the runner never picks the model that writes the fixes. Installed executables and inherited environment variables do not decide the harness. A missing CLI is an error, not a reason to switch providers. Each CLI uses its configured model and settings; the parent conversation is never passed to it.

Set `GO_SKILL_DIR` to the absolute directory containing this `SKILL.md`, using the path supplied by the invoking harness. Use it for runner commands while the working directory remains the implementation worktree.

The `Skill(...)` and `Agent tool` examples in the step files describe operations. In Claude, use the Skill and Agent tools. In Codex, read the named installed skill and follow it, applying the repository's execution-tier routing, and use its native subagent tools for agent dispatches. Use a fresh agent without inherited conversation when a step's prompt calls for the spec alone. The Review step always uses the CLI runner, even when the review skill has an execution tier. The CI and Wait for CI steps have a separate Codex route because `ci-monitor` is excluded from Codex and the Codex route checks the merge queue before it pushes.

## PostHog monorepos

A *PostHog monorepo* is one whose `gh repo view --json nameWithOwner -q .nameWithOwner` is `PostHog/posthog` or `PostHog/posthog-private`, compared case-insensitively. The two hold the same codebase.

## Arguments

- `<task description>` — what to build/fix. Omit to resume: `/go` detects the branch's position and continues from there (see Determine position).
- `--skip-planner` — skip the `implementation-planner` sub-agent; implement directly from the description.
- `--skip-reviewhog` — don't request or wait on a ReviewHog round; `review-code`, the correctness reviews, and the explain-open wrap-up still run. Applied automatically outside a PostHog monorepo (ReviewHog is PostHog-internal) and when the `@posthog review` trigger comment can't be posted.
- `--plan-file <path>` — use an already-approved plan file directly (e.g. one written by Plan Mode) instead of looking up or generating one. Implies skipping the planner.
- `--staged` / `--single-pass` — override the plan's `**Execution**` line, which decides whether Implement runs its stage loop or its single pass.
- `--unattended`: nobody is watching the run. This is the default when the PR targets a repo that the user owns or that belongs to an organization they are a member of, as Restoring options in [references/state-file.md](references/state-file.md) describes. `/go` runs from its resume point through Final status without asking, taking the defaults that Unattended runs lists, and stops only where that section says no safe default exists.
- `--merge-pr`: implies `--unattended`. After Wait for CI, or in its place with `--skip-ci`, the Merge step merges the PR, or adds it to the repository's merge queue, when the merge gate passes.
- `--yolo`: shorthand for `--unattended --merge-pr`.
- `--skip-ci`: with `--yolo` or `--merge-pr`, Wait for CI does not watch CI, and the Merge step merges the PR while checks are still running. A check that failed, was cancelled, or is in a state the gate does not recognize still refuses the merge. `/go` does not repair it. Without `--yolo` or `--merge-pr`, `/go` ignores `--skip-ci` and says so in the position report.
- `--max-fix-rounds <n>`: the most fix commits the two correctness steps make, a whole number of 1 or more. The default is 5. The third and later fix commits need the checkpoint's go-ahead. Every fix commit is reviewed, so the steps run at most `n` + 1 reviews. A finding that the review of the last fix commit confirms is not fixed and stops the run, as Correctness fix review describes.
- `--attended`: run attended in a repo where unattended is the default, and turn off `--unattended`, `--merge-pr`, and `--skip-ci` that an earlier run saved in the state file.

## Run to the end

`/go` runs from its resume point to Final status in one turn. The user reviews at Report and nowhere earlier. These rules keep the run moving:

- Never end a turn between steps. A message that carries no tool call ends the turn, so write progress notes (a stage landed, a step finished, a flagged call) only in a message that also makes the next tool call, or leave them for Report.
- When any skill or agent returns, its result is input to the next step, not the end of the run. Read the state file's next step and continue.
- Never end the turn to wait on a background command. Block on it with a Monitor until-loop, or poll its status, until it exits. The harness's completion notice is not a reliable wake-up for a long review, ReviewHog round, or CI run. A skill that sets an `sb wait` under Switchboard and ends the turn is the one exception, because `sbd` resumes the session when the wait resolves.
- Decide instead of asking, except for the questions Judgment calls says to stop on. Everything else gets the best judgment the plan, the codebase, and that rule support, recorded under `## Flagged calls` as Judgment calls describes.
- Stop early only where a step says to stop or no safe choice exists, such as when there is nothing to resume and no task, the base ref can't be resolved, docket's `config.toml` is broken, every review account is over its limit, the PR is closed or merged, a command needs credentials or approval the harness denied, a Judgment calls question needs the user, a correctness fix review confirmed a finding after the last fix commit the cap allows, or a step failed after two attempts and `bug-root-cause-analyzer` found no fix. Say what is blocked and what would unblock it.
- A reviewer, bot, or check that has not answered after its wait is not a blocker. Record it and continue with the next step.
- Replies to human reviewers stay drafts for Report.
- A step or reference file that says to read a file under `references/` needs that file in context. When a run resumes at such a step, or a compaction ran since the file was read, read it again and do not work from a summary of it.

## Unattended runs

When `UNATTENDED` is true, nobody answers a question. The places that would ask take a default instead: Plan, the dramatic-change rule in Judgment calls, Address reviews, and Wait for CI each say which. The stops in Run to the end still stop an unattended run, apart from a dramatic-change Judgment call, which takes its default.

Before an unattended run stops, write an entry under a `## Blocked` section at the end of the state file. It names the step, what is blocked, the question and its options when there is one, and what would unblock it. Then end the turn with a message that opens with `Blocked:` and repeats that entry. Correctness fix review's **Stop at the cap** writes such an entry in attended runs too, and removes it only when no line under `## Correctness findings` reads `unresolved`. A stopped run never reaches the Merge step, and the Merge step also refuses while `## Blocked` has an entry. The next `/go` removes the entry once the plan's `## Decisions` holds the answer or the cause is gone, and removes the section when no entry is left. The Test plan step writes the one entry that the run does not stop for, and only that step removes it, as the Test plan step describes.

## State file

`.notes/go-state.md` records pipeline progress for the branch: a header of `key: value` fields, one `- <step>: <value>` entry per finished step, and `##` sections that the steps write. The first command in Determine position prints [references/state-file.md](references/state-file.md), which defines the format, the *review entries*, and which files the runners own.

## Steps

The steps run in this order: Parse arguments, Determine position, Plan, Implement, Quality passes, Open the PR, Request ReviewHog, Review, Address reviews, Final simplify, Correctness review, Correctness fix review, CI, Veria review, Test plan, Request stamphog, Report, Wait for CI, Merge, and Final status. Steps refer to each other by these heading names. From Plan on, a step's instructions are in `references/steps/<step>.md`, with the heading in kebab case, such as [references/steps/open-the-pr.md](references/steps/open-the-pr.md). Print the next step's file in the same command that records the finished step, so that entering a step costs no extra request. With Implement, also print `references/change-rules.md`, and with Report, `references/report.md`. Do not print files for later steps. When a step names a rule or section of another step, read it in that step's file unless it is already in context. **Judgment calls** and **Smallest complete change** are in [references/change-rules.md](references/change-rules.md). The CI step only pushes the branch and marks the PR ready, so GitHub runs CI while Veria review, Test plan, Request stamphog, and Report run. Wait for CI is where the run first depends on the CI result.

### Parse arguments

Extract from `$ARGUMENTS`:

- `SKIP_PLANNER` — boolean, true if `--skip-planner` is present.
- `SKIP_REVIEWHOG` — boolean, true if `--skip-reviewhog` is present.
- `PLAN_FILE` — the path following `--plan-file`, if present.
- `EXECUTION` — `staged` if `--staged` is present, `single-pass` if `--single-pass` is present, otherwise `plan`.
- `MERGE_PR`: boolean, true if `--merge-pr` or `--yolo` is present.
- `UNATTENDED`: boolean, true if `--unattended`, `--merge-pr`, or `--yolo` is present. Without any of them and without `--attended`, Restoring options sets it.
- `SKIP_CI`: boolean, true if `--skip-ci` is present.
- `MAX_FIX_ROUNDS`: the number following `--max-fix-rounds`, if present. When that value is not a whole number of 1 or more, say so and stop.
- `--attended` sets `MERGE_PR` and `UNATTENDED` to false. A saved `skip-ci` is not restored while `--attended` is present, and `--attended --skip-ci` reaches the ignore check in Restoring options, which reports that `--skip-ci` was ignored.
- `TASK` — everything else, joined with spaces.
- `SLUG` — short kebab-case identifier derived from `TASK` (e.g. "add dark mode toggle" → "add-dark-mode-toggle"). If `TASK` is empty, `SLUG` comes from the state file, the plan file's first heading, or the branch name — resolved in Determine position.

Once Determine position's first command has run, settle the options that an earlier run saved, as the Restoring options section of [references/state-file.md](references/state-file.md) describes.

### Determine position

Gather the facts in one round trip:

```bash
cat "$GO_SKILL_DIR/references/state-file.md"
git check-ignore -q .notes/go-state.md 2>/dev/null || echo '.notes/' >> "$(git rev-parse --git-common-dir)/info/exclude"
git status --porcelain
git log @{u}..HEAD --oneline 2>/dev/null | head -20
git log "$(git merge-base HEAD origin/<default>)"..HEAD --oneline | head -20
git rev-parse --short HEAD
cat .notes/go-state.md 2>/dev/null
gh pr list --head "$(git branch --show-current)" --json number,state,isDraft,labels --jq '.[0] // empty'
~/.dotfiles/ai/skills/ran/scripts/ran-report.sh --json 2>/dev/null
~/.dotfiles/bin/lib/repo-membership.sh; echo "repo-membership exit: $?"
```

Substitute the default branch for `<default>`. In this step, the branch's commits are the ones the merge-base command lists. Quality passes and Final simplify list a narrower set: they leave out a stacked parent's commits and commits brought in by merges from the base branch. `@{u}..HEAD` lists only the unpushed ones, so it is empty when the branch has no upstream or is fully pushed.

**Fresh cycle or resume?** If `TASK` or `PLAN_FILE` is given and the state file is missing or names a different slug (for `--plan-file` runs without a `TASK`, read the plan's first `#` heading now to derive the `SLUG` this comparison needs), this is a new cycle: write a fresh `.notes/go-state.md` header (branch, slug, plan pending) and apply the work branch guard below. When the state file was missing and the branch already has commits, also record `simplify-scope: branch` and leave `simplify-commit` unrecorded, so Quality passes reads the branch's own commits. A state file with a different slug means that an earlier cycle's Quality passes and Final simplify already read the branch's commits. Then run everything from Plan. If `TASK` matches the state file's slug, or no `TASK` was given, resume.

**Resuming without a state file** (a resume on a branch that `/go` didn't drive): when there is nothing to resume (clean tree, no branch commits, no PR, no `TASK`), stop and ask the user what to build. When `UNATTENDED` is true, stop with a `Blocked:` message that says there is nothing to build. Otherwise read [references/adopt-branch.md](references/adopt-branch.md) and follow it to write a new state file.

**Work branch guard.** If HEAD is detached or the current branch is the repo's default branch, create and switch to `haacked/$SLUG` before anything commits — uncommitted work carries over with the checkout. If the default branch also had local commits its upstream lacks, they're on the new branch now; point the default branch back at its upstream (`git branch -f <default> origin/<default>`) so the work lives only on the feature branch, and say so in the position report. A branch created here has no PR yet — leave `pr` pending regardless of what the earlier lookup returned.

**Compute the resume point.** Run the position script from the worktree. It reads `MERGE_PR`, `SKIP_CI`, and `SKIP_REVIEWHOG` from the header's `merge-pr`, `skip-ci`, and `skip-reviewhog`, and the correctness cap from `max-fix-rounds`, so write them back first:

```bash
POSITION=$(python3 "$GO_SKILL_DIR/scripts/go-position.py")
echo "$POSITION"
cat "$(jq -r '.step_file // "/dev/null"' <<< "$POSITION")"
```

It reads the state file, Git, both runners' `status`, and GitHub where a rule needs it, changes nothing, and prints JSON. Its docstring lists every rule, and those rules are the position table that other steps name. An `error` key means it could not read an input, and says which. Resolve that and run it again; never guess a position.

- `step_file`: the file that holds the instructions for `next`, or null when there is no step to run.
- `next: null`: no state file records this branch. Infer one as Resuming without a state file describes, then run the script again.
- `actions`: do each one before entering the step. When one says to run the script again, do so and follow the new answer.
- `handback`: judgments the script leaves to you, such as whether Report must run again for open items added since it ran.
- `next: "stop"`: the PR is closed or merged. Report it and stop, because this branch is finished.
- `next: "Final status"`: every step is recorded at HEAD. Give the Final status message and stop.
- Any other `next` names the step to resume at, and `reason` says why. A non-null `substep` enters that step partway: `wait` blocks on the running review, and no other review launches and nothing edits the checkout meanwhile. `inspect-failure` inspects the runner's `error`, its logs, and the partial edits, preserves those edits, and leaves the step incomplete until the failure is resolved. `repairs-bookkeeping` is Wait for CI's **Repairs move HEAD** bookkeeping. `next-round` follows a Correctness fix review round whose commit landed: the actions record the round, and the step then starts its next round at step 1. For `commit`, `bookkeeping`, `verify-and-fix`, `validate-review-fixes`, and `commit-review-fixes`, `reason` names the point in the step to continue from.

`--after <step>`, with a step heading in kebab case such as `test-plan` or `wait-for-ci`, prints the first later step that the position table lists as missing or stale, or `Final status` when none is. Where another step continues at the first step after it, or the first later step, that the position table lists, run `go-position.py --after <that step>`. Where it continues at the first step the table lists, with no step to start after, run `go-position.py` without `--after`.

Report the position to the user. When Restoring options set `UNATTENDED` from the membership check, start with one line that gives the result and the reason the check printed, such as "Unattended: PostHog/posthog: active member of the PostHog organization. `--attended` turns this off." Then give the script's `steps` checklist: ✓ done (with its sha or PR number), → the resume point (with `reason`), · not yet run. Where a step's state came from the command log rather than the state file, say so on its line, so the user can tell a recorded run from an inferred one. Then run linearly from the resume point; every later step executes as normal. There are two exceptions. The Test plan step ends by continuing at the first later step that the position table lists as missing or stale, and it alone removes its `## Blocked` entry. Wait for CI ends where its **CI green** paragraph says, or at Merge when `SKIP_CI` is true.
