# Review

Resolve the PR URL with `gh pr view --json url -q .url`. Save `active-stage: review-code` and `next-action: run-review` in the parent state. Pass the intent path that Judgment calls in [references/change-rules.md](../change-rules.md) defines as `--intent`, and read that file first unless it is in context. Then run:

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
