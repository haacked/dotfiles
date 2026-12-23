# CI

This step pushes the branch and marks the PR ready, which starts CI on GitHub. Stamphog refuses to review drafts, and some workflows run only on PRs that are ready for review. Marking the PR ready before a push would start those workflows on the old head, and the push would cancel them.

Save `active-stage: ci`. In Claude, check whether Address reviews, Final simplify, the correctness reviews, and Veria review left commits unpushed. If `git log @{u}..HEAD --oneline` lists anything, `git push`. Then mark the PR ready, which does nothing when it already is:

```bash
gh pr ready
```

Do not invoke `ci-monitor` here. It blocks until the checks finish, and under Switchboard it ends the turn, so it runs in Wait for CI instead.

In Codex, read [references/codex-ci.md](../codex-ci.md) and follow its Start CI section, including its queue check before pushing and the ready step after it. Do not invoke the excluded `ci-monitor` skill or switch to Claude for this stage.

Before this step pushes, and before the pushes in Request ReviewHog and Address reviews, check `.notes/correctness-unresolved.md`. When it is non-empty, an `address-pr-reviews` run confirmed findings in this checkout's commits and did not fix them. Do not push: stop the run with a `## Blocked` entry that quotes the file and says that the user deletes it after fixing or accepting each finding. A failed push or `gh pr ready` leaves the step incomplete: save the error for the report and stop, because every later step reads the PR at its pushed head. So does a PR head other than HEAD: `gh pr view <pr> --json headRefOid -q .headRefOid` must print the sha that `git rev-parse HEAD` prints, read once more after 10 seconds when it differs. `git log @{u}..HEAD` cannot show that, because it also lists nothing on a branch with no upstream or with a stale tracking ref. Otherwise record `- ci-started: <short HEAD sha>`, set `active-stage: veria-review`, and continue to Veria review.
