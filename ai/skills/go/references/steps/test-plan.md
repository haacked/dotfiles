# Test plan

This step decides whether the change warrants a manual test plan, and writes one when it does. In a PostHog monorepo in Claude, it then runs the plan in a visible Chrome against the branch's own labeled devbox. It runs after the CI step pushed the head and Veria review addressed Veria AI's review of it, while CI runs on GitHub, and before Request stamphog, so a failure is already a flagged call when Merge reads the flagged calls. The step never commits, pushes, edits the PR, or fixes the code, and it never asks a question, in attended and unattended runs alike. Its files live under `.notes/go-test-plan/<short HEAD sha>/`, so HEAD does not move and review does not reopen.

It records `- test-plan: <short HEAD sha> <outcome>`, where the outcome is one of:

- `skipped`: the tier script found no UI, HogQL, or cross-component change worth a plan.
- `manual`: the plan was not run in a browser, and that does not block the merge. Either the repo is not a PostHog monorepo or no item can be checked in a browser. Report lists the items, when there is a plan, for the user to check by hand.
- `passed`: every browser item passed.
- `failed`: a browser item failed, a limit kept an item from running, or the runner did not report an item. The step writes a `merge-blocker` flagged call that starts with `Test plan:`.
- `not-run`: the plan was warranted in a PostHog monorepo, in any harness, but could not run. The step writes a `## Blocked` entry that names `Test plan`. The run does not stop for the entry: it continues to Request stamphog, Report, and Wait for CI, and the entry keeps the Merge step from merging like any other.

A run of this step that reaches the end of its reference file removes its `Test plan:` flagged line and its `Test plan` entry in `## Blocked`, then writes the line back only for `failed` and the entry only for `not-run`. Nothing else removes them. So a fix at a new HEAD that passes can merge, and a `not-run` entry, which is stale on every `/go`, goes away once its cause is gone.

When the state file records `test-plan` at HEAD with any outcome but `not-run`, the step is done: continue at the first later step that the position table lists as missing or stale, and change nothing. Otherwise read [references/test-plan-run.md](../test-plan-run.md) and follow it. It ends by continuing at the first later step that the position table lists as missing or stale.
