# Veria review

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

Determine position can enter this step at its `commit` or `bookkeeping` substep, as **Resuming partway** below describes. Neither invokes `wait-for-pr-reviews`.

**Bookkeeping.** Every exit from this step ends here. When HEAD moved past `ci-started`, check that every commit in `<ci-started>..HEAD` came from this step's address pass. When any did not, remove `next-action` and record nothing, so the position table sends HEAD back through review. Otherwise, in one state-file write, record `veria`, remove `next-action`, and set `active-stage: test-plan`. When HEAD moved past `ci-started`, the same write moves the review entries before `veria` to HEAD and sets `active-stage: ci` instead. It leaves `ci-started` where it is, so continue at CI. When HEAD moved past `ci-started` and the report from `wait-for-pr-reviews` holds a `Correctness review skipped` line, no reviewer read some of those commits. The write then moves only the review entries before `correctness-review` to HEAD and sets `active-stage: correctness-review`. It leaves `correctness-review` and `correctness-fix-review` where they are, so continue at Correctness review, which reads the whole branch, and then at CI. A fix that Correctness review commits makes `veria` stale, so this step runs again at that head. CI pushes when the skill's push did not happen, checks that the PR head is HEAD, records `ci-started`, and returns here, where `veria` names HEAD. Test plan and Request stamphog read the PR at its pushed head, so they do not run before CI recorded that head.

When Determine position entered this step at its `commit` or `bookkeeping` substep, the step stopped before `address-pr-reviews` finished, so its correctness review may not have read the fixes, and a later Veria finding may be unread. The write then removes `next-action`, records no `veria`, moves only the review entries before `correctness-review` to HEAD, and sets `active-stage: correctness-review`. Continue at Correctness review, which reads the whole branch. CI then pushes, and this step runs once at that head.

**Resuming partway.** When `go-position.py` returns a `substep` for this step, enter it there. `commit` commits the step's uncommitted fixes without pushing and then runs the bookkeeping, and `bookkeeping` runs only the bookkeeping. Neither invokes `wait-for-pr-reviews`. Each hands back a check that the edits and the commits in `ci-started..HEAD` came from the step. Each also hands back that the bookkeeping records no `veria` and leaves the correctness entries where they are, so Correctness review reads those fixes, CI pushes them, and Veria review runs once at that head.
