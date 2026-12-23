# Merge

Skip this step when `MERGE_PR` is false, or when the PR is no longer open, and go to Final status. Save `active-stage: merge`. It records `- merge: <short HEAD sha> <outcome>`, where the outcome is `merged`, `enqueued`, or `refused`, and sets `active-stage: final-status`.

Choosing `--merge-pr` is the developer's decision to land the PR, which `ci-monitor` and `babysit-prs` leave to the developer. Adding `--skip-ci` is the developer's decision to land it before CI finishes. This step still merges only a PR that passes every check below. When a check fails, the outcome is `refused`: save the reasons under a `## Merge` section at the end of the state file and go to the bookkeeping. Apart from the mergeability retry below, a refusal is final for this run. Two things can still stop a `--skip-ci` merge while CI runs. On a PostHog repository, stamphog answers WAIT until CI finishes, so `stamphog` ends in `ci-pending` and the first check below refuses. A branch protection rule that requires checks makes `gh pr merge` fail, and this step never passes `--auto` or `--admin` to get around it, so it records `refused`.

First check the run itself:

- `ci` equals HEAD, or `ci-started` equals HEAD when `SKIP_CI` is true. `test-plan` equals HEAD with any outcome. `stamphog` equals HEAD, with or without a trailing `codeowners` but not with `ci-pending`, or reads `skipped`. `veria` equals HEAD with any outcome, or reads `skipped`. Without `SKIP_CI`, a red or unfinished CI leaves `ci` unrecorded at HEAD, so a red head never gets here. A `failed` or `not-run` test plan refuses through the next check.
- `## Blocked` is missing or empty, and no line in `## Flagged calls` carries the `merge-blocker` tag.
- The working tree is clean. The gate checks that the PR's head on GitHub is the local HEAD.

Then run the merge gate. It reads the PR from GitHub, changes nothing, and prints a JSON verdict:

```bash
python3 "$GO_SKILL_DIR/scripts/merge-gate.py" --head "$(git rev-parse HEAD)" --addressed-at "<reviews-addressed-at>"
```

Add `--no-reviewhog` when `SKIP_REVIEWHOG` is true. Add `--allow-pending-checks` when `SKIP_CI` is true. Leave out `--addressed-at` when the header has no `reviews-addressed-at`, and the gate refuses. Exit 0 means the PR may merge, 3 means it may not and `reasons` says why, and 1 means the gate could not read the PR and `error` says why. Treat 1 as a refusal.

The script's docstring lists every rule the gate checks.

When the gate passes, read the merge queue:

```bash
~/.dotfiles/ai/skills/ci-monitor/scripts/ci-queue-status.sh "$PR_NUMBER" "<owner>/<repo>"
```

Route on its `state`:

- `no_queue`: merge with the method the gate printed. `--match-head-commit` makes GitHub refuse the merge when a push landed after the gate ran. Never pass `--admin`, `--auto`, or `--delete-branch`.

  ```bash
  gh pr merge "$PR_NUMBER" --<method> --match-head-commit "$(git rev-parse HEAD)"
  ```

  Then read the PR with `gh api graphql -f query='query{repository(owner:"<owner>",name:"<repo>"){pullRequest(number:<pr>){state isInMergeQueue autoMergeRequest{enabledAt}}}}'`. `MERGED` records `merged`. `OPEN` with `isInMergeQueue: true` means the repository merges through GitHub's own merge queue and the command added the PR to it, so record `enqueued`. `OPEN` outside the queue with an `autoMergeRequest` means that GitHub turned on auto-merge because required checks have not passed, which happens under `--skip-ci`. `/go` never lands a PR through auto-merge, so turn it off with `gh pr merge "$PR_NUMBER" --disable-auto`, but only when the same query, extended with `headRefOid` and `autoMergeRequest{enabledBy{login}}`, shows that the head is still HEAD and that `gh api user -q .login` enabled it. Otherwise leave the request alone and name who enabled it in the reason. Then read the PR once more, because it can enter the queue or merge before auto-merge turns off: `MERGED` records `merged`, `isInMergeQueue: true` records `enqueued`, and anything else records `refused`. Any other `OPEN` records `refused`. When a read fails, retry it once. When it fails again, record `refused` and say that auto-merge may still be on and that `gh pr merge <pr> --disable-auto` turns it off. A failed merge command records `refused` with its error.
- `not_enqueued`: the repository merges through Trunk. Comment `gh pr comment "$PR_NUMBER" --body '/trunk merge'` and record `enqueued`.
- `testing`: an earlier enqueue is already in the queue. Record `enqueued` and post nothing.
- `landed`: record `merged`.
- `blocked`, an `error`, or no `state`: record `refused` with the queue's state and reason. A `gh pr merge` here could land the PR around the queue, and re-enqueueing a dropped PR is `ci-monitor`'s gated decision.

**Bookkeeping.** Every exit after `active-stage: merge` ends here. In one state-file write, record `- merge: <short HEAD sha> <outcome>`, save the gate's `approved_by`, `method`, and `manual_merge` and the queue state under `## Merge`, and set `active-stage: final-status`. When the gate printed `address_again: true`, also remove `reviews-addressed` and `reviews-addressed-at`, so the next `/go` runs Address reviews again before it runs the gate.
