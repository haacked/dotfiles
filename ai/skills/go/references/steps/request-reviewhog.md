# Request ReviewHog

If the test-gap dispatch from [references/adopt-branch.md](../adopt-branch.md) is still outstanding, collect and fold it in now as that file describes, before requesting the round.

ReviewHog is PostHog-internal, and as of 2026-12 its allowlist covers both PostHog monorepos. On any other repo a trigger comment starts nothing and the wait would run to its timeout. If `SKIP_REVIEWHOG` is true, or the repo is not a PostHog monorepo, set `SKIP_REVIEWHOG=true`, record `- reviewhog-requested: skipped`, and go to Review. Tell the user when a PostHog-org repo lands here.

On a resume, run `~/.dotfiles/ai/skills/wait-for-pr-reviews/scripts/check-pending-reviews.sh <owner/repo> <pr>` first. When it reports `reviewhog` pending, a round is already running: go to Review without posting and without changing `reviewhog-requested`. A resume never stacks a second request onto a running round, and once that round finishes, a HEAD past the recorded sha still gets a fresh request.

`scripts/review-tier.py --purpose review-depth` picks the round, the same decision that sets the Correctness review's effort. It returns `deep` for a risky path (such as a migration, auth, a public API, infra, or a dependency file), an uncertain change (such as a rename or a deleted file), an added data-deletion line in a code file, or more than 300 changed code lines, and `standard` otherwise. A failed diff also returns `deep`. `--state` passes the state file, and the script reads its `plan:` entry and that plan's `**Review depth**` line itself. The line can only raise the depth: `standard`, a brief, a plan with no such line (such as one from Plan Mode), or a state file with no `plan:` line lets the diff decide, and any other value forces `deep`. A plan the script cannot read, and an empty `REF`, also give `deep`. A Deep round takes about 14 minutes and runs the custom review skills and perspectives. A Standard round takes about 3 minutes and does not run them.

Push any unpushed commits first, after the `.notes/correctness-unresolved.md` check that the Before a push section of [references/state-file.md](../state-file.md) describes, so ReviewHog reviews the branch's current state. If the push fails, resolve it before posting the trigger comment, or the round reviews a stale head. Then post the trigger comment. Draft PRs are fine, because ReviewHog reviews drafts. A Standard request still posts `--deep` when the PR already has a Deep review, or when that check fails, because ReviewHog refuses a Standard request once a PR has a Deep review and the wait would run to its timeout:

```bash
git push
eval "$(bash "$HOME/.dotfiles/bin/lib/git-pr-base.sh")"
DEPTH_JSON=$(python3 "$GO_SKILL_DIR/scripts/review-tier.py" --purpose review-depth \
  --base "$(git merge-base "$REF" HEAD)" --state .notes/go-state.md)
echo "$DEPTH_JSON"
REVIEW_DEPTH=$(jq -r .tier <<<"$DEPTH_JSON")
PR_NUMBER=$(gh pr view --json number -q .number)
TRIGGER="@posthog review --deep"
if [[ "$REVIEW_DEPTH" == standard ]] \
  && bodies=$(gh api --paginate "repos/{owner}/{repo}/pulls/$PR_NUMBER/reviews" --jq '.[] | select(.user.login == "posthog[bot]") | .body') \
  && ! grep -q '<!-- reviewhog:published:[^>]*:full -->' <<<"$bodies"; then
  TRIGGER="@posthog review"
fi
gh pr comment "$PR_NUMBER" --body "$TRIGGER"
```

A request at a head that already has a published review in that mode starts no run, and the pending check and the merge gate count that earlier review as the finished round. Record `reviewhog-tier: <tier> <short base>..<short HEAD> (<reasons, or the line count for standard>)` in the header, replacing an earlier entry, so the Report step can name the round that ran. The tier is the round the posted trigger asked for: `deep` when `TRIGGER` ends in `--deep`, with the reason `forced-deep: the PR already has a Deep review, or the check for one failed` when `DEPTH_JSON` said `standard`. Otherwise take the tier and reasons from `DEPTH_JSON`. Tell the user which trigger you posted and why.

If the comment fails to post, tell the user, set `SKIP_REVIEWHOG=true`, and record `- reviewhog-requested: skipped`. Otherwise record `- reviewhog-requested: <short HEAD sha>`. Either way, continue immediately — ReviewHog works in the background while the Review step runs.
