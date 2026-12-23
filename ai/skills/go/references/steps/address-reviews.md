# Address reviews

Pass `--no-correctness-review` to every `address-pr-reviews` and `wait-for-pr-reviews` call in this step. Correctness review reads every commit those calls make, so a review inside each call would read the same commits twice. When `UNATTENDED` is true, also pass `--unattended` to every `address-pr-reviews` and `wait-for-pr-reviews` call in this step. They then apply every legit fix that a bot or an owner, member, or collaborator of the repository asked for, post replies to dismissed bot comments, resolve those bot threads, and push without asking. They hold each fix that anyone else asked for. Add a line under `## Flagged calls` for each one, with its author, the ask, and the proposed fix, tagged `merge-blocker`. The merge gate does not refuse for every held fix. The tag does not depend on `MERGE_PR`, because a later `/go --merge-pr` can skip this step. When `MERGE_PR` is true, also add a flagged call tagged `merge-blocker` for each fix those calls made for a comment from a person other than the PR author. Nobody reviewed that change, and the person can delete their comment afterward, so the gate would no longer see it.

If `SKIP_REVIEWHOG` is true, push first, after the `.notes/correctness-unresolved.md` check that the Before a push section of [references/state-file.md](../state-file.md) describes, when `git rev-parse HEAD` differs from `gh pr view --json headRefOid -q .headRefOid`. Find the remote whose push URL, from `git remote get-url --push`, names the PR's head repository from `gh pr view --json headRepositoryOwner,headRepository,headRefName`, and run `git push -u <remote> HEAD:refs/heads/<headRefName>`. The refspec names the PR's branch, so a configured push refspec cannot send the commit elsewhere, and `-u` sets the upstream the CI step reads. When no remote names the head repository, report that and stop. The Review step's `Address review findings` commit is unpushed at this point, and `address-pr-reviews` aborts when local HEAD differs from the PR's pushed head. A failed push leaves the step incomplete: report its error and stop. Then invoke `Skill("address-pr-reviews", args: "--no-correctness-review")` once. A resumed PR can carry human or other-bot feedback, and the skill handles the no-comments case itself. Skip the wait and gap logging because there is no ReviewHog round to compare against. Run the test suite if it made fixes. Record `- reviews-addressed: <short HEAD sha>` either way, with `reviews-addressed-at` as described at the end of this step, and go to Final simplify.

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
