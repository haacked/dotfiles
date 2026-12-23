# Quality passes

Without widening, both passes read the uncommitted work that Implement leaves. `comment-cleanup` reads only that by default. `simplify` also reads commits not yet pushed by default, and an earlier pass may already have read those, so always pass it a scope.

When the state file records `simplify-scope: branch`, Determine position found commits that no `/go` pass has read, and both passes widen to the branch's own commits. Only in that case, resolve the branch's base the way `comment-cleanup --branch` does, so that a stacked branch leaves out its parent PR's commits. If `REF` comes back empty, say so and stop rather than guess. Then list the commits since the base:

```bash
eval "$(bash "$HOME/.dotfiles/bin/lib/git-pr-base.sh")"
echo "REF=$REF"
git log --first-parent --no-merges --format=%h "$(git merge-base "$REF" HEAD)"..HEAD
```

`--first-parent` leaves out commits that a merge from the base branch brought in. Final simplify lists its commits the same way. If the list is empty and the tree is clean, there is nothing to read: skip to recording `simplify-commit`.

When the state file records `simplify-scope: stages`, Implement's stage loop committed the implementation, and both passes widen to the stage commits. List them with `git log --first-parent --no-merges --format=%h <loop base>..HEAD`, using the loop base that the stage loop defines, and use the loop base as `REF` below.

Invoke the `simplify` skill with `Skill("simplify", args: "Review only the uncommitted work.")`, or when the passes are widened, with `Skill("simplify", args: "Review the changes these commits made, plus the uncommitted work: <shas>.")`. It applies its own fixes. Save anything it flags but declines to change under `## Open simplify findings` in the state file for the Report step. If the test-gap dispatch from [references/adopt-branch.md](../adopt-branch.md) is outstanding, collect it now so the tests ride this commit.

Then clean the comments over the same changes:

```text
Skill("comment-cleanup")
```

When the passes are widened, follow it with `Skill("comment-cleanup", args: "--branch --parent <REF>")` for the committed work, substituting the `REF=` value the block above printed so both passes read the same range. Append the items it hands back for the author's call, one line each with file and line, under a `## Held comments` section at the end of the state file, so the Report step still has them after a compaction or a resume.

The Review, Correctness review, and Correctness fix review steps run `comment-cleanup` over their own fixes, `address-pr-reviews` runs it over the fixes it makes in Address reviews, and Final simplify runs it over its simplify fixes. Wait for CI does not, deliberately: `ci-monitor`'s `allowed-tools` fence excludes `Skill` because it reads untrusted CI logs, and widening that fence to tidy comments on a CI hotfix is the wrong trade. The `simplify` skill runs here, before any reviewer reads the code, and again in Final simplify over the review fixes.

If either pass changed a file, or the test-gap tests were folded in, run the test suite once before committing. Then commit. Use a message that matches the situation:

- If the stage loop committed the implementation: `"Clean up $SLUG"`
- If Implement ran in this run: `"Implement $SLUG"`
- If resuming or adopting work that predates this run: `"Continue work on $SLUG"`

```text
Skill("commit", args: "--force <message>")
```

Record `- simplify-commit: <short HEAD sha>` in the state file and remove `simplify-scope` in the same write, so a later cycle does not widen again. Record it even when the `simplify` skill and `comment-cleanup` made no changes and there was nothing to commit, so the step doesn't rerun.
