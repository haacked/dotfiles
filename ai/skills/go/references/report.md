# Report and Final status

This file continues the `go` skill's Report and Final status steps ([steps/report.md](steps/report.md) and [steps/final-status.md](steps/final-status.md)). Each step reads its own section. Final status also uses the stamphog line that the Report section words, because a run can reach Final status without running Report. "The loop base" is the one that the Stage loop section of [steps/implement.md](steps/implement.md) defines.

## Report

Read the CI status at HEAD once, without waiting, so the report says where CI stands:

```bash
~/.dotfiles/ai/skills/ci-monitor/scripts/ci-check-status.sh "$PR_NUMBER" "<owner>/<repo>"
```

Gather the unresolved items from the saved state and artifacts:

- `## Blocked`, `## Flagged calls`, `## Declined prompt suggestions`, `## Open simplify findings`, `## Held comments`, and `## Test plan run` in the state file.
- Judgment calls and skipped findings in the Fix Summary of the saved `review-code` review.
- The `deferred`, `dismissed`, and `unresolved` lines under `## Correctness findings` in the state file, and each `fixed` line there that ends in `[untested: <reason>]`.
- From `correctness-review.py status`, the decision, the reason, and who decided for each checkpoint that `.loop.early_checkpoint` and `.loop.checkpoint` hold, and each line of `.loop.warnings`.
- `.notes/review-skipped.md`, when an older `review-fix-cycle` run created it.
- Replies that `address-pr-reviews` held for the user, and each fix it held because the person who asked for it is not an owner, member, or collaborator of the repository.

Pass the PR URL to `explain-open` so it can read the saved review artifacts after a context clear:

```text
Skill("explain-open", args: "<pr-url>")
```

Open the report with one CI line for HEAD, from the status above, and with `## CI` when Wait for CI already ran at HEAD:

- Passed: "CI: passed at <sha>."
- Running: "CI: running at <sha> (<n> checks pending)." Then say what comes next: `/go` keeps watching CI after this report, repairs failures it can fix, and then gives the final status. With `--merge-pr`, add that the PR merges only after CI passes at its head. Under Switchboard in an attended run, say that the session waits for CI through Switchboard and resumes when the checks finish, and that running `/go` again also resumes the watch.
- Failing: "CI: failing at <sha>: <failed checks>." Then say that `/go` tries to repair the failures next, and that the PR cannot merge until CI passes, whatever stamphog said.
- Waiting on something outside the run, such as fork workflows that need approval: give the reason and the links.

Follow it with one line from `## Stamphog verdict` that says whether the PR can merge, with the review link when there is one. An approval or a code owner's approval counts toward merging only together with a green CI, so word each line by the CI state above:

- Approved: the PR is ready to merge when CI passed. While CI runs, say that the PR can merge once CI passes. When CI is failing, say that stamphog approved this head but the PR cannot merge because CI is red.
- Declined: give the reason, which a human has to act on.
- Not judged, or no verdict: give the reason. When the entry ends in `ci-pending`, say that stamphog waits for CI and that `/go` asks it again once CI passes at this head. Otherwise say that removing and re-adding the `stamphog` label starts a new run.
- Skipped: the repository has no `stamphog` label.
- Code-owner review: say that stamphog was not asked because its approval would not let the PR merge. Then read the review decision first. `APPROVED` means the code owners approved, so the PR is ready to merge when CI passed, even when `pending` still lists an owner, because one approval satisfies a CODEOWNERS line that names two owners. Any other decision means the PR is waiting on code-owner review: name each owner in `pending`, such as `@PostHog/hogql`, or every owner in `owners` when `pending` is empty, together with the decision.

When `SKIP_CI` is true, nothing waits for CI, so replace what the CI line and the stamphog line say comes next. Say that `/go` does not watch or repair CI and goes on to the Merge step. Say that the step merges while checks still run, and that it refuses when a check has failed or `stamphog` ends in `ci-pending`. For a failing CI or a `ci-pending` stamphog, say that `/go --yolo` without `--skip-ci` waits for CI, repairs it, and asks stamphog again.

