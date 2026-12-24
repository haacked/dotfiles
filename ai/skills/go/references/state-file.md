# State file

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

Step values are `git rev-parse --short HEAD` captured when the step finished (`done` for `implement`, the PR number for `pr`, the sha at request time or `skipped` for `reviewhog-requested`, the sha followed by `skipped`, `manual`, `passed`, `failed`, or `not-run` for `test-plan`, the sha at the verdict, followed by `codeowners` when a code owner's review gates the PR or `ci-pending` when stamphog did not judge the PR while CI was still unresolved, or `skipped` for `stamphog`, the sha followed by `merged`, `enqueued`, or `refused` for `merge`). `veria` is `skipped`, or the sha followed by `clean`, `fixed`, `timed-out`, `not-started`, or `unchecked`. `sync-branch` is the head that the Sync branch step pushed, or `skipped` with the reasons in parentheses. It stays done when HEAD moves. The header's `sync-from` holds the full sha that HEAD had before that step rewrote the branch, and the base ref. `ci-started` is the head the CI step pushed and marked ready, and `ci` is recorded only at a head where every check passed. If `branch:` doesn't match the current branch, ignore the file and re-infer as Determine position describes. Restore saved options when resuming without new options; `reviewhog-requested: skipped` also restores `SKIP_REVIEWHOG=true` for older state files. An older state file that records `ci` but no `ci-started` gets `- ci-started: <the ci sha>`, and when it has no `## CI` section, Final status reads its CI line as passed at the `ci` sha. Update `harness` to the current invocation's harness. A resumed pipeline may change harness, but every new `review-code` review must use its current parent harness.

The *review entries* are `reviewhog-requested`, `review-code`, `reviews-addressed`, `final-simplify`, `correctness-review`, `correctness-fix-review`, and `veria`, in pipeline order. When Final simplify, a correctness step, Veria review, or Wait for CI's repairs commit, the step's bookkeeping moves the recorded review entries of the steps before it to the new HEAD, preserving `reviewhog-requested: skipped`, `veria: skipped`, and the outcome after a `veria` sha, so a resume does not send the run back to a review that the step's own commit made stale. Sync branch moves every recorded review entry to the rewritten HEAD when the branch still makes the same change, and only those before `correctness-review` when it does not. Entries of later steps keep their sha, so a later pass still finds them stale.

Persist decisions and references as they arise: the original task or brief, user choices, the plan path, unresolved simplify findings, held replies, review artifact paths, and errors with their next action. Save background agent IDs with their assigned work before continuing. After a restart, check whether those agents are still available and whether their outputs exist before dispatching replacements. Record completed tests against the reviewed commit and working-tree fingerprint. Later edits invalidate those results.

`scripts/run-review.py` owns `.notes/go-review-state.json` and per-attempt files under `.notes/go-reviews/`. Do not edit those files to mark work complete. They record the harness, PR, branch, full input SHA, process status, review artifact, and output fingerprint. The runner saves `running` before launching and `reviewed` only after validating a successful completion and copying the review artifact. `reviewed` means fixes await parent validation, not that the Review step is finished. Keep these files until the pipeline finishes; they let a fresh parent recover without the child conversation.

`scripts/correctness-review.py` owns `.notes/go-correctness-review-state.json`, per-attempt files under `.notes/go-correctness-reviews/`, and the fix log `.notes/go-correctness-review-fix-log.json` in the same way. The fix log holds each review of the current pass, the verdict on each finding, and the checkpoint's decision, and `status` reports the pass under `.loop`. When only a review under the `go-codex-review` names exists, `status` reports it and `run` reuses it while HEAD, the branch, and its findings are unchanged. The next new review writes the new names. `reviewed` means its findings in `findings.json` await the parent's verification. The parent's uncommitted fixes do not make that result stale, but a new commit does. The header's `correctness-run` names the newest correctness review whose findings were verified and fixed, and `correctness-fix-rounds` counts the fix commits the correctness steps made on this pass, as Correctness fix review describes.

## Restoring options

When any of `--unattended`, `--merge-pr`, `--yolo`, and `--attended` is present, the options set `MERGE_PR` and `UNATTENDED` as Parse arguments describes. When none is present and Determine position resumes, each comes from the state file's `merge-pr` or `unattended` field, whatever other options the invocation passes. A saved `unattended: false` stays false, because it can record an earlier `--attended`.

When no option and no saved field gives a value, as on a new cycle or without a state file for this branch, `MERGE_PR` is false and the membership check sets `UNATTENDED`. An earlier task's opt-in to merging does not extend to the next task. The check is `repo-membership.sh`, which Determine position's first command runs, and its exit code decides:

- 0: the user owns the repo the PR targets, or is an active member of the organization that owns it. `UNATTENDED` is true.
- 3: neither holds. `UNATTENDED` is false.
- Any other code, or no result: the check could not tell. `UNATTENDED` is false for this run. Leave `unattended` out of the state file, so the next `/go` checks again.

When the check sets `UNATTENDED`, the position report starts with one line that gives the result, the reason the check printed, and the flag that changes it, such as "Unattended: PostHog/posthog: active member of the PostHog organization. `--attended` turns this off." or "Attended: acme/widgets: acme is neither you nor an organization you are a member of. `--unattended` turns it on."

When none of `--unattended`, `--merge-pr`, `--yolo`, `--attended`, and `--skip-ci` is present and Determine position resumes, `SKIP_CI` comes from the state file's `skip-ci`. A new cycle starts with it false. So `/go --skip-ci` on a resume keeps a saved `merge-pr: true`, and `/go --yolo` on a resume turns off a saved `skip-ci: true`. After those values are settled, when `SKIP_CI` is true and `MERGE_PR` is false, set `SKIP_CI` to false and say in the position report: "--skip-ci needs --yolo or --merge-pr; ignoring it, so /go waits for CI and does not merge." When `--max-fix-rounds` is not present, `MAX_FIX_ROUNDS` comes from the state file's `max-fix-rounds` on a resume, and is 5 on a new cycle or when the state file has none. Once Determine position has decided between a resume and a new cycle, write the resulting values back to the state file's header, except `unattended` when the membership check could not tell.

## Before a push

Before the CI step pushes, and before the pushes in Request ReviewHog, Address reviews, and Sync branch, check `.notes/correctness-unresolved.md`. When it is non-empty, an `address-pr-reviews` run confirmed findings in this checkout's commits and did not fix them. Do not push: stop the run with a `## Blocked` entry that quotes the file and says that the user deletes it after fixing or accepting each finding.
