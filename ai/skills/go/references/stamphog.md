# Request stamphog

This file continues the `go` skill's Request stamphog step ([steps/request-stamphog.md](steps/request-stamphog.md)). That step has already checked that the PR is open and not a draft and that the repository has a `stamphog` label, and its rule that this step never merges or enqueues the PR stays in force here. `GO_SKILL_DIR` is the skill directory that `SKILL.md` defines.

Stamphog is PostHog's automated PR reviewer. Its `APPROVED` verdict is a GitHub review from `stamphog[bot]` that satisfies the repository's required review, so the user can merge the PR. That holds only when no code owner has to review the PR. When a ruleset or branch protection rule on the base branch requires code-owner review, GitHub requires a review from the team or person that CODEOWNERS assigns each touched path to, and stamphog's approval does not satisfy that requirement. For such a PR, stamphog's verdict cannot change whether the PR merges, so this step does not ask for it.

## Code-owner check

Check whether a code owner has to review the PR:

```bash
python3 "$GO_SKILL_DIR/scripts/code-owners.py"
```

It prints `{"owners": [...], "pending": [...]}`, with teams as `org/slug` and people as their login, and `pending` lists the owners whose code-owner request is still open. `owners` is empty when no rule on the base branch requires code-owner review. Its docstring says how it finds the owners. The merge gate runs the same script. A nonzero exit leaves the step incomplete. Save the error for the report.

When `owners` is not empty, do not request a stamphog verdict, and leave any stamphog label or review on the PR as it is. Read `gh pr view --json reviewDecision -q .reviewDecision`. Save the outcome **Code-owner review**, `owners`, `pending`, and the review decision under `## Stamphog verdict`. Then record `- stamphog: <short HEAD sha> codeowners`, set `active-stage: report`, and go to Report. An owner stays in `owners` after it reviews, so a rerun at a new HEAD does not start asking stamphog once the owner has commented.

## Request and wait

When `owners` is empty, request a verdict at the PR's head on GitHub and wait for it. Run this block as one command with the harness's background or yielding execution support:

```bash
set -o pipefail
PR_NUMBER=$(gh pr view --json number -q .number) || exit 1
HEAD_SHA=$(gh pr view --json headRefOid -q .headRefOid) || exit 1
stamphog_review() {
  gh api "repos/{owner}/{repo}/pulls/$PR_NUMBER/reviews" --paginate \
    --jq ".[] | select(.user.login == \"stamphog[bot]\" and .user.type == \"Bot\" and .commit_id == \"$HEAD_SHA\" and .submitted_at >= \"$1\") | {state, html_url, body}" \
    | jq -s 'last // empty'
}
verdict=$(stamphog_review "") || { echo "reviews API failed"; exit 1; }
if [ "$(jq -r .state <<<"$verdict")" != APPROVED ]; then
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if gh pr view "$PR_NUMBER" --json labels -q '.labels[].name' | grep -qx stamphog; then
    gh pr edit "$PR_NUMBER" --remove-label stamphog || exit 1
  fi
  gh pr edit "$PR_NUMBER" --add-label stamphog || exit 1
  verdict=
  for _ in $(seq 20); do
    sleep 30
    verdict=$(stamphog_review "$since") || { echo "reviews API failed"; exit 1; }
    [ -n "$verdict" ] && break
  done
fi
NOW_SHA=$(gh pr view --json headRefOid -q .headRefOid) || exit 1
[ "$NOW_SHA" = "$HEAD_SHA" ] || { echo "head moved from $HEAD_SHA to $NOW_SHA"; exit 2; }
echo "head: $HEAD_SHA"
echo "${verdict:-no stamphog review at $HEAD_SHA}"
```

An approval at the head ends the wait at once. Otherwise the block removes and re-adds the label, because adding a label that is already on the PR starts no run, and a review from before the add can answer an older question: a WAIT posted while CI was still running, or no review at all after a trivial push. It then accepts only reviews submitted after the add. A run usually finishes in about a minute, and the loop gives up after 10 minutes. A nonzero exit leaves the step incomplete. Exit 2 means a push landed during the wait, so the verdict describes an older head: run `git pull --ff-only`, clear the `ci-started` and `ci` entries, and return to CI. Save the output of any other failure for the report.

## Record the verdict

`APPROVED` is an approval. Every other verdict arrives as a `COMMENTED` review whose body opens by saying it did not approve and then gives the reason. Sort the verdict into one of three outcomes, because each one asks something different of the user:

- **Approved.** The user can merge the PR.
- **Declined.** Stamphog refused, escalated, or gated the PR and removed the label. A human has to act on the reason: change the PR, or ask a person to review it.
- **Not judged.** Stamphog answered WAIT, because another reviewer bot or a required check had not finished, or ERROR, because the run failed. The label stays, and the next push starts a new run.

When no review arrived, read `gh pr view --json reviewDecision -q .reviewDecision` and save it with the outcome. `APPROVED` there means an earlier approval still satisfies the required review.

If the printed head differs from local HEAD, a bot pushed to the branch after the CI step pushed it. Run `git pull --ff-only`, then check that `git rev-parse HEAD` equals the printed head. If it does not, leave the step incomplete. Save the outcome, the review URL, and the reason under a `## Stamphog verdict` section at the end of the state file. Then record `- stamphog: <short HEAD sha>`, and set `active-stage: report`. When the outcome is not judged or no verdict and `ci` does not equal HEAD, record it as `- stamphog: <short HEAD sha> ci-pending` instead, so Wait for CI asks again once CI passes at this head. An approval or a decline is final at this head and gets no suffix. Record the step for every outcome, including no verdict, so a later `/go` at the same head does not wait again. Do not act on a non-approval here: the user decides what to do with it.
