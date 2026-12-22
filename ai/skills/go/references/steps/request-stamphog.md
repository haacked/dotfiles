# Request stamphog

Stamphog is PostHog's automated PR reviewer. Never merge or enqueue the PR from this step, even after an approval. Under `--merge-pr`, the Merge step does that.

Save `active-stage: stamphog`. Skip to Report when the PR is no longer open. If `gh pr view --json isDraft -q .isDraft` prints `true`, the PR was never marked ready at this head, as in a state file written before the CI step marked it ready. Remove the `ci-started`, `veria`, and `ci` entries, set `active-stage: ci`, and go back to CI. Veria never reviews a draft, so a `veria` entry from before the ready flip says nothing about this head. Stamphog refuses drafts, so do not continue.

A repository supports stamphog when it has a `stamphog` label:

```bash
gh api "repos/{owner}/{repo}/labels/stamphog" --silent
```

A 404 means the repository has no trigger label: record `- stamphog: skipped` and go to Report. A repository that has stamphog review every PR needs no label, and its verdict still lands on the PR. Any other failure leaves the step incomplete. Save the error for the report.

Otherwise read [references/stamphog.md](../stamphog.md) and follow it. It records `- stamphog: <short HEAD sha>`, with the `codeowners` or `ci-pending` suffix that the file describes, and the outcome under `## Stamphog verdict`.
