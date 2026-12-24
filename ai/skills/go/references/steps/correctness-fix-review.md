# Correctness fix review

This step repeats parts of Correctness review. Read [references/steps/correctness-review.md](correctness-review.md) and [references/change-rules.md](../change-rules.md) first unless both are in context.

The same reviewer reviews each commit of correctness fixes, one round per commit, until a review confirms nothing. `correctness-fix-rounds` counts the fix commits that the correctness steps made on this pass, and Correctness review's commit is the first. A missing `correctness-fix-rounds` counts as 1, for a state file written before the entry existed. The cap is the header's `max-fix-rounds`, which is 5 when the header has none, so with the default this step reviews at most five fix commits and commits at most four. The third fix commit needs the checkpoint in [scripts/correctness-fixes.md](../../scripts/correctness-fixes.md), and the runner refuses the review that follows it until the checkpoint ran. A `correctness-fix-rounds` that is not a count counts as the cap, and a `max-fix-rounds` that is not a whole number of 1 or more counts as 1, so an unreadable value never allows another fix. Save `active-stage: correctness-fix-review`, then run a round from step 1:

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

7. Run `python3 "$GO_SKILL_DIR/scripts/correctness-review.py" status` after the verdicts. When this run has a `confirmed` line, and `correctness-fix-rounds` is at the cap or above or `.loop.next_action` is `stop`, the step is at its cap: the runner's `stop` also covers a review that still confirms a finding after the ordinary checkpoint's redesign or removal, but not after the early checkpoint's, and either checkpoint that stopped the pass. Change each of this run's `confirmed` lines to `unresolved`, edit no code, and stop as **Stop at the cap** describes, with `.loop.reason` in the entry.

   When `.loop.next_action` is `checkpoint`, run **The checkpoint** in [scripts/correctness-fixes.md](../../scripts/correctness-fixes.md) before any fix. Correctness review's step runs it the same way when its own review triggers it. When the plan's `## Decisions` already answers the checkpoint after this review, record that answer with `--decided-by user` and follow it. When the recommendation needs the user, in attended and unattended runs alike, record nothing, edit no code, and write a `## Blocked` entry as Unattended runs describes: the number of the review that the checkpoint follows, because the trial's early checkpoint can precede another one in the pass, the mechanism table from `.loop.mechanisms`, the three options with their files, size, and scope, the recommendation first, and the fact that the fix commits are local and unpushed. End the turn with a message that opens with `Blocked:` and repeats the entry. The user answers in the plan's `## Decisions`, and the next `/go` records the answer and removes the entry. Otherwise record the decision, and for a redesign or a removal flag it under `## Flagged calls` with the options passed over. A redesign or a removal is the round's fix, and step 8 commits it.

8. Otherwise fix the confirmed findings as Correctness review's verify and fix describes, run the default `comment-cleanup` over the fixes, append what it holds back to `## Held comments`, and run the test suite. Fix failures the fixes introduced. Save `next-action: commit-correctness-fixes` and `correctness-fixed-by` in the header, commit with `Skill("commit", args: "--force Address findings in correctness fixes")`, and leave the push to the CI step. Then run `~/.dotfiles/ai/bin/log-step-done.sh correctness-review`. In one state-file write, set `correctness-run` to this round's run ID and add 1 to `correctness-fix-rounds`. Then start the next round at step 1.

**Stop at the cap.** In attended and unattended runs alike, write a `## Blocked` entry as Unattended runs describes. It names this step, each `unresolved` finding with its file:line, title, and breaking input, the mechanism table from `correctness-review.py status` when the checkpoint ran, the fact that the fix commits are local and unpushed, and the two ways to unblock the run below. Leave `active-stage: correctness-fix-review`, and do not record `correctness-fix-review`. End the turn with a message that opens with `Blocked:` and repeats the entry. The run never reaches CI, so nothing is pushed, and the Merge step refuses while `## Blocked` has an entry. A resume that finds an `unresolved` line for the runner's current run stops again with the same entry and changes nothing.

The next `/go` handles each way to unblock the run:

- The user changes each `unresolved` line to `deferred` or `dismissed` with a reason. Whichever step the resume enters at, it first records each changed line's verdict and reason with the runner's `verdict`, so the fix log and `status` hold the user's verdict and not `confirmed`. The review is still fresh, so the resume enters at step 6, or at step 1 when `correctness-run` already names this review, as after a stop at the first review. It then finds no `unresolved` or `confirmed` line, and goes to the bookkeeping, which removes the `## Blocked` entry. The Report step lists those lines with the other `deferred` and `dismissed` lines.
- The user commits a fix. HEAD moves, so the review is stale and the round starts over at step 1. Step 2 runs each `unresolved` finding's input at the new HEAD and stops again when one still breaks the code. Otherwise the round reviews from the same base, so the review reads the last fix commit and the user's commit. `correctness-fix-rounds` is still at the cap, so a finding that review confirms is `unresolved` too.

**Bookkeeping.** Every exit from this step ends here, and no exit reaches it while a line under `## Correctness findings` reads `unresolved`. In one state-file write, move the review entries before `correctness-fix-review` to HEAD, record `- correctness-fix-review: <short HEAD sha>`, remove this step's `## Blocked` entry when there is one, and set `active-stage: sync-branch`.
