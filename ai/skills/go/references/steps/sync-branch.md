# Sync branch

This step squashes the branch's commits, rebases them onto the current base branch, and force-pushes the result with a lease. It runs while the PR is still a draft, because the CI step marks the PR ready, and GitHub then requests code owners and starts CI and Veria AI's review. It runs once per state file. Later steps add their fixes as commits on top, and nothing squashes those.

When `sync-branch` or `ci-started` is recorded, the step is done: set `active-stage: ci` and continue at CI. When the position script returned the substep `finish-or-undo`, go to **Finish or undo** below.

1. Remove this step's `## Blocked` entry when there is one. Check that `git status --porcelain` prints nothing and that `correctness-fix-review` names HEAD. When either fails, run `go-position.py` and follow it, because the bookkeeping below would otherwise mark code as reviewed that no reviewer read. Then run the check that the Before a push section of [references/state-file.md](../state-file.md) describes.

2. Ask whether the branch can be rewritten without a question to the user:

   ```bash
   "$GO_SKILL_DIR/scripts/sync-check.sh" eligible <pr>
   ```

   It prints JSON. When `eligible` is false, change nothing and record `- sync-branch: skipped (<reasons>)` in the bookkeeping. A nonzero exit counts as a refusal too: use its error as the reason.

3. In one state-file write, save `active-stage: sync-branch` and `sync-from: <head> <ref>` from that JSON, with the full sha. Do this before the rewrite, because a resume finds the old commits only through this entry.

4. Invoke the skill:

   ```text
   Skill("sync-branch", args: "squash --abort-on-conflict")
   ```

   When the skill would ask a question, do not answer it and do not pass it on. Stop the skill there and go to step 5. `eligible` found nothing to ask about, so a question means that a lookup failed or the PR changed since.

5. Compare the branch with what the reviewers read. Take both values from `sync-from`:

   ```bash
   "$GO_SKILL_DIR/scripts/sync-check.sh" compare <ref> <sync-from sha>
   ```

   `same` says whether the branch still makes the same change to its base. A rebase that reported no conflict can still change it, because a merge driver or a recorded resolution can settle a conflict without a message. `pushed` says whether origin's branch contains the rewritten HEAD. `undoable` says whether `git reset --keep <sync-from sha>` loses nothing and a plain push works after it. A nonzero exit leaves the step incomplete: save the error for the report and stop.

   - `head` equals the `sync-from` sha: nothing was rewritten. Record `skipped (<what the skill reported>)`.
   - `pushed` is true: record the new HEAD.
   - `pushed` is false: the rewrite did not reach origin, as after a conflict, a rejected push, or a squash whose commit failed. When `undoable` is true or the tree is clean, run `git reset --keep <sync-from sha>`, so the CI step's plain push still works, and record `skipped (<what the skill reported>)`. The reset loses nothing on a clean tree here, because step 4 just made every commit that it drops. A resumed run cannot know that, so **Finish or undo** requires `undoable`. Otherwise, or when the reset refuses, follow the "Anything else" bullet of **Finish or undo**.

   When the skill stopped on a conflict, also add a line under `## Flagged calls` that names the conflicting files and says that the PR conflicts with its base. It needs no `merge-blocker` tag, because the merge gate refuses a PR that GitHub does not report as mergeable. Do not resolve the conflict here, because `resolve-conflicts` asks the user about most of them.

**Finish or undo.** The step stopped after it rewrote the branch. Run the `compare` command from step 5:

- `same` and `pushed` are both true: go to the bookkeeping and record HEAD.
- `pushed` is false and `undoable` is true: run `git reset --keep <sync-from sha>`. Then start the step over at step 1.
- `same` is false and `pushed` is true: go to the bookkeeping.
- Anything else: reset nothing. Stop the run with a `## Blocked` entry that gives the `sync-from` sha and HEAD, says that HEAD is not on origin and whether origin's tip is an ancestor of HEAD, of `sync-from`, or of neither, names any uncommitted files, and asks whether to keep HEAD or return to `sync-from`. When origin's tip is an ancestor of neither, neither answer can continue, so the entry instead asks the user to push HEAD, or to move the branch to origin's tip, by hand. The user answers in the plan's `## Decisions`, or returns the branch to one of the two states by hand. The next `/go` enters here again:
  - Return to `sync-from`: read origin's tip as Keep HEAD does. When it is not an ancestor of `sync-from`, stop again, because the CI step's plain push would be rejected after the reset. Otherwise, when the tree is clean, run `git reset --keep <sync-from sha>` and start the step over. When it is dirty, stop again with the same entry, because only the user can say what to do with those files.
  - Keep HEAD: when the tree is dirty, stop again. Otherwise read origin's tip with `git ls-remote origin refs/heads/<branch>`. When that tip is an ancestor of `sync-from` or of HEAD, run `git push --force-with-lease=refs/heads/<branch>:<that tip> origin refs/heads/<branch>:refs/heads/<branch>`. When it is not, stop again, because the push would delete a commit that nobody here has seen. After the push, go to the bookkeeping.
  - HEAD already descends from `sync-from`: the position script no longer returns this substep.

**Bookkeeping.** Keep `sync-from` in the header, because Report reads it. Every write below also removes this step's `## Blocked` entry when there is one. In one state-file write:

- Skipped: record `- sync-branch: skipped (<reasons>)`, move no review entry, because HEAD did not move, and set `active-stage: ci`.
- `same` is true: move every recorded review entry to HEAD, record `- sync-branch: <short HEAD sha>`, and set `active-stage: ci`. The new base can still break a change that the rebase left alone. CI tests that.
- `same` is false after step 5: move only the review entries before `correctness-review` to HEAD, record `- sync-branch: <short HEAD sha>`, and set `active-stage: correctness-review`. Continue at Correctness review, which reads the whole branch. Its fixes stay as commits on top, and CI pushes them.
- `same` is false after **Finish or undo**: record `- sync-branch: <short HEAD sha>`, remove `active-stage`, and move no review entry, because commits from outside the step may be on the branch. Then run `go-position.py`, which sends HEAD back through review.