explain-open translates each open or skipped item, and each unanswered decision still in this conversation, into plain English, weighs both sides, and recommends a call. This is the part of the report that needs the user's judgment, so put it right after the stamphog line in a lead section labeled "Before you merge", or "Open items in the merged PR" when the state file records `merge` at HEAD as `merged` or `enqueued`. explain-open reads the saved review artifacts, not the state file, so present the `## Flagged calls`, the declined prompt suggestions, and the `## Held comments` entries yourself in that same lead section, one line each with the recorded reason. The flagged calls come first, because nobody asked the user about them. Calls tagged `merge-blocker` lead them, with the note that they keep the PR from merging until the user answers them. Within them, the `[review]` calls come first, each with the options passed over and what overturning it costs. Present the `unresolved`, `deferred`, and `dismissed` lines from `## Correctness findings` there too, one line each with its reason, because no other source carries them. Present each `fixed` line that ends in `[untested: <reason>]` there as well, as a fix with no test that failed before it. Close the section with one line for each of `simplify`, `review-code`, ReviewHog, Final simplify, Correctness review, and Correctness fix review, saying how it ended: ran, failed, or skipped. For Correctness fix review, also say how many fix rounds ran, from `correctness-fix-rounds`, and the checkpoint's decision and who made it when one ran. For ReviewHog, Correctness review, and Correctness fix review, also say how deep the review went and why: the Deep or Standard round from `reviewhog-tier`, and the reasoning effort with the reasons from `correctness-tier` and `correctness-fix-tier`. `review-code` picks its own specialists, so its line names no depth. On posthog/posthog, add a Copilot line that says whether the PR has a submitted Copilot review or a pending Copilot request, and that Copilot has no depth setting. Read both through GraphQL, because the REST `requested_reviewers` endpoint leaves out app reviewers. Copilot's login is `Copilot` or `copilot-pull-request-reviewer`, in any case:

```bash
gh api graphql -F n=<pr> -f query='query($n:Int!){repository(owner:"PostHog",name:"posthog"){pullRequest(number:$n){reviews(last:100){nodes{author{login}}} reviewRequests(first:50){nodes{requestedReviewer{... on Bot{login} ... on User{login}}}}}}}'
```

Add a Veria AI line worded from the `veria` entry, and leave it out when there is no entry, as when Veria review skipped a closed PR. `skipped` says that Veria AI does not review this PR. `clean` says that Veria reviewed the head and nothing needed a fix. `fixed` says that the step fixed Veria's findings and that Veria reviews the fix commits. It adds that `/go` does not wait for that review, and that the merge gate refuses while it runs. `timed-out` says that Veria was still reviewing the head when the wait ended, and that the merge gate refuses while that review runs. `not-started` says that Veria did not start a review of the head, and that the merge gate does not wait for one. `unchecked` says that the step cannot say that Veria's review was addressed, because the pending-review check failed twice, or the last address pass did not read the PR's comments or left one of them with no fix, dismissal, or drafted reply. It adds that the merge gate still reads Veria's state and still counts Veria's review as feedback that nobody addressed.

For a tier skip, give the step's commit range and the reason from its `final-simplify-tier` or `correctness-fix-tier` entry. Offer to capture any items the user wants to keep for later as `/followup` entries.

Then add the Test plan line, built from `## Test plan run` and the `test-plan-tier` entry. Here `<n>` counts the browser items, which are the items with a `pass`, `fail`, or `not-run` verdict.

- `skipped`: "Test plan: skipped by its tier, <base>..<head> (<reasons>)."
- `manual`: "Test plan: written, not executed (<reason>). Check these by hand before merging:", followed by the plan's items verbatim and the path to `plan.md`. When `test-plan` wrote no plan, the reason says so and no items follow.
- `passed`: "Test plan: <p> of <n> browser items passed on <workspace> at <sha>. Screenshots in <dir>.", followed by one line per browser item with its verdict and screenshot path. When items were `manual`, add "Not automated:" and those items.
- `failed`: "Test plan: <f> of <n> browser items failed on <workspace> at <sha>. Screenshots in <dir>.", followed by one line per browser item with its verdict. Each failed item's line also gives its evidence and screenshot path, and each `not-run` item reads "not run". When items were `manual`, add "Not automated:" and those items.
- `not-run`: "Test plan: warranted but not run: <reason>. To unblock: <unblock>. Running `/go` again retries it."

When `## Test plan run` holds a teardown note, add that the devbox or its port forward may still be running, with the note's unblock text.

