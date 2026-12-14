---
name: go
description: Plan, implement, and review a task end-to-end. Staged plans are implemented one stage at a time by fresh agents, review-code and ReviewHog run in parallel, every review is addressed, then a correctness review's confirmed findings get fixed and the reviewer reviews each round of fixes until it confirms nothing, for up to five rounds or the number --max-fix-rounds gives. Codex reviews when Claude runs go, and Claude reviews when Codex runs it. The PR is pushed and marked ready, Veria AI's review is addressed, and while CI runs, a test plan runs, stamphog is asked to approve when its approval alone can unblock the merge, and open items are explained. Then CI is watched to green. With --merge-pr or --yolo, runs unattended and merges the PR once it is approved and CI is green at its head. With --skip-ci as well, it merges without waiting for CI, and a failed check still blocks the merge. Idempotent, so re-running reports where the pipeline stands and resumes from the first incomplete step.
argument-hint: "<task description> [--skip-planner] [--skip-reviewhog] [--plan-file <path>] [--staged|--single-pass] [--unattended] [--merge-pr] [--yolo] [--skip-ci] [--max-fix-rounds <n>]"
---

# /go

End-to-end orchestrator: plan → implement (one stage at a time when the plan is staged) → simplify → commit → open draft PR → request a ReviewHog round → run `review-code --fix` while ReviewHog works → address every review comment → simplify the review fixes → run a correctness review over the branch on the other model and fix what it confirms → review each commit of those fixes and fix what that review confirms, until a review confirms nothing or the cap of fix commits exists (five, or the number `--max-fix-rounds` gives, with a checkpoint before the third), and stop before the push when the review of the last one still confirms a finding → push the branch and mark the PR ready, which starts CI → where Veria AI reviews the PR, wait for its review of the head and address it once → while CI runs, write a manual test plan when the change warrants one (in a PostHog monorepo, run it in a browser against the branch's devbox), request a stamphog approval unless a code owner has to review the PR, and explain the open items that need the user's judgment → unless `--skip-ci` skips the wait, wait for CI to finish, repairing failures; a repair moves HEAD, so the test plan and the stamphog verdict run again at the new head → with `--merge-pr`, merge the approved PR once CI is green at its head, or with `--skip-ci` as well, merge it without waiting for CI → give the final CI and merge status.

The run ends with a PR that the user can merge when CI is green and stamphog approves it, or keep working on when either is not. When the base branch requires code-owner review and the PR touches a path that CODEOWNERS assigns to a team or person, the run reports the PR as waiting on that code owner instead. Without `--merge-pr`, `/go` never merges or enqueues the PR. With it, the Merge step merges or enqueues the PR, and only when the merge gate finds it approved at its current head with CI green. With `--skip-ci` as well, the gate also accepts checks that are still running. A failed, cancelled, or unrecognized check still refuses the merge.

The pipeline is idempotent. `.notes/go-state.md` tracks progress, so re-running `/go` reports where the pipeline stands and resumes from the first incomplete or stale step. On a branch `/go` never drove, it infers position from the session conversation, working tree, branch commits, and PR, then proceeds as if it had been running all along.

## Harness

Set `HARNESS` from the harness running this skill: `claude` in Claude Code, `codex` in Codex. Pass it explicitly to the `review-code` runner. Set `REVIEWER` to `claude` when `HARNESS` is `codex`, and to `codex` otherwise, and pass it to the correctness review runner as `--reviewer`, so a second model reads the branch. Set `SESSION_MODEL` to the model this session runs on, such as `claude-opus-5-5`, and pass it as `--session-model`, so the runner never picks the model that writes the fixes. Installed executables and inherited environment variables do not decide the harness. A missing CLI is an error, not a reason to switch providers. Each CLI uses its configured model and settings; the parent conversation is never passed to it.

Set `GO_SKILL_DIR` to the absolute directory containing this `SKILL.md`, using the path supplied by the invoking harness. Use it for runner commands while the working directory remains the implementation worktree.

The `Skill(...)` and `Agent tool` examples below describe operations. In Claude, use the Skill and Agent tools. In Codex, read the named installed skill and follow it, applying the repository's execution-tier routing, and use its native subagent tools for agent dispatches. Use a fresh agent without inherited conversation when a prompt below calls for the spec alone. The Review step always uses the CLI runner, even when the review skill has an execution tier. The CI and Wait for CI steps have a separate Codex route because `ci-monitor` is excluded from Codex and the Codex route checks the merge queue before it pushes.

## PostHog monorepos

A *PostHog monorepo* is one whose `gh repo view --json nameWithOwner -q .nameWithOwner` is `PostHog/posthog` or `PostHog/posthog-private`, compared case-insensitively. The two hold the same codebase.

## Arguments

- `<task description>` — what to build/fix. Omit to resume: `/go` detects the branch's position and continues from there (see Determine position).
- `--skip-planner` — skip the `implementation-planner` sub-agent; implement directly from the description.
- `--skip-reviewhog` — don't request or wait on a ReviewHog round; `review-code`, the correctness reviews, and the explain-open wrap-up still run. Applied automatically outside a PostHog monorepo (ReviewHog is PostHog-internal) and when the `@posthog review` trigger comment can't be posted.
- `--plan-file <path>` — use an already-approved plan file directly (e.g. one written by Plan Mode) instead of looking up or generating one. Implies skipping the planner.
- `--staged` / `--single-pass` — override the plan's `**Execution**` line, which decides whether Implement runs its stage loop or its single pass.
- `--unattended`: nobody is watching the run. `/go` runs from its resume point through Final status without asking, taking the defaults that Unattended runs lists, and stops only where that section says no safe default exists.
- `--merge-pr`: implies `--unattended`. After Wait for CI, or in its place with `--skip-ci`, the Merge step merges the PR, or adds it to the repository's merge queue, when the merge gate passes.
- `--yolo`: shorthand for `--unattended --merge-pr`.
- `--skip-ci`: with `--yolo` or `--merge-pr`, Wait for CI does not watch CI, and the Merge step merges the PR while checks are still running. A check that failed, was cancelled, or is in a state the gate does not recognize still refuses the merge. `/go` does not repair it. Without `--yolo` or `--merge-pr`, `/go` ignores `--skip-ci` and says so in the position report.
- `--max-fix-rounds <n>`: the most fix commits the two correctness steps make, a whole number of 1 or more. The default is 5. The third and later fix commits need the checkpoint's go-ahead. Every fix commit is reviewed, so the steps run at most `n` + 1 reviews. A finding that the review of the last fix commit confirms is not fixed and stops the run, as Correctness fix review describes.
- `--attended`: turn off `--unattended`, `--merge-pr`, and `--skip-ci` that an earlier run saved in the state file.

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

`.notes/go-state.md` records pipeline progress for the branch. Update the current entry when a step completes, and save the active stage and next action before starting it. Keep one current value per field. An interrupted run resumes from these records after reconciling them with Git and GitHub:

```markdown
# /go state
branch: haacked/add-dark-mode-toggle
slug: add-dark-mode-toggle
plan: ~/dev/haacked/notes/Dev/repositories/haacked/dotfiles/plans/add-dark-mode-toggle.md
harness: codex
skip-planner: false
skip-reviewhog: false
unattended: true
merge-pr: true
skip-ci: false
max-fix-rounds: 3
execution: plan
active-stage: review-code
next-action: validate-review-fixes
review-state: .notes/go-review-state.json
correctness-run: 0b6e4c2a-5d1f-4e8b-9a3c-7f2d1e6b8a40
correctness-fix-rounds: 2
reviewhog-tier: standard 7e8f9a0..a1b2c3d (212 lines)
correctness-tier: deep 7e8f9a0..9c1d2e3 (risky-auth: app/auth/session.py)
correctness-fix-tier: skip 9c1d2e3..f4a5b6c (14 lines)
reviews-addressed-at: 2026-11-04T17:05:00Z

- implement: done
- simplify-commit: a1b2c3d
- pr: 123
- reviewhog-requested: a1b2c3d
```

Step values are `git rev-parse --short HEAD` captured when the step finished (`done` for `implement`, the PR number for `pr`, the sha at request time or `skipped` for `reviewhog-requested`, the sha followed by `skipped`, `manual`, `passed`, `failed`, or `not-run` for `test-plan`, the sha at the verdict, followed by `codeowners` when a code owner's review gates the PR or `ci-pending` when stamphog did not judge the PR while CI was still unresolved, or `skipped` for `stamphog`, the sha followed by `merged`, `enqueued`, or `refused` for `merge`). `veria` is `skipped`, or the sha followed by `clean`, `fixed`, `timed-out`, `not-started`, or `unchecked`. `ci-started` is the head the CI step pushed and marked ready, and `ci` is recorded only at a head where every check passed. If `branch:` doesn't match the current branch, ignore the file and re-infer as Determine position describes. Restore saved options when resuming without new options; `reviewhog-requested: skipped` also restores `SKIP_REVIEWHOG=true` for older state files. An older state file that records `ci` but no `ci-started` gets `- ci-started: <the ci sha>`, and when it has no `## CI` section, Final status reads its CI line as passed at the `ci` sha. Update `harness` to the current invocation's harness. A resumed pipeline may change harness, but every new `review-code` review must use its current parent harness.

The *review entries* are `reviewhog-requested`, `review-code`, `reviews-addressed`, `final-simplify`, `correctness-review`, `correctness-fix-review`, and `veria`, in pipeline order. When Final simplify, a correctness step, Veria review, or Wait for CI's repairs commit, the step's bookkeeping moves the recorded review entries of the steps before it to the new HEAD, preserving `reviewhog-requested: skipped`, `veria: skipped`, and the outcome after a `veria` sha, so a resume does not send the run back to a review that the step's own commit made stale. Entries of later steps keep their sha, so a later pass still finds them stale.

Persist decisions and references as they arise: the original task or brief, user choices, the plan path, unresolved simplify findings, held replies, review artifact paths, and errors with their next action. Save background agent IDs with their assigned work before continuing. After a restart, check whether those agents are still available and whether their outputs exist before dispatching replacements. Record completed tests against the reviewed commit and working-tree fingerprint. Later edits invalidate those results.

`scripts/run-review.py` owns `.notes/go-review-state.json` and per-attempt files under `.notes/go-reviews/`. Do not edit those files to mark work complete. They record the harness, PR, branch, full input SHA, process status, review artifact, and output fingerprint. The runner saves `running` before launching and `reviewed` only after validating a successful completion and copying the review artifact. `reviewed` means fixes await parent validation, not that the Review step is finished. Keep these files until the pipeline finishes; they let a fresh parent recover without the child conversation.

`scripts/correctness-review.py` owns `.notes/go-correctness-review-state.json`, per-attempt files under `.notes/go-correctness-reviews/`, and the fix log `.notes/go-correctness-review-fix-log.json` in the same way. The fix log holds each review of the current pass, the verdict on each finding, and the checkpoint's decision, and `status` reports the pass under `.loop`. When only a review under the `go-codex-review` names exists, `status` reports it and `run` reuses it while HEAD, the branch, and its findings are unchanged. The next new review writes the new names. `reviewed` means its findings in `findings.json` await the parent's verification. The parent's uncommitted fixes do not make that result stale, but a new commit does. The header's `correctness-run` names the newest correctness review whose findings were verified and fixed, and `correctness-fix-rounds` counts the fix commits the correctness steps made on this pass, as Correctness fix review describes.

## Steps

The steps run in this order: Parse arguments, Determine position, Plan, Implement, Quality passes, Open the PR, Request ReviewHog, Review, Address reviews, Final simplify, Correctness review, Correctness fix review, CI, Veria review, Test plan, Request stamphog, Report, Wait for CI, Merge, and Final status. Steps refer to each other by these heading names. The CI step only pushes the branch and marks the PR ready, so GitHub runs CI while Veria review, Test plan, Request stamphog, and Report run. Wait for CI is where the run first depends on the CI result.

### Parse arguments

Extract from `$ARGUMENTS`:

- `SKIP_PLANNER` — boolean, true if `--skip-planner` is present.
- `SKIP_REVIEWHOG` — boolean, true if `--skip-reviewhog` is present.
- `PLAN_FILE` — the path following `--plan-file`, if present.
- `EXECUTION` — `staged` if `--staged` is present, `single-pass` if `--single-pass` is present, otherwise `plan`.
- `MERGE_PR`: boolean, true if `--merge-pr` or `--yolo` is present.
- `UNATTENDED`: boolean, true if `--unattended`, `--merge-pr`, or `--yolo` is present.
- `SKIP_CI`: boolean, true if `--skip-ci` is present.
- `MAX_FIX_ROUNDS`: the number following `--max-fix-rounds`, if present. When that value is not a whole number of 1 or more, say so and stop.
- `--attended` sets `MERGE_PR` and `UNATTENDED` to false. A saved `skip-ci` is not restored while `--attended` is present, and `--attended --skip-ci` reaches the ignore check below, which reports that `--skip-ci` was ignored.
- `TASK` — everything else, joined with spaces.
- `SLUG` — short kebab-case identifier derived from `TASK` (e.g. "add dark mode toggle" → "add-dark-mode-toggle"). Used in commit messages and planner descriptions. If `TASK` is empty, `SLUG` comes from the state file, the plan file's first heading, or the branch name — resolved in Determine position.

When none of `--unattended`, `--merge-pr`, `--yolo`, and `--attended` is present and Determine position resumes, `MERGE_PR` and `UNATTENDED` come from the state file's `merge-pr` and `unattended`, whatever other options the invocation passes. A new cycle starts with both false, because the earlier task's opt-in to merging does not extend to the next task. When none of `--unattended`, `--merge-pr`, `--yolo`, `--attended`, and `--skip-ci` is present and Determine position resumes, `SKIP_CI` comes from the state file's `skip-ci`. A new cycle starts with it false. So `/go --skip-ci` on a resume keeps a saved `merge-pr: true`, and `/go --yolo` on a resume turns off a saved `skip-ci: true`. After those values are settled, when `SKIP_CI` is true and `MERGE_PR` is false, set `SKIP_CI` to false and say in the position report: "--skip-ci needs --yolo or --merge-pr; ignoring it, so /go waits for CI and does not merge." When `--max-fix-rounds` is not present, `MAX_FIX_ROUNDS` comes from the state file's `max-fix-rounds` on a resume, and is 5 on a new cycle or when the state file has none. Once Determine position has decided between a resume and a new cycle, write the resulting values back to the state file's header.

### Determine position

Gather the facts in one round trip:

```bash
git check-ignore -q .notes/go-state.md 2>/dev/null || echo '.notes/' >> "$(git rev-parse --git-common-dir)/info/exclude"
git status --porcelain
git log @{u}..HEAD --oneline 2>/dev/null | head -20
git log "$(git merge-base HEAD origin/<default>)"..HEAD --oneline | head -20
git rev-parse --short HEAD
cat .notes/go-state.md 2>/dev/null
gh pr list --head "$(git branch --show-current)" --json number,state,isDraft,labels --jq '.[0] // empty'
~/.dotfiles/ai/skills/ran/scripts/ran-report.sh --json 2>/dev/null
```

Substitute the default branch for `<default>`. In this step, the branch's commits are the ones the merge-base command lists. Quality passes and Final simplify list a narrower set: they leave out a stacked parent's commits and commits brought in by merges from the base branch. `@{u}..HEAD` lists only the unpushed ones, so it is empty when the branch has no upstream or is fully pushed.

**Fresh cycle or resume?** If `TASK` or `PLAN_FILE` is given and the state file is missing or names a different slug (for `--plan-file` runs without a `TASK`, read the plan's first `#` heading now to derive the `SLUG` this comparison needs), this is a new cycle: write a fresh `.notes/go-state.md` header (branch, slug, plan pending) and apply the work branch guard below. When the state file was missing and the branch already has commits, also record `simplify-scope: branch` and leave `simplify-commit` unrecorded, so Quality passes reads the branch's own commits. A state file with a different slug means that an earlier cycle's Quality passes and Final simplify already read the branch's commits. Then run everything from Plan. If `TASK` matches the state file's slug, or no `TASK` was given, resume.

**Resuming without a state file** (a resume on a branch that `/go` didn't drive): when there is nothing to resume (clean tree, no branch commits, no PR, no `TASK`), stop and ask the user what to build. Under `--unattended`, stop with a `Blocked:` message that says there is nothing to build. Otherwise read [references/adopt-branch.md](references/adopt-branch.md) and follow it to write a new state file.

**Test-gap dispatch.** This applies only after [references/adopt-branch.md](references/adopt-branch.md) ran, and not when it recorded `plan: brief`, because Implement then dispatches its own tester with that brief. If the adopted diff (dirty files plus the branch's commits) touches testable code but no test files, dispatch `unit-test-writer` in the background now, prompted with the diff: write tests for the changed behavior, match existing test conventions, report which fail. Note the gap in the position report. Fold the results in at the next commit. Resuming at Quality passes, collect after the `simplify` skill so the tests ride the same commit. Resuming later, collect at the start of Open the PR (or Request ReviewHog, when the resume lands there), reconcile guessed names against the real code, run the suite, and commit via `Skill("commit", args: "--force Add tests for $SLUG")`. Skip the dispatch for diffs with no testable behavior (docs, config).

**Work branch guard.** If HEAD is detached or the current branch is the repo's default branch, create and switch to `haacked/$SLUG` before anything commits — uncommitted work carries over with the checkout. If the default branch also had local commits its upstream lacks, they're on the new branch now; point the default branch back at its upstream (`git branch -f <default> origin/<default>`) so the work lives only on the feature branch, and say so in the position report. A branch created here has no PR yet — leave `pr` pending regardless of what the earlier lookup returned.

**Compute the resume point.** Run the position script from the worktree. It reads `MERGE_PR`, `SKIP_CI`, and `SKIP_REVIEWHOG` from the header's `merge-pr`, `skip-ci`, and `skip-reviewhog`, and the correctness cap from `max-fix-rounds`, so write them back first:

```bash
python3 "$GO_SKILL_DIR/scripts/go-position.py"
```

It reads the state file, Git, both runners' `status`, and GitHub where a rule needs it, changes nothing, and prints JSON. Its docstring lists every rule, and those rules are the position table that other steps name. Exit 1 means it could not read an input, and `error` says which. Resolve that and run it again; never guess a position.

- `next: null`: no state file records this branch. Infer one as Resuming without a state file describes, then run the script again.
- `actions`: do each one before entering the step. When one says to run the script again, do so and follow the new answer.
- `handback`: judgments the script leaves to you, such as whether Report must run again for open items added since it ran.
- `next: "stop"`: the PR is closed or merged. Report it and stop, because this branch is finished.
- `next: "Final status"`: every step is recorded at HEAD. Give the Final status message and stop.
- Any other `next` names the step to resume at, and `reason` says why. A non-null `substep` enters that step partway: `wait` blocks on the running review, and no other review launches and nothing edits the checkout meanwhile. `inspect-failure` inspects the runner's `error`, its logs, and the partial edits, preserves those edits, and leaves the step incomplete until the failure is resolved. `repairs-bookkeeping` is Wait for CI's **Repairs move HEAD** bookkeeping. `next-round` follows a Correctness fix review round whose commit landed: the actions record the round, and the step then starts its next round at step 1. For `commit`, `bookkeeping`, `verify-and-fix`, `validate-review-fixes`, and `commit-review-fixes`, `reason` names the point in the step to continue from. In Veria review, `commit` commits the step's uncommitted fixes without pushing and then runs the bookkeeping, and `bookkeeping` runs only the bookkeeping. Neither invokes `wait-for-pr-reviews`. Each hands back a check that the edits and the commits in `ci-started..HEAD` came from the step. Each also hands back that the bookkeeping records no `veria` and leaves the correctness entries where they are, so Correctness review reads those fixes, CI pushes them, and Veria review runs once at that head.

`--after <step>`, with a step heading in kebab case such as `test-plan` or `wait-for-ci`, prints the first later step that the position table lists as missing or stale, or `Final status` when none is. Where another step continues at the first step after it, or the first later step, that the position table lists, run `go-position.py --after <that step>`. Where it continues at the first step the table lists, with no step to start after, run `go-position.py` without `--after`.

Report the position to the user as the script's `steps` checklist: ✓ done (with its sha or PR number), → the resume point (with `reason`), · not yet run. Where a step's state came from the command log rather than the state file, say so on its line, so the user can tell a recorded run from an inferred one. Then run linearly from the resume point; every later step executes as normal. There are two exceptions. The Test plan step ends by continuing at the first later step that the position table lists as missing or stale, and it alone removes its `## Blocked` entry. Wait for CI ends where its **CI green** paragraph says, or at Merge when `SKIP_CI` is true.

### Plan

If `PLAN_FILE` was supplied via `--plan-file`, skip the planner and the existing-plan search below entirely: read the plan file with the Read tool, and derive `SLUG` from its first `#` heading (kebab-cased) if `TASK` wasn't otherwise provided — fall back to slugifying `TASK` or the current branch name if the plan has no clear heading. Still compute `plan_dir` using the snippet below, then copy the plan file to `$plan_dir/$SLUG.md` (creating the directory if needed) so it participates in the same archival convention as planner-authored plans and a later `/go` re-invocation on this branch still finds it — unless `plan_dir` comes back empty (unrecognized repo), in which case skip the copy and just proceed with the original `PLAN_FILE` path. Tell the user which plan you're using, record it, and go to Implement.

If `SKIP_PLANNER` is true, skip the planner but still write a brief: one paragraph covering goal, files in scope, definition of done, and out of scope. Without it, every subagent spawned later interprets the raw task description independently and they diverge. When the task adds a guard that decides when a transformation is safe, or swaps one table or path for another, the definition of done names the property the change must preserve. Use the brief as the spec wherever later steps reference the plan, record `plan: brief` with the brief's text under a `## Brief` section at the end of the state file (a later resume in a fresh session has no other copy), then go to Implement.

First, check whether a plan already exists for this work. Compute the plan directory using the repository documentation conventions:

```bash
repo=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || echo "")
branch=$(git branch --show-current)
if [[ "$repo" == */* ]]; then
  plan_dir=$(~/.dotfiles/ai/skills/note/scripts/notes-path.sh "$repo" plans)
else
  plan_dir=""
fi
```

If `$plan_dir` is set, look for an existing plan in this preference order:

1. `$plan_dir/$SLUG.md`
2. `$plan_dir/${branch##*/}.md` (branch name minus any `owner/` prefix)
3. If the directory contains exactly one `.md` file, use it

If a plan was found, read its first 100 lines with the Read tool (read specific later sections only when a step needs them), briefly tell the user which plan you're using, record it, and skip to Implement.

Otherwise spawn the planner as a sub-agent so its research stays out of the main context:

```text
Agent tool with:
  subagent_type: implementation-planner
  description: "Plan: $SLUG"
  prompt: <TASK> plus any relevant context from this conversation.
    When UNATTENDED is true, add that nobody can answer questions, so the
    planner records each open question and the assumption it made under
    the plan's ## Decisions instead of asking.
```

The planner writes a plan file per its own contract.

When the plan is settled — found, copied, generated, or a brief — record `plan: <path>` (or `plan: brief`) in the state file header.

### Implement

`EXECUTION` picks the path, and `plan` means the plan's `**Execution**` line picks it. The stage loop runs when that choice is `staged` and the plan has two or more `### Stage <N>:` headings. Everything else takes the single pass: a brief, a plan with no `**Execution**` line (such as one from Plan Mode, or one written before the planner added the line), a `single pass` plan, and a plan with fewer than two stages.

When `EXECUTION` is `staged` but the run has only a brief or a plan with fewer than two `### Stage <N>:` headings, the flag cannot take effect. Take the single pass and flag the override under `## Flagged calls`.

Two rules below, Judgment calls and Smallest complete change, govern the code edits. The single pass follows both in main context, and the stage loop gives both to each stage implementer. The only other agent that gets them is the Fable agent that fixes correctness findings. The test writer, the `review-code --fix` agents, and the correctness reviewer do not get them. The fixes in Correctness review and Correctness fix review follow both.

**Judgment calls.** Both paths meet decisions the plan doesn't settle. Sort each one with this rule:

- **Easy to reverse:** a choice local to this change, such as a helper's name, internal structure, which existing utility to reuse, or a default nothing outside the change depends on. Make the conservative call that matches existing patterns, and flag it with one line of reasoning.
- **Hard to reverse:** a schema or migration, a public API or SDK surface, a wire format, deleting or rewriting data, an interface a later stage builds on, or anything that contradicts the plan's `## Decisions`. Do not decide. Stop and return the question with the options.
- **Dramatic change:** a finding that would reshape the plan, such as an existing library or internal code that does the job far more simply or better than the planned approach, or a premise of the plan that turns out false. Do not switch approaches and do not quietly continue with the worse one. Stop and return what you found, the plan's approach, the alternative, and what each costs. When the run is unattended, continue with the plan's approach instead, and flag the finding as a `[review]` call with the alternative and what each costs, tagged `merge-blocker`. The Merge step refuses while a flagged call carries that tag, so the user sees the finding before the PR lands. Only the user clears the tag, by answering the call.
- **Internal but lasting:** a choice inside this change that other code may come to depend on, such as an internal default. Pick the most conservative option that fits the plan and existing patterns, name the options you passed over, and tag the call `[review]`.

Save flagged calls under `## Flagged calls` at the end of the state file as they arrive, one line each with the stage (when there is one), the reasoning, and for `[review]` calls the tag and the options passed over, so the Report step can present them.

The Test plan step's `Test plan:` flagged line is the one exception to the rule that only the user clears a `merge-blocker` tag, as the Test plan step describes.

The parent never answers a stopped question itself. It stops the run and returns the question with its options to the user, as Run to the end describes. Append every answer to a stopped question, and each `[review]` call with the options passed over, to the plan's `## Decisions` section (create it at the end of the plan when it is missing, or for `plan: brief` as a section after `## Brief` in the state file) before the work continues, so later stages and later runs follow it too. A `[review]` call is provisional, and the user can overturn it at Report.

The review steps pass the plan's decisions to their runners as `--intent`. The *intent path* is the plan path. For `plan: brief`, it is `.notes/go-brief.md`, which the parent rewrites from the state file's `## Brief` and `## Decisions` sections just before each runner launches, so the file carries every decision recorded so far.

**Smallest complete change.** Before writing code, list every place the change must reach: callers, tests, fixtures, config, and exports. For each piece the plan does not spell out, take the first option on this list that fully works:

1. Leave it out. A feature, option, or extension point that neither the plan nor the task asks for does not get built. Flag each one left out as an easy-to-reverse call.
2. Reuse what the codebase already has, such as a helper, service, or pattern, the way the surrounding code uses it.
3. Use the standard library or a platform feature, unless the project has its own version.
4. Use a dependency the project already installs. Do not add a dependency to save a few lines.
5. Write the least code that works and that a reader understands on one read.

- The rule shrinks the solution, never the scope. Finish every part the change needs, including the callers, tests, and fixtures it breaks.
- Add no wrapper, abstraction, option, config, or type conversion that nothing in this change uses.
- Keep the codebase's existing layers, interfaces, and conventions.
- For a bug fix, find every caller of the function first, then fix the root cause once in the shared code.
- Code that moves or merges keeps its validation and error handling.
- Between two options of the same size, take the one that handles edge cases correctly.
- Never cut validation at trust boundaries, error handling that prevents data loss, security checks, or accessibility.

#### Single pass

Read [references/single-pass.md](references/single-pass.md) and follow it. It records `- implement: done`.

#### Stage loop

Each stage is written, checked, and committed by fresh agents, one stage at a time. The parent orchestrates and reads no code, so a five-stage plan costs main context about what a one-stage plan does, and an interrupted run resumes in the substep it stopped in.

A stage's commit is the newest first-parent commit that `git log --first-parent -F --grep "Implement $SLUG stage <N>:" -1 --format=%h` finds. The *loop base* is the parent of the stage 1 commit. When that parent is the `Continue work on $SLUG` commit that the stage loop makes when it starts on a dirty tree, the loop base is that commit's parent instead, so every `<loop base>..HEAD` range includes the pre-loop edits.

Read [references/stage-loop.md](references/stage-loop.md) and follow it. It covers the loop's start, each stage's tests, implementation, check, and commit, and the prompt optimizer after the last stage, which records `- implement: done`.

### Quality passes

Without widening, both passes read the uncommitted work that Implement leaves. `comment-cleanup` reads only that by default. `simplify` also reads commits not yet pushed by default, and an earlier pass may already have read those, so always pass it a scope.

When the state file records `simplify-scope: branch`, Determine position found commits that no `/go` pass has read, and both passes widen to the branch's own commits. Only in that case, resolve the branch's base the way `comment-cleanup --branch` does, so that a stacked branch leaves out its parent PR's commits. If `REF` comes back empty, say so and stop rather than guess. Then list the commits since the base:

```bash
eval "$(bash "$HOME/.dotfiles/bin/lib/git-pr-base.sh")"
echo "REF=$REF"
git log --first-parent --no-merges --format=%h "$(git merge-base "$REF" HEAD)"..HEAD
```

`--first-parent` leaves out commits that a merge from the base branch brought in. Final simplify lists its commits the same way. If the list is empty and the tree is clean, there is nothing to read: skip to recording `simplify-commit`.

When the state file records `simplify-scope: stages`, Implement's stage loop committed the implementation, and both passes widen to the stage commits. List them with `git log --first-parent --no-merges --format=%h <loop base>..HEAD`, using the loop base that the stage loop defines, and use the loop base as `REF` below.

Invoke the `simplify` skill with `Skill("simplify", args: "Review only the uncommitted work.")`, or when the passes are widened, with `Skill("simplify", args: "Review the changes these commits made, plus the uncommitted work: <shas>.")`. It applies its own fixes. Save anything it flags but declines to change under `## Open simplify findings` in the state file for the Report step. If the test-gap dispatch from Determine position is outstanding, collect it now so the tests ride this commit.

Then clean the comments over the same changes:

```text
Skill("comment-cleanup")
```

When the passes are widened, follow it with `Skill("comment-cleanup", args: "--branch --parent <REF>")` for the committed work, substituting the `REF=` value the block above printed so both passes read the same range. Append the items it hands back for the author's call, one line each with file and line, under a `## Held comments` section at the end of the state file, so the Report step still has them after a compaction or a resume.

The Review, Correctness review, and Correctness fix review steps run `comment-cleanup` over their own fixes, `address-pr-reviews` runs it over the fixes it makes in Address reviews, and Final simplify runs it over its simplify fixes. Wait for CI does not, deliberately: `ci-monitor`'s `allowed-tools` fence excludes `Skill` because it reads untrusted CI logs, and widening that fence to tidy comments on a CI hotfix is the wrong trade. The `simplify` skill runs here, before any reviewer reads the code, and again in Final simplify over the review fixes.

If either pass changed a file, or the test-gap tests were folded in, run the test suite once before committing. Then commit. Use a message that matches the situation:

- If the stage loop committed the implementation: `"Clean up $SLUG"`
- If Implement ran in this run: `"Implement $SLUG"`
- If resuming or adopting work that predates this run: `"Continue work on $SLUG"`

```text
Skill("commit", args: "--force <message>")
```

Record `- simplify-commit: <short HEAD sha>` in the state file and remove `simplify-scope` in the same write, so a later cycle does not widen again. Record it even when the `simplify` skill and `comment-cleanup` made no changes and there was nothing to commit, so the step doesn't rerun.

### Open the PR

If the test-gap dispatch from Determine position is still outstanding, collect and fold it in now as that step describes, so the PR opens at a head that includes the tests. On posthog/posthog, `create-pr` requests a Copilot review as it opens the PR, and ReviewHog may run a Standard round on its own at the head the PR opens at, depending on the author's PostHog Review settings.

Check for an existing PR on the current branch. The helper looks up the local branch name and then the name of the branch's upstream on origin, and it takes origin's PR over a fork's PR from a branch of the same name:

```bash
unset PR PR_HEAD NOTES
bash -c 'command -v gh' >/dev/null 2>&1 && eval "$(GIT_PR_BASE_TIMEOUT=30 bash "$HOME/.dotfiles/bin/lib/git-pr-base.sh" 2>/dev/null | grep -E '^(PR|PR_HEAD|NOTES)=')"
[ -n "${NOTES+set}" ] || echo "lookup failed"
```

The helper prints `NOTES` last, so the block prints `lookup failed` when the helper stopped before its end or printed nothing. The block also prints it when bash finds no `gh` on `PATH`, because the helper then skips its PR lookup and adds no note. The check runs in bash, as the helper does, because a shell function or alias named `gh` in the calling shell does not reach the helper. An empty `PR` then says nothing about whether the branch has a PR. Read that line and `NOTES` before `PR`, because `create-pr --force` updates a PR that it finds:

- The block printed `lookup failed`, or `NOTES` says GitHub was unreachable: repeat this lookup once. If either happens again, `/go` cannot tell whether the branch has a PR, so it stops with a `## Blocked` entry that says so.
- It says the PR's base has no local ref: an open PR exists, but `PR` is empty. Run the `git fetch` command it names once. If the fetch fails, `/go` stops with a `## Blocked` entry that quotes the fetch's error. Otherwise repeat this lookup. If the note is still there after a fetch that succeeded, origin has no such branch, as when the PR targets a branch of another repository than origin. `/go` then stops with a `## Blocked` entry that quotes the note and says to fetch the PR's base into a local branch of the same name and run `/go` again.
- It says the helper found the PR through the upstream branch: `/go` stops. Its later pushes and PR lookups use the local branch name, so they would miss PR `$PR` on `origin/$PR_HEAD`. Write a `## Blocked` entry that names `PR` and `PR_HEAD` and gives both ways on. When that PR is this branch's PR, run `git branch -m "$PR_HEAD"` and change the `branch:` line of `.notes/go-state.md` to `$PR_HEAD`, because `/go` ignores a state file that names another branch. When it is not, `origin/$PR_HEAD` is the branch this one was created from: run `git config branch.<branch>.parent "$PR_HEAD"` with the local branch name, so the helper leaves that branch out of its upstream lookup. Then open the PR with `/create-pr --parent "$PR_HEAD"`, because the helper can ignore a recorded parent as rewritten or stale, and `create-pr --force` would then open the PR against the default branch. Then run `/go` again.

Under `--unattended` each stop follows Unattended runs, and in an attended run it stops the same way. Otherwise, if `PR` is non-empty, a PR already exists: leave it alone and move on. If `PR` is empty, open one as a draft:

```text
Skill("create-pr", args: "--force")
```

Record `- pr: <number>` in the state file, using the existing PR number when one was found.

### Request ReviewHog

If the test-gap dispatch from Determine position is still outstanding, collect and fold it in now as that step describes, before requesting the round.

ReviewHog is PostHog-internal, and as of 2026-12 its allowlist covers both PostHog monorepos. On any other repo a trigger comment starts nothing and the wait would run to its timeout. If `SKIP_REVIEWHOG` is true, or the repo is not a PostHog monorepo, set `SKIP_REVIEWHOG=true`, record `- reviewhog-requested: skipped`, and go to Review. Tell the user when a PostHog-org repo lands here.

On a resume, run `~/.dotfiles/ai/skills/wait-for-pr-reviews/scripts/check-pending-reviews.sh <owner/repo> <pr>` first. When it reports `reviewhog` pending, a round is already running: go to Review without posting and without changing `reviewhog-requested`. A resume never stacks a second request onto a running round, and once that round finishes, a HEAD past the recorded sha still gets a fresh request.

`scripts/review-tier.py --purpose review-depth` picks the round, the same decision that sets the Correctness review's effort. It returns `deep` for a risky path (such as a migration, auth, a public API, infra, or a dependency file), an uncertain change (such as a rename or a deleted file), an added data-deletion line in a code file, or more than 300 changed code lines, and `standard` otherwise. A failed diff also returns `deep`. `--state` passes the state file, and the script reads its `plan:` entry and that plan's `**Review depth**` line itself. The line can only raise the depth: `standard`, a brief, a plan with no such line (such as one from Plan Mode), or a state file with no `plan:` line lets the diff decide, and any other value forces `deep`. A plan the script cannot read, and an empty `REF`, also give `deep`. A Deep round takes about 14 minutes and runs the custom review skills and perspectives. A Standard round takes about 3 minutes and does not run them.

Push any unpushed commits first, after the `.notes/correctness-unresolved.md` check that the CI step describes, so ReviewHog reviews the branch's current state. If the push fails, resolve it before posting the trigger comment, or the round reviews a stale head. Then post the trigger comment. Draft PRs are fine, because ReviewHog reviews drafts. A Standard request still posts `--deep` when the PR already has a Deep review, or when that check fails, because ReviewHog refuses a Standard request once a PR has a Deep review and the wait would run to its timeout:

```bash
git push
eval "$(bash "$HOME/.dotfiles/bin/lib/git-pr-base.sh")"
DEPTH_JSON=$(python3 "$GO_SKILL_DIR/scripts/review-tier.py" --purpose review-depth \
  --base "$(git merge-base "$REF" HEAD)" --state .notes/go-state.md)
echo "$DEPTH_JSON"
REVIEW_DEPTH=$(jq -r .tier <<<"$DEPTH_JSON")
PR_NUMBER=$(gh pr view --json number -q .number)
TRIGGER="@posthog review --deep"
if [[ "$REVIEW_DEPTH" == standard ]] \
  && bodies=$(gh api --paginate "repos/{owner}/{repo}/pulls/$PR_NUMBER/reviews" --jq '.[] | select(.user.login == "posthog[bot]") | .body') \
  && ! grep -q '<!-- reviewhog:published:[^>]*:full -->' <<<"$bodies"; then
  TRIGGER="@posthog review"
fi
gh pr comment "$PR_NUMBER" --body "$TRIGGER"
```

A request at a head that already has a published review in that mode starts no run, and the pending check and the merge gate count that earlier review as the finished round. Record `reviewhog-tier: <tier> <short base>..<short HEAD> (<reasons, or the line count for standard>)` in the header, replacing an earlier entry, so the Report step can name the round that ran. The tier is the round the posted trigger asked for: `deep` when `TRIGGER` ends in `--deep`, with the reason `forced-deep: the PR already has a Deep review, or the check for one failed` when `DEPTH_JSON` said `standard`. Otherwise take the tier and reasons from `DEPTH_JSON`. Tell the user which trigger you posted and why.

If the comment fails to post, tell the user, set `SKIP_REVIEWHOG=true`, and record `- reviewhog-requested: skipped`. Otherwise record `- reviewhog-requested: <short HEAD sha>`. Either way, continue immediately — ReviewHog works in the background while the Review step runs.

### Review

Resolve the PR URL with `gh pr view --json url -q .url`. Save `active-stage: review-code` and `next-action: run-review` in the parent state. Pass the intent path that Judgment calls defines as `--intent`. Then run:

```bash
python3 "$GO_SKILL_DIR/scripts/run-review.py" run --harness "$HARNESS" --pr-url "$PR_URL" --intent "<intent path>"
```

Resolve the script against this skill's directory and keep the working directory at the implementation worktree. The runner uses `claude -p` or `codex exec` with the installed `review-code` skill, `--fix`, and a fresh conversation. When the `--intent` file has a non-empty `## Decisions` section, the runner copies its text verbatim into the review prompt. The prompt tells the child to keep its fixes consistent with those decisions and to list any conflicting finding as skipped in the Fix Summary. The installed skill must support `REVIEW_CODE_REVIEW_DIR`; the runner checks this before launching. Each attempt keeps review sessions, reports, temporary checkouts, and hook files under its own `.notes/go-reviews/<run-id>/` directory. The child uses these locations through environment overrides. After validating completion, the parent archives the report at the shared PR path and records `archive_review_file`. Removing the implementation worktree removes the temporary state and leaves that report available. It retains normal harness permission checks and does not fall back to another harness when one fails. Reviews can take several minutes: start the command with the harness's background or yielding execution support, then poll its process and the saved status. Do not impose a short tool timeout. The runner's default timeout is 30 minutes, adjustable with `--timeout <seconds>`.

In Codex, request host execution approval for the parent `run-review.py` command before launching it. The parent writes the validated report to `~/.agents/skills/review-code/.reviews` after the child exits. The nested `codex exec --approve-for-me` keeps its own workspace-write sandbox and receives no write grant for shared review caches.

Only this child may edit the checkout while the review is running. ReviewHog may continue remotely, but wait until the child finishes before applying external review fixes. Keep the process handle in the parent state. To recover after clearing or restarting the parent, read `python3 "$GO_SKILL_DIR/scripts/run-review.py" status`; the runner also reuses a successful result when invoked again with the same harness, PR, branch, SHA, output fingerprint, and decisions.

Proceed only when the runner reports `phase: reviewed` without `stale: true`. When that result has `fallback_from_run_id`, tell the user that an earlier account hit its usage limit and name the account the review ran on, from `claude_config_dir`; null is claude's default account. It preserves the review under its attempt's `review.md`; save that path in the parent state for the Address reviews and Report steps. Its Fix Summary records fixes, judgment calls, and skipped findings. Save `next-action: validate-review-fixes` before continuing. A missing result, blocked review, timeout, or nonzero exit leaves the Review step incomplete. When the error names docket's `config.toml` or says every account is over a usage limit, stop and show the user that error; do not edit docket's config or limit log, or switch accounts yourself. Otherwise, inspect the saved logs and partial edits, then resolve the failure before retrying. A fresh attempt requires a clean checkout; commit any accepted partial fixes through Quality passes first.

Clean the comments those fixes introduced, over the uncommitted diff:

```text
Skill("comment-cleanup")
```

Append anything it hands back for the author's call to the state file's `## Held comments` section, the same way the Quality passes step does.

After comment cleanup, run the test suite. Fix failures introduced by the review before proceeding. Read the runner status and save its `run_id`, `current_sha`, `current_branch`, and `current_fingerprint` in the header as `review-run`, `review-validated-sha`, `review-validated-branch`, and `review-validated-fingerprint`, the validation evidence that the position script checks, along with `next-action: commit-review-fixes`. Then commit the fixes and defer the push to `wait-for-pr-reviews` at the end of Address reviews. Other reviewers watching the PR may retrigger on pushes:

```text
Skill("commit", args: "--force Address review findings")
```

Record `- review-code: <short HEAD sha>` and `next-action: address-reviews` immediately after the commit (or after validation when there are no changes to commit). If the parent restarted after the commit but before recording it, verify the commit contains exactly the saved fixes and that the saved test evidence still applies before recording completion. If that cannot be established, rerun the review.

Record that the review step finished, so a later `/go` in a fresh session can tell this run from one that stopped at the prompt. Reaching this line is the evidence: the review returned rather than being interrupted.

```bash
~/.dotfiles/ai/bin/log-step-done.sh review-code
```

### Address reviews

Pass `--no-correctness-review` to every `address-pr-reviews` and `wait-for-pr-reviews` call in this step. Correctness review reads every commit those calls make, so a review inside each call would read the same commits twice. When `UNATTENDED` is true, also pass `--unattended` to every `address-pr-reviews` and `wait-for-pr-reviews` call in this step. They then apply every legit fix, post replies to dismissed bot comments, resolve those bot threads, and push without asking. When `MERGE_PR` is true, add a flagged call tagged `merge-blocker` for each fix those calls made for a comment from a person other than the PR author. Nobody reviewed that change, and the person can delete their comment afterward, so the gate would no longer see it.

If `SKIP_REVIEWHOG` is true, push first, after the `.notes/correctness-unresolved.md` check that the CI step describes, when `git rev-parse HEAD` differs from `gh pr view --json headRefOid -q .headRefOid`. Find the remote whose push URL, from `git remote get-url --push`, names the PR's head repository from `gh pr view --json headRepositoryOwner,headRepository,headRefName`, and run `git push -u <remote> HEAD:refs/heads/<headRefName>`. The refspec names the PR's branch, so a configured push refspec cannot send the commit elsewhere, and `-u` sets the upstream the CI step reads. When no remote names the head repository, report that and stop. The Review step's `Address review findings` commit is unpushed at this point, and `address-pr-reviews` aborts when local HEAD differs from the PR's pushed head. A failed push leaves the step incomplete: report its error and stop. Then invoke `Skill("address-pr-reviews", args: "--no-correctness-review")` once. A resumed PR can carry human or other-bot feedback, and the skill handles the no-comments case itself. Skip the wait and gap logging because there is no ReviewHog round to compare against. Run the test suite if it made fixes. Record `- reviews-addressed: <short HEAD sha>` either way, with `reviews-addressed-at` as described at the end of this step, and go to Final simplify.

Otherwise hand the wait and the comment processing to the skill built for it:

```text
Skill("wait-for-pr-reviews", args: "--no-correctness-review")
```

It detects the in-flight ReviewHog round (and any other pending reviewers), runs `address-pr-reviews` on comments that already exist while waiting, re-runs it when the round lands, and pushes once at the end. Replies to human reviewers surface for approval per that skill's own rules — never auto-posted, even under `--unattended`.

When it finishes, run the test suite — its fixes are code changes like any other. If the suite is red, fix, commit, and push.

**Then log ReviewHog's misses and false positives.** Both directions of disagreement feed ReviewHog improvements later, and both come from work already done this round:

- **Misses** (recall): `review-code`'s legit findings from the Review step — the fixed ones plus real-but-deferred items from its Fix Summary — that ReviewHog didn't also flag.
- **False positives** (precision): ReviewHog comments `address-pr-reviews` dismissed as not-legit, with the dismissal reason.

Append them to `~/dev/haacked/notes/PostHog/reviewhog-gaps.md` (create the file if needed), one dated entry per run:

```markdown
## 2026-08-15 · PostHog/posthog#123 · e4f5a6b
- [correctness] `plugin-server/src/worker.ts:42` — off-by-one in retry backoff (fixed)
- [testing] `frontend/src/lib/api.test.ts` — new endpoint has no error-path test (deferred)
- [false-positive] `plugin-server/src/worker.ts:88` — claimed unhandled rejection; the caller awaits it
```

Keep entries one line each — misses tagged with the review dimension plus fixed/deferred, false positives tagged `[false-positive]` plus why the claim was wrong. If ReviewHog never delivered a round (the wait timed out), say so in the entry header instead of logging — no round means no basis for comparison.

Record `- reviews-addressed: <short HEAD sha>`. In the same write, set `reviews-addressed-at` in the header to the time the last `address-pr-reviews` pass started reading comments. For a direct `address-pr-reviews` call, run `date -u +%Y-%m-%dT%H:%M:%SZ` just before the call. `wait-for-pr-reviews` reports that time for its own last pass. When it reports `none`, its last pass did not read the PR's comments or left one that it read with no fix, dismissal, or drafted reply, so leave `reviews-addressed-at` as it was. The merge gate treats every review or comment after that time as feedback nobody addressed. Later bookkeeping that moves `reviews-addressed` to a new HEAD leaves this time alone. Veria review is the exception: it sets the time to the start of its own last address pass. Veria's review and inline comments land after the earlier time, so the merge gate would otherwise refuse comments that the step addressed.

### Final simplify

The Review and Address reviews steps commit review fixes that Quality passes never read. Save `active-stage: final-simplify`, then list the branch's own commits since the later of `simplify-commit` and a `final-simplify` entry from an earlier pass, using the `git log --first-parent --no-merges` command from Quality passes, so a later pass reads only the commits added since the last simplify pass. If `git merge-base --is-ancestor <start sha> HEAD` fails, a rebase has rewritten the branch since that pass and the fixes can no longer be told apart, so list from the branch's base as Quality passes resolves it. An empty list means the reviews changed nothing: go to the bookkeeping below.

Otherwise decide whether the commits need a simplify pass. Run the tier script from the start sha the list used:

```bash
python3 "$GO_SKILL_DIR/scripts/review-tier.py" --purpose final-simplify --base <start sha>
```

Record `final-simplify-tier: <tier> <short start sha>..<short HEAD> (<reasons, or the line count for skip>)` in the header, replacing an earlier entry. `skip`, which the script returns for a few changed lines or a docs-only change, goes to the bookkeeping below.

Otherwise run `simplify` over those commits, recording declined findings and held comments as Quality passes does:

- Pass the list as the scope, because the fixes are usually pushed by now: `Skill("simplify", args: "Review only the changes these commits made: <shas>. They are review fixes. The rest of the branch already had a simplify pass.")`
- If `simplify` leaves the tree clean, go to the bookkeeping.
- Otherwise run the default `comment-cleanup` over its fixes and the test suite, then commit with `Skill("commit", args: "--force Simplify review fixes")`. Leave the push to the CI step, which checks the merge queue before pushing in Codex.

**Bookkeeping.** Every exit from this step ends here. The simplify commit does not reopen review, so a later resume goes on to Correctness review, which reads it. In one state-file write, move the review entries before `final-simplify` to HEAD, record `- final-simplify: <short HEAD sha>`, and set `active-stage: correctness-review`. `/ran` still shows `review-code` and `address-pr-reviews` as stale after a simplify commit, because neither read it.

### Correctness review

The reviewer that `REVIEWER` names reviews the whole branch for correctness after every other review and Final simplify, so it reads the code as it will merge. [scripts/correctness-review-prompt.md](scripts/correctness-review-prompt.md) says what the reviewer checks and how far past the diff it reads.

`scripts/correctness-review.py` runs the reviewer in a fresh session at the reasoning effort go passes, with skills and plugins turned off. With `--reviewer codex`, it runs `codex exec` on the GPT-6.2-Astra model in Codex's read-only sandbox and passes `--disable multi_agent`. With `--reviewer claude`, it runs `claude -p` on Fable, with Opus as its fallback, with only the read and search tools and the commit log and diff in its prompt, so it cannot run commands or tests. It fails the review when the reviewer edits the checkout or returns findings that do not match the schema. A missing or signed-out reviewer CLI fails the runner with an error that says so. Stop the run there with that error, under `--unattended` as a `## Blocked` entry, and never fall back to `review-code` or a subagent review.

Save `active-stage: correctness-review` and `next-action: run-review`. Pass the intent path that Judgment calls defines as `--intent`. The base is where the branch leaves the PR's base branch, so a stacked PR reviews only its own commits. The review's reasoning effort comes from `review-tier.py --purpose review-depth`, the decision Request ReviewHog describes: `max` for `deep` and `high` for `standard`. The script gives the same answer for the same base, HEAD, and plan, so a resumed run asks for the same effort and the runner reuses its finished review. Decide the depth first:

```bash
eval "$(bash "$HOME/.dotfiles/bin/lib/git-pr-base.sh")"
echo "REF=$REF NOTES=$NOTES"
[[ -n "$REF" ]] && python3 "$GO_SKILL_DIR/scripts/review-tier.py" --purpose review-depth --base "$(git merge-base "$REF" HEAD)" \
  --state .notes/go-state.md
```

If `REF` comes back empty, the block prints no tier: say so and stop rather than guess, as Quality passes does. Otherwise record `correctness-tier: <tier> <short base>..<short HEAD> (<reasons, or the line count for standard>)` in the header from the printed JSON, replacing an earlier entry. Then start the review. It reads its base and effort from that entry, so the review covers the range that was sized, and the entry always exists before a review runs. A missing entry, or one whose head is not HEAD, stops the block. Size the review again then:

```bash
read -r TIER RANGE < <(awk '/^correctness-tier: /{print $2, $3; exit}' .notes/go-state.md)
[[ -n "$RANGE" && "$(git rev-parse "${RANGE##*..}")" == "$(git rev-parse HEAD)" ]] && python3 "$GO_SKILL_DIR/scripts/correctness-review.py" run --reviewer "$REVIEWER" --session-model "$SESSION_MODEL" \
  --pr-url "$(gh pr view --json url -q .url)" --base "$(git rev-parse "${RANGE%%..*}")" \
  --max-fix-rounds "<the header's max-fix-rounds>" \
  --effort "$([[ "$TIER" == standard ]] && echo high || echo max)" --intent "<intent path>"
```

`--base` without `--fixes-run` starts a new pass in the fix log, with the cap that `--max-fix-rounds` gives. Start it with the harness's background or yielding execution support and poll it, as the Review step does. A review can take over 20 minutes at max effort, and 10 minutes or more at high. The default timeout is 90 minutes, adjustable with `--timeout <seconds>`. In Codex, request host execution approval for the command, because the nested CLI needs the network and its own sign-in. Running the command again with the same arguments, HEAD, and a clean tree reuses a finished review.

Proceed only when the runner reports `phase: reviewed` without `stale: true`. Record `correctness-run: <run_id>` in the header and `next-action: verify-findings`. A failure that does not name the CLI or its sign-in leaves the step incomplete: inspect `error` and `error_log`, and retry once. When the retry fails too and the runner's `reviewer` is not `HARNESS`, the reviewer may be over its usage limit. Run the command once more with `--reviewer "$HARNESS"`, keeping every other argument, so the change still gets a review. The runner picks that CLI's strongest model other than `--session-model`: Fable when Claude runs go and Fable did not write the commits under review, and Opus when it did. When that review finishes, add a line under `## Flagged calls` that names the reviewer that failed, its `error`, and the reviewer and model that reviewed instead. Correctness fix review reads its reviewer from that run, so the later rounds stay on it. A failure of that review stops the run. A refusal before launch, such as a dirty checkout or a bad `--base`, prints only to stderr and leaves the earlier run's status in place.

**Verify and fix.** The reviewer never edits the checkout. A failed or interrupted review then never leaves half-applied edits in the checkout, and each finding gets a second, independent check against the plan before it changes code.

In Claude, Fable verifies and fixes the findings. When `SESSION_MODEL` names Fable, the parent does the work below itself. Otherwise dispatch one fresh agent with model `fable` for the review, and give it all of the review's findings, because their fixes can touch the same code. Its brief holds the runner's `findings_file` path and `run_id`, the intent path, the path of [scripts/correctness-fixes.md](scripts/correctness-fixes.md), Judgment calls, Smallest complete change, the verdict definitions and the test rule below, and the fact that the tree may already hold part of an earlier attempt's fixes. The agent records each verdict with the runner, runs `status` after the verdicts, edits files only when `.loop.next_action` is `fix`, and commits nothing. It returns each finding's verdict, its reason, its rule, its input dimensions, the rows whose result its fix changed, and its test id or the reason it has no test. The parent writes the verdict lines from that answer, then runs the cleanup, the tests, and the commit below. In Codex, the reviewer runs on Fable, so the parent verifies and fixes, because a fix by the reviewer's model would repeat that model's blind spots. When the review itself ran on Fable, as the fallback to the harness's own CLI can, the parent verifies and fixes for the same reason. When the harness has no agent tool or refuses the model, the parent verifies and fixes, and records that under `## Flagged calls`.

Read the runner's `findings_file`. For each finding, read the cited code and enough of its callers to confirm the breaking input, and run that input when it is cheap. When the tree is dirty on entry and a finding has no verdict line, an earlier attempt may have stopped after it edited the code. Verify that finding against the code at HEAD, read with `git show HEAD:<file>`, so a fix already in the working tree does not make the finding look dismissed. Sort it as one of:

- `confirmed`: the input breaks the code as the finding says.
- `dismissed`: the input does not break it. Give the reason, such as the guard that catches it or the caller that never passes it.
- `deferred`: the problem is real, but this change neither introduced nor exposed it. Give the reason.

Before editing any code, record each verdict with the runner as **Record each verdict** in [scripts/correctness-fixes.md](scripts/correctness-fixes.md) describes, with `--namespace go`. When `verdict` fails with `No fix log exists`, the review finished under a runner that kept none: run the review command above again, which reviews again instead of reusing that review. Write each verdict under a `## Correctness findings` section at the end of the state file, one line each: `- <first 8 characters of run_id>#<n> <verdict> <file>:<line> <title>: <reason>`. The runner's record feeds the next review's prompt and the checkpoint. The state file's line records the fix and its test for a resume and the Report step. When the Fable agent does the work, the parent writes these lines from its answer, after the agent's edits. A resume does not verify a finding again once it has a line, but it still fixes every finding whose line reads `confirmed`. Then run `python3 "$GO_SKILL_DIR/scripts/correctness-review.py" status` and follow `.loop.next_action` as Correctness fix review's step 7 describes. Fix each confirmed finding under Judgment calls, Smallest complete change, and the rules in [scripts/correctness-fixes.md](scripts/correctness-fixes.md). A finding that shows one breaking input stands for every input that reaches the same code, so fix and test them together. When its fix is in, change the line's verdict to `fixed` and end the line with `[test: <test id>]`, or with `[untested: <reason>]` when the code cannot exercise the bug, as in prose, a skill file, or a script with no test harness.

When this run has no `confirmed` line and no `fixed` line, and `git status --porcelain --untracked-files=all -- . ':(exclude).notes'` prints nothing, the review asked for no change: run the `log-step-done.sh correctness-review` command and go to the bookkeeping. When that command lists a file and this run has no `fixed` line, the changes are not this step's fixes: stop, name the files, and commit nothing. Otherwise dispatch the diff reader that **A second model reads the fix diff** in [scripts/correctness-fixes.md](scripts/correctness-fixes.md) describes and fix what it names, then run the default `comment-cleanup` over the fixes, append what it holds back to `## Held comments`, and run the test suite. Fix failures the fixes introduced. Save `next-action: commit-correctness-fixes` and `correctness-fixed-by` in the header, where `correctness-fixed-by` is `fable` when the Fable agent wrote the fixes and `$SESSION_MODEL` otherwise. Then commit with `Skill("commit", args: "--force Address correctness review findings")` and leave the push to the CI step. Then record that the review finished:

```bash
~/.dotfiles/ai/bin/log-step-done.sh correctness-review
```

**Bookkeeping.** Every exit from this step ends here. In one state-file write, move the review entries before `correctness-review` to HEAD, record `- correctness-review: <short HEAD sha>`, set `correctness-fix-rounds: 1` when HEAD differs from this run's `input_sha` and `correctness-fix-rounds: 0` otherwise, and set `active-stage: correctness-fix-review`.

### Correctness fix review

The same reviewer reviews each commit of correctness fixes, one round per commit, until a review confirms nothing. `correctness-fix-rounds` counts the fix commits that the correctness steps made on this pass, and Correctness review's commit is the first. A missing `correctness-fix-rounds` counts as 1, for a state file written before the entry existed. The cap is the header's `max-fix-rounds`, which is 5 when the header has none, so with the default this step reviews at most five fix commits and commits at most four. The third fix commit needs the checkpoint in [scripts/correctness-fixes.md](scripts/correctness-fixes.md), and the runner refuses the review that follows it until the checkpoint ran. A `correctness-fix-rounds` that is not a count counts as the cap, and a `max-fix-rounds` that is not a whole number of 1 or more counts as 1, so an unreadable value never allows another fix. Save `active-stage: correctness-fix-review`, then run a round from step 1:

1. Read the commit that the last finished review read. `$CORRECTNESS_RUN` is the header's `correctness-run`. Each round that commits moves it to that round's run, so a round's base is the head that the round before it reviewed:

   ```bash
   CORRECTNESS_INPUT_SHA=$(set -o pipefail; python3 "$GO_SKILL_DIR/scripts/correctness-review.py" status --run "$CORRECTNESS_RUN" | jq -er .input_sha)
   ```

   The round keeps that run's reviewer, so a resume in the other harness does not have the fixes reviewed by the model that wrote them. Pass the model that wrote the fixes as `--fixed-by`. That is the header's `correctness-fixed-by`, because a resume can run the round in a session other than the one that fixed the findings:

   ```bash
   REVIEWER=$(set -o pipefail; python3 "$GO_SKILL_DIR/scripts/correctness-review.py" status --run "$CORRECTNESS_RUN" | jq -er '.reviewer // "codex"')
   FIXED_BY=<the header's correctness-fixed-by, or this session's model when the header has none>
   ```

2. When a line under `## Correctness findings` reads `unresolved`, an earlier pass stopped at the cap and HEAD has moved since. Run each such finding's breaking input at HEAD. Change the line to `fixed [by <short HEAD sha>]` when the input no longer breaks the code. When any line still reads `unresolved`, stop again as **Stop at the cap** describes, without a review. A new review never clears an `unresolved` line by leaving its finding out.

3. If HEAD still equals `CORRECTNESS_INPUT_SHA`, the last review led to no commit: remove any `correctness-fix-tier` entry from the header, so the Report step does not name an earlier pass's tier, and go to the bookkeeping below.

4. Decide whether the fixes need a review. The script gives the same answer for the same range, so a resumed run makes the same decision:

   ```bash
   python3 "$GO_SKILL_DIR/scripts/review-tier.py" --purpose fix-review --base "$CORRECTNESS_INPUT_SHA"
   ```

   It prints JSON with `tier`, `reasons`, and `stats`. The script returns `skip` only for small changes to docs or tests. Record `correctness-fix-tier: skip <short base>..<short HEAD> (<reasons, or the line count>)` in the header for it, replacing an earlier entry, so the Report step can name the decision, and go to the bookkeeping below without a review. `full` runs the review. A small code change still gets the review, because a small change can carry a large bug.

5. For `full`, save `next-action: run-review`, then size and run the review the way Correctness review does, over the fixes only:

   ```bash
   python3 "$GO_SKILL_DIR/scripts/review-tier.py" --purpose review-depth --base "$CORRECTNESS_INPUT_SHA" \
     --state .notes/go-state.md
   ```

   Record `correctness-fix-tier: <tier> <short base>..<short HEAD> (<reasons, or the line count for standard>)` from the printed JSON, replacing an earlier entry, and then start the review, which reads its effort from that entry. A missing entry, or one whose head is not HEAD, stops the block. Size the review again then:

   ```bash
   read -r TIER RANGE < <(awk '/^correctness-fix-tier: /{print $2, $3; exit}' .notes/go-state.md)
   [[ -n "$RANGE" && "$(git rev-parse "${RANGE##*..}")" == "$(git rev-parse HEAD)" ]] && python3 "$GO_SKILL_DIR/scripts/correctness-review.py" run --reviewer "$REVIEWER" --session-model "$SESSION_MODEL" --fixed-by "$FIXED_BY" \
     --pr-url "$(gh pr view --json url -q .url)" --base "$CORRECTNESS_INPUT_SHA" --fixes-run "$CORRECTNESS_RUN" --max-fix-rounds "<the header's max-fix-rounds>" \
     --effort "$([[ "$TIER" == standard ]] && echo high || echo max)" --intent "<intent path>"
   ```

   `--fixes-run` puts the findings of `$CORRECTNESS_RUN` and of every review before it in this pass in the reviewer's prompt, with their verdicts, reasons, and rules, so the reviewer checks each fix against the finding it answers, checks that a test covers it, and does not raise a dismissed finding again without saying why the reason is wrong. The runner refuses a run whose findings file changed since that review finished, a `--fixes-run` older than the review before the pass's last, a `--base` other than the head that `$CORRECTNESS_RUN` read, a finding of `$CORRECTNESS_RUN` without a recorded verdict, and a round whose checkpoint is due and has not run. When the fix log already holds a review of `$CORRECTNESS_RUN`'s fixes, the runner reuses it while HEAD and the request are unchanged, and otherwise replaces it. It refuses to replace a review that has a finding without a verdict or that a checkpoint followed. It avoids `--fixed-by`'s model, and it returns a `fixer_warning` when the session on a Claude model other than Fable wrote the fixes. Add that warning to `## Flagged calls`. When the runner refuses to replace a review, run `status` and follow `.loop.next_action`. For `verify-findings`, verify that review's findings as step 6 describes, and then run the command above again. For `review`, the header is behind the fix log, as when a pass stopped between a fix commit and step 8's state-file write: set `correctness-run` to `.loop.fixes_run` and `correctness-fix-rounds` to `.loop.fix_commits`, and start the round again at step 1. For any other action, and when the runner refuses because no fix log exists, as when `$CORRECTNESS_RUN` finished under a runner that kept none, no review can continue the pass. Set `active-stage: correctness-review` and run Correctness review, whose `--base` starts a new pass.

6. Handle the result the way Correctness review does, from waiting for `phase: reviewed` through writing the verdict lines, with this run's ID under the same `## Correctness findings` section. Leave `correctness-run` unchanged until step 8 moves it. When `correctness-fix-rounds` is at the cap or above, verify the findings and edit no code, and a Fable agent's brief says the same. After the verdict lines are written, when any line reads `unresolved`, stop again as **Stop at the cap** describes. When this run has no `confirmed` line and no `fixed` line, and `git status --porcelain --untracked-files=all -- . ':(exclude).notes'` prints nothing, the review asked for no change: run the `log-step-done.sh correctness-review` command and go to the bookkeeping. When that command lists a file and this run has no `fixed` line, the changes are not this step's fixes: stop, name the files, and commit nothing. A `fixed` line for this run while HEAD is still the reviewed commit means that an earlier pass stopped between the fix and the commit, so continue at step 8's cleanup, tests, and commit.

7. Run `python3 "$GO_SKILL_DIR/scripts/correctness-review.py" status` after the verdicts. When this run has a `confirmed` line, and `correctness-fix-rounds` is at the cap or above or `.loop.next_action` is `stop`, the step is at its cap: the runner's `stop` also covers a review that still confirms a finding after the checkpoint's redesign or removal, and a checkpoint that stopped the pass. Change each of this run's `confirmed` lines to `unresolved`, edit no code, and stop as **Stop at the cap** describes, with `.loop.reason` in the entry.

   When `.loop.next_action` is `checkpoint`, run **The checkpoint** in [scripts/correctness-fixes.md](scripts/correctness-fixes.md) before any fix. Correctness review's step runs it the same way when its own review triggers it. When the plan's `## Decisions` already answers the checkpoint for this pass, record that answer with `--decided-by user` and follow it. When the recommendation needs the user, in attended and unattended runs alike, record nothing, edit no code, and write a `## Blocked` entry as Unattended runs describes: the mechanism table from `.loop.mechanisms`, the three options with their files, size, and scope, the recommendation first, and the fact that the fix commits are local and unpushed. End the turn with a message that opens with `Blocked:` and repeats the entry. The user answers in the plan's `## Decisions`, and the next `/go` records the answer and removes the entry. Otherwise record the decision, and for a redesign or a removal flag it under `## Flagged calls` with the options passed over. A redesign or a removal is the round's fix, and step 8 commits it.

8. Otherwise fix the confirmed findings as Correctness review's verify and fix describes, run the default `comment-cleanup` over the fixes, append what it holds back to `## Held comments`, and run the test suite. Fix failures the fixes introduced. Save `next-action: commit-correctness-fixes` and `correctness-fixed-by` in the header, commit with `Skill("commit", args: "--force Address findings in correctness fixes")`, and leave the push to the CI step. Then run `~/.dotfiles/ai/bin/log-step-done.sh correctness-review`. In one state-file write, set `correctness-run` to this round's run ID and add 1 to `correctness-fix-rounds`. Then start the next round at step 1.

**Stop at the cap.** In attended and unattended runs alike, write a `## Blocked` entry as Unattended runs describes. It names this step, each `unresolved` finding with its file:line, title, and breaking input, the mechanism table from `correctness-review.py status` when the checkpoint ran, the fact that the fix commits are local and unpushed, and the two ways to unblock the run below. Leave `active-stage: correctness-fix-review`, and do not record `correctness-fix-review`. End the turn with a message that opens with `Blocked:` and repeats the entry. The run never reaches CI, so nothing is pushed, and the Merge step refuses while `## Blocked` has an entry. A resume that finds an `unresolved` line for the runner's current run stops again with the same entry and changes nothing.

The next `/go` handles each way to unblock the run:

- The user changes each `unresolved` line to `deferred` or `dismissed` with a reason. Whichever step the resume enters at, it first records each changed line's verdict and reason with the runner's `verdict`, so the fix log and `status` hold the user's verdict and not `confirmed`. The review is still fresh, so the resume enters at step 6, or at step 1 when `correctness-run` already names this review, as after a stop at the first review. It then finds no `unresolved` or `confirmed` line, and goes to the bookkeeping, which removes the `## Blocked` entry. The Report step lists those lines with the other `deferred` and `dismissed` lines.
- The user commits a fix. HEAD moves, so the review is stale and the round starts over at step 1. Step 2 runs each `unresolved` finding's input at the new HEAD and stops again when one still breaks the code. Otherwise the round reviews from the same base, so the review reads the last fix commit and the user's commit. `correctness-fix-rounds` is still at the cap, so a finding that review confirms is `unresolved` too.

**Bookkeeping.** Every exit from this step ends here, and no exit reaches it while a line under `## Correctness findings` reads `unresolved`. In one state-file write, move the review entries before `correctness-fix-review` to HEAD, record `- correctness-fix-review: <short HEAD sha>`, remove this step's `## Blocked` entry when there is one, and set `active-stage: ci`.

### CI

This step pushes the branch and marks the PR ready, which starts CI on GitHub. Stamphog refuses to review drafts, and some workflows run only on PRs that are ready for review. Marking the PR ready before a push would start those workflows on the old head, and the push would cancel them.

Save `active-stage: ci`. In Claude, check whether Address reviews, Final simplify, the correctness reviews, and Veria review left commits unpushed. If `git log @{u}..HEAD --oneline` lists anything, `git push`. Then mark the PR ready, which does nothing when it already is:

```bash
gh pr ready
```

Do not invoke `ci-monitor` here. It blocks until the checks finish, and under Switchboard it ends the turn, so it runs in Wait for CI instead.

In Codex, read [references/codex-ci.md](references/codex-ci.md) and follow its Start CI section, including its queue check before pushing and the ready step after it. Do not invoke the excluded `ci-monitor` skill or switch to Claude for this stage.

Before this step pushes, and before the pushes in Request ReviewHog and Address reviews, check `.notes/correctness-unresolved.md`. When it is non-empty, an `address-pr-reviews` run confirmed findings in this checkout's commits and did not fix them. Do not push: stop the run with a `## Blocked` entry that quotes the file and says that the user deletes it after fixing or accepting each finding. A failed push or `gh pr ready` leaves the step incomplete: save the error for the report and stop, because every later step reads the PR at its pushed head. So does a PR head other than HEAD: `gh pr view <pr> --json headRefOid -q .headRefOid` must print the sha that `git rev-parse HEAD` prints, read once more after 10 seconds when it differs. `git log @{u}..HEAD` cannot show that, because it also lists nothing on a branch with no upstream or with a stale tracking ref. Otherwise record `- ci-started: <short HEAD sha>`, set `active-stage: veria-review`, and continue to Veria review.

### Veria review

Veria AI (`veria-ai[bot]`) reviews a ready PR's head within seconds of each push or ready flip, in repos where it is installed. It never reviews a draft, so this step runs after the CI step marked the PR ready. It waits for Veria's review of the head and addresses it once, so Test plan, Request stamphog, and Report run at the head that the fixes produce.

It records `- veria: skipped` when Veria does not review this PR, and otherwise `- veria: <short HEAD sha> <outcome>`, where the outcome is one of:

- `clean`: Veria finished its review of the head, and nothing needed a fix.
- `fixed`: the step committed fixes.
- `timed-out`: Veria was still reviewing the head when the wait timed out.
- `not-started`: the verdict warned that Veria did not start a review of the head.
- `unchecked`: the step cannot say that Veria's review was addressed. Either `check-pending-reviews.sh` failed twice, so the step did not wait, or `wait-for-pr-reviews` reported `last address pass started: none`, so its last address pass did not read the PR's comments or left one that it read with no fix, dismissal, or drafted reply.

When the step committed fixes, the outcome is `fixed`, even if Veria also timed out or did not start. `unchecked` applies only when HEAD did not move, so it never has fixes. The step runs one address round per run. Its fix push and Wait for CI's repair pushes start new Veria reviews, and `/go` does not wait for them. The merge gate refuses while Veria still reviews the head, whatever the outcome.

When `veria` reads `skipped` or names HEAD, the step is done: continue at the first later step that the position table lists as missing or stale, and change nothing. The CI step continues here after every push, including one that pushes this step's own fixes.

Save `active-stage: veria-review`. Skip to Test plan without recording `veria` when the PR is no longer open. Save `next-action: address-veria`, then read the verdict, and run it once more when it fails:

```bash
~/.dotfiles/ai/skills/wait-for-pr-reviews/scripts/check-pending-reviews.sh <owner/repo> <pr>
```

When it fails twice, the outcome is `unchecked`: go to the bookkeeping. When `.veria.state` is `not_applicable`, record `skipped` in the bookkeeping. Otherwise invoke `wait-for-pr-reviews` once, with the header's `max-fix-rounds` as `<n>`. `<pr-url>` is `https://github.com/<owner/repo>/pull/<pr>`, the PR that the check above read. Without it the skill detects a PR from the branch, and that can be another PR when two share the head branch:

```text
Skill("wait-for-pr-reviews", args: "<pr-url> --timeout 900 --max-fix-rounds <n>")              # attended
Skill("wait-for-pr-reviews", args: "<pr-url> --timeout 900 --max-fix-rounds <n> --unattended")  # UNATTENDED
```

Do not pass `--no-correctness-review`. The correctness steps ran before CI and never read these commits, so `address-pr-reviews` reviews its own fixes. The skill waits until Veria's overview comment marks the head reviewed, addresses every review comment, and pushes once at the end. Replies to human reviewers stay drafts for Report. When `MERGE_PR` is true, add a flagged call tagged `merge-blocker` for each fix it made for a comment from a person other than the PR author, as Address reviews does. As soon as it returns, set `reviews-addressed-at` in the header to the `last address pass started` time it reports. When it reports `none`, its last pass did not read the PR's comments or left one that it read with no fix, dismissal, or drafted reply, so leave `reviews-addressed-at` as it was, also when the step committed fixes. The merge gate then still counts Veria's review as feedback that nobody addressed. The outcome is `fixed` when HEAD moved past `ci-started`, `unchecked` when the skill reported `none`, `timed-out` when the wait timed out with `veria-ai[bot]` still pending, `not-started` when it surfaced the warning `Veria AI did not start a review of <short sha>.`, and `clean` otherwise.

The step commits nothing itself, so every commit it adds is one that `address-pr-reviews` made. That skill's correctness review read each of them, unless the report from `wait-for-pr-reviews` holds a `Correctness review skipped` line. The bookkeeping reads that line. The step does not run the test suite: CI runs it on the pushed fixes, and Wait for CI repairs a failure.

In Codex, the step runs the same way, because `wait-for-pr-reviews` is not excluded there.

Determine position can enter this step at its `commit` or `bookkeeping` substep, as that step describes. Neither invokes `wait-for-pr-reviews`.

**Bookkeeping.** Every exit from this step ends here. When HEAD moved past `ci-started`, check that every commit in `<ci-started>..HEAD` came from this step's address pass. When any did not, remove `next-action` and record nothing, so the position table sends HEAD back through review. Otherwise, in one state-file write, record `veria`, remove `next-action`, and set `active-stage: test-plan`. When HEAD moved past `ci-started`, the same write moves the review entries before `veria` to HEAD and sets `active-stage: ci` instead. It leaves `ci-started` where it is, so continue at CI. When HEAD moved past `ci-started` and the report from `wait-for-pr-reviews` holds a `Correctness review skipped` line, no reviewer read some of those commits. The write then moves only the review entries before `correctness-review` to HEAD and sets `active-stage: correctness-review`. It leaves `correctness-review` and `correctness-fix-review` where they are, so continue at Correctness review, which reads the whole branch, and then at CI. A fix that Correctness review commits makes `veria` stale, so this step runs again at that head. CI pushes when the skill's push did not happen, checks that the PR head is HEAD, records `ci-started`, and returns here, where `veria` names HEAD. Test plan and Request stamphog read the PR at its pushed head, so they do not run before CI recorded that head.

When Determine position entered this step at its `commit` or `bookkeeping` substep, the step stopped before `address-pr-reviews` finished, so its correctness review may not have read the fixes, and a later Veria finding may be unread. The write then removes `next-action`, records no `veria`, moves only the review entries before `correctness-review` to HEAD, and sets `active-stage: correctness-review`. Continue at Correctness review, which reads the whole branch. CI then pushes, and this step runs once at that head.

### Test plan

This step decides whether the change warrants a manual test plan, and writes one when it does. In a PostHog monorepo in Claude, it then runs the plan in a visible Chrome against the branch's own labeled devbox. It runs after the CI step pushed the head and Veria review addressed Veria AI's review of it, while CI runs on GitHub, and before Request stamphog, so a failure is already a flagged call when Merge reads the flagged calls. The step never commits, pushes, edits the PR, or fixes the code, and it never asks a question, in attended and unattended runs alike. Its files live under `.notes/go-test-plan/<short HEAD sha>/`, so HEAD does not move and review does not reopen.

It records `- test-plan: <short HEAD sha> <outcome>`, where the outcome is one of:

- `skipped`: the tier script found no UI, HogQL, or cross-component change worth a plan.
- `manual`: the plan was not run in a browser, and that does not block the merge. Either the repo is not a PostHog monorepo or no item can be checked in a browser. Report lists the items, when there is a plan, for the user to check by hand.
- `passed`: every browser item passed.
- `failed`: a browser item failed, a limit kept an item from running, or the runner did not report an item. The step writes a `merge-blocker` flagged call that starts with `Test plan:`.
- `not-run`: the plan was warranted in a PostHog monorepo, in any harness, but could not run. The step writes a `## Blocked` entry that names `Test plan`. The run does not stop for the entry: it continues to Request stamphog, Report, and Wait for CI, and the entry keeps the Merge step from merging like any other.

A run of this step that reaches the end of its reference file removes its `Test plan:` flagged line and its `Test plan` entry in `## Blocked`, then writes the line back only for `failed` and the entry only for `not-run`. Nothing else removes them. So a fix at a new HEAD that passes can merge, and a `not-run` entry, which is stale on every `/go`, goes away once its cause is gone.

When the state file records `test-plan` at HEAD with any outcome but `not-run`, the step is done: continue at the first later step that the position table lists as missing or stale, and change nothing. Otherwise read [references/test-plan-run.md](references/test-plan-run.md) and follow it. It ends by continuing at the first later step that the position table lists as missing or stale.

### Request stamphog

Stamphog is PostHog's automated PR reviewer. Never merge or enqueue the PR from this step, even after an approval. Under `--merge-pr`, the Merge step does that.

Save `active-stage: stamphog`. Skip to Report when the PR is no longer open. If `gh pr view --json isDraft -q .isDraft` prints `true`, the PR was never marked ready at this head, as in a state file written before the CI step marked it ready. Remove the `ci-started`, `veria`, and `ci` entries, set `active-stage: ci`, and go back to CI. Veria never reviews a draft, so a `veria` entry from before the ready flip says nothing about this head. Stamphog refuses drafts, so do not continue.

A repository supports stamphog when it has a `stamphog` label:

```bash
gh api "repos/{owner}/{repo}/labels/stamphog" --silent
```

A 404 means the repository has no trigger label: record `- stamphog: skipped` and go to Report. A repository that has stamphog review every PR needs no label, and its verdict still lands on the PR. Any other failure leaves the step incomplete. Save the error for the report.

Otherwise read [references/stamphog.md](references/stamphog.md) and follow it. It records `- stamphog: <short HEAD sha>`, with the `codeowners` or `ci-pending` suffix that the file describes, and the outcome under `## Stamphog verdict`.

### Report

This step runs while CI may still be running, so the user reads the open items instead of waiting on the checks. Save `active-stage: report`. Read the Report section of [references/report.md](references/report.md) and follow it.

Present the report in a message that also makes Wait for CI's first tool call, because a message without a tool call ends the turn. In the same state-file write that starts Wait for CI, record `- report: <short HEAD sha>` and set `active-stage: wait-for-ci`. The report does not end the run. Final status gives the CI result once Wait for CI resolves it.

### Wait for CI

Save `active-stage: wait-for-ci` and `next-action: watch-ci`. When `ci` already equals HEAD, CI passed at this head in an earlier pass: skip to **CI green** below. When `ci-started` does not equal HEAD, a commit reached HEAD after the CI step pushed, such as a bot commit that Request stamphog pulled. That commit is not a repair, so go back to CI. Commits that the route makes during this step are repairs, and **Repairs move HEAD** handles them.

When `SKIP_CI` is true and `ci-started` equals HEAD, record nothing for `ci`, remove `next-action`, and continue at Merge. Do not invoke `ci-monitor`, follow `references/codex-ci.md`, repair failures, or ask stamphog again after CI.

In Claude, invoke `ci-monitor` with `--no-requeue`, so it never re-enqueues a PR the merge queue dropped. `--merge-pr` keeps `--no-requeue`, because only the Merge step adds the PR to a queue, and only after its gate passes. When `UNATTENDED` is true, add `--unattended`, so `ci-monitor` takes the default at its approval prompts:

```text
Skill("ci-monitor", args: "--no-requeue")            # attended
Skill("ci-monitor", args: "--no-requeue --unattended")  # UNATTENDED
```

Under Switchboard in an attended run, `ci-monitor` may end the turn with an `sb wait`, as Run to the end allows.

In Codex, follow the Watch CI section of [references/codex-ci.md](references/codex-ci.md).

Both routes watch checks, rerun confirmed flaky failures, and fix failures caused by this branch. Save the route's outcome with the head it describes under a `## CI` section at the end of the state file, replacing an earlier one:

- `passed`: every check passed at the head.
- `failed`: a check failed and the route could not repair it. Save the failing checks, their links, and what the route tried.
- `timed-out`: checks were still running when the route's time budget ran out. Save the checks still pending.
- `waiting`: CI waits on something outside the run, such as fork workflows that need a maintainer's approval or a merge queue that blocked the PR. Save the reason and the links.

**Repairs move HEAD.** When HEAD has moved past `ci-started`, check `git log --format=%s <ci-started>..HEAD`. Both routes commit a repair with a subject that starts with `Fix CI:`. When every subject does, the commits are the route's repairs. In one state-file write, move every review entry to the new HEAD, move `ci-started` there too when `git log @{u}..HEAD --oneline` lists nothing, and remove `next-action`. The repairs do not reopen review, Final simplify, or the correctness reviews. A repair the route could not push leaves `ci-started` behind, so the next pass goes through CI, which pushes it. When any subject does not start with `Fix CI:`, something other than the route committed it. Remove `next-action` and move nothing, so the position table sends HEAD back through review. `test-plan`, `stamphog`, and `merge` keep the sha they ran against, so the position table finds them stale: the test plan and the stamphog verdict run again at the new head. Test plan removes `report` when it finishes, so Report runs again at the new head.

**CI not green.** When the outcome is not `passed`, leave `ci` unrecorded at HEAD, remove `next-action`, and go to Final status with `active-stage: wait-for-ci` left in place. Skip Merge, even when stamphog approved, because an approval of a red head does not let the user merge. When a repair moved HEAD and CI is still red, do not run Test plan or Request stamphog again in this run. The next `/go` resumes from the first stale step.

**CI green.** Record `- ci: <short HEAD sha>` and remove `next-action`. When `stamphog` equals HEAD and ends in `ci-pending`, stamphog answered before CI finished. Run the Request and wait and Record the verdict sections of [references/stamphog.md](references/stamphog.md) again, skipping the draft, label, and code-owner checks, whose answers cannot have changed at this head. Because `ci` now equals HEAD, the entry gets no `ci-pending`. When **Repairs move HEAD** ran in this pass, continue at the first step that the position table lists as missing or stale, because the test plan and the stamphog verdict describe the old head. Otherwise continue at the first step after Wait for CI that the table lists as missing or stale, because a `not-run` test plan stays stale at the same head. Set `active-stage` to that step, or go to Final status when none is.

### Merge

Skip this step when `MERGE_PR` is false, or when the PR is no longer open, and go to Final status. Save `active-stage: merge`. Read [references/merge.md](references/merge.md) and follow it. It records `- merge: <short HEAD sha> <outcome>`, where the outcome is `merged`, `enqueued`, or `refused`, and sets `active-stage: final-status`.

### Final status

This step ends every run that reaches Wait for CI, and the completion check in Determine position gives the same message. It records no entry. Give a short message, not a second report. Read the Final status section of [references/report.md](references/report.md) and follow it.

Clear `active-stage` and `next-action` only if every stage completed. Otherwise keep the incomplete stage and its next action. Once every step through Report and Wait for CI is recorded at HEAD, re-running `/go` reports completion and stops. New commits or edits make the affected steps stale.