A `failed` result also appears among the `merge-blocker` flagged calls that lead the section. A `not-run` result's `## Blocked` entry leads the section, ahead of the flagged calls, as an item that keeps the PR from merging. Do not open the report with `Blocked:` for it, because the run did not stop.

Then report the rest:

- Commits added during the run: `git log <loop base>..HEAD --oneline` when the branch has a stage 1 commit, otherwise `git log <simplify-commit sha>^..HEAD --oneline` using the state file's first recorded sha (everything is pushed by now, so `@{u}..HEAD` comes back empty). When `sync-branch` records a sha, that range would list base commits too, so use `git log <ref>..HEAD --oneline` with the ref from `sync-from`, and say that Sync branch squashed the earlier commits and rebased them. When it reads `skipped`, give the reasons in one line
- The commits that landed after the last review read the branch, listed separately with their files: `git log --name-only --format='%h %s' <input_sha>..HEAD`, where `<input_sha>` is the value `correctness-review.py status` reports, or `run-review.py status` when no correctness review ran, or the `simplify-commit` sha when neither reports one. When `sync-branch` records a sha that `<input_sha>` came before (`git merge-base --is-ancestor <input_sha> <sync-from sha>` succeeds), list `<input_sha>..<sync-from sha>` and `<sync-branch sha>..HEAD` instead, because the squash replaced the commits that the reviewer read. No reviewer read those changes, so the user may want to look at them. Correctness fix review reviews every fix round unless its tier skips the review, so this list holds the fix commit whose review the tier skipped, and it is empty when no round's review was skipped.
- The PR URL (`gh pr view --json url -q .url`)
- Gap entries logged this run (misses and false positives, with the `reviewhog-gaps.md` path), or that ReviewHog was skipped/timed out
- Any drafted replies to human reviewers awaiting approval; these are never posted automatically

If any step failed, tell the user which one and what's needed to finish it; the state file keeps it as the resume point for the next `/go`.

## Final status

When `MERGE_PR` is true, open with one line that says whether the PR merged, was added to the merge queue, or was not merged. Take it from `## Merge`, with each reason the gate gave, or, when the Merge step did not run, give the reason it did not, such as red or unfinished CI. When `## Merge` records `manual_merge: true`, say that the PR needs a manual merge: each reason is a comment from a person that `/go` never answers, so running `/go` again will not merge it. Say that the user can read those comments and merge the PR by hand, or that `/go --merge-pr` will merge it after each commenter approves the head.

When `SKIP_CI` is true, ignore `## CI`, which may describe an older head, and read `ci-check-status.sh` once, as the Report section does, and give CI's state at HEAD in every case. That script does not count a cancelled check as failed, and it counts a check whose state it does not recognize as pending. So when the Merge step refused over checks, also list each check the gate refused with the state the gate read, and say that those states describe CI when the Merge step ran. When the PR merged or was queued, say that `/go` did not wait for CI and does not watch it after the merge. When the Merge step refused over a failed, cancelled, or unrecognized check, or because `stamphog` ends in `ci-pending`, say that `/go` does not watch or repair CI under `--skip-ci`, and that `/go --yolo` without `--skip-ci` waits for CI, repairs it, and asks stamphog again. Skip the `## CI` lines below.

Otherwise give the CI line from `## CI`:

- `passed`: "CI: passed at <sha>."
- `failed`: "CI: failed at <sha>: <failing checks with links>." Say what the route tried and what a fix needs. Say that the PR cannot merge while CI is red, even when stamphog approved this head, and that running `/go` after the fix resumes the pipeline.
- `timed-out`: "CI: still running at <sha> when the watch timed out." Say that Merge did not run, and that running `/go` again resumes at Wait for CI and keeps watching.
- `waiting`: say what CI waits on, with the links. Say that Merge did not run, and that running `/go` again once that is resolved resumes at Wait for CI.

Repeat the stamphog line, worded as the Report section words it for the CI state above, when Wait for CI asked stamphog again or when the CI state changes what the line says, such as an approval given while CI ran that now stands on a green or a red head. When Wait for CI committed repairs, list each repair commit with its files, because no reviewer read them. When `veria` is not `skipped`, also say that Veria AI reviews the repair commits, that `/go` does not wait for that review, and that the merge gate refuses while it runs.
