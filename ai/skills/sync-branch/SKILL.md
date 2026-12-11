---
name: sync-branch
description: Bring the current branch up to date with its base branch and push it. Picks squash, rebase, or merge from the branch's reviewers, commit authors, commit count, and the PRs stacked on it, or takes the strategy as an argument. Can restack the PRs stacked on the branch after a squash or rebase.
argument-hint: "[squash|rebase|merge]"
model: sonnet
metadata:
  execution-tier: balanced
---

# Sync Branch

Update the current branch with its base branch, then push it. The `squash` and `resolve-conflicts` skills do the history work; this skill picks the strategy, runs them in order, and pushes. It also finds open PRs stacked on the branch (PRs whose base is this branch, and PRs on top of those), because a squash or rebase leaves their branches built on commits the branch no longer has.

`strategy_arg` = the text after `/sync-branch`: `squash`, `rebase`, `merge`, or empty. Any other text: show the accepted values and **stop**.

Example invocations:

- `/sync-branch`
- `/sync-branch merge`

## Strategies

| Strategy | Steps | Push |
| --- | --- | --- |
| squash | `squash` skill, then rebase onto the base | `--force-with-lease` |
| rebase | rebase onto the base | `--force-with-lease` |
| merge | merge the base into the branch | plain push |

## Steps

### 1. Gather the Facts

```bash
eval "$(bash "$HOME/.dotfiles/bin/lib/git-pr-base.sh")"
git fetch origin "$BASE"
FACTS_FILE=$(git rev-parse --path-format=absolute --git-path sync-branch-facts)
scripts/sync-branch-facts.sh "$REF" "$BASE" "$DEFAULT" >"$FACTS_FILE" && eval "$(cat "$FACTS_FILE")"
```

The facts file sits in this worktree's git directory, so it never shows up in `git status`. Step 6 reads it.

If the helper leaves `BASE` or `REF` empty, tell the user and **stop**. If `sync-branch-facts.sh` exits non-zero, it refused the branch (detached HEAD, the base branch itself, an operation in progress, uncommitted changes, or remote commits that HEAD lacks): report its message and **stop**.

The script prints these keys. `SQUASH_THRESHOLD` at the top of the script sets the commit count above which it picks squash.

- `STRATEGY` and `REASON`: the automatic choice. It is `merge` when someone other than the PR author reviewed the PR (`REVIEWERS`), the branch has commits from other people (`OTHER_AUTHORS`), or open PRs are stacked on the branch (`STACKED_PRS`), `squash` when the branch has more than `SQUASH_THRESHOLD` commits, and `rebase` otherwise. Bots never count as reviewers or authors. A branch with no open PR has no reviewers.
- `ORG` and `UNKNOWN`: `~/.dotfiles/bin/lib/github-accounts.sh` decides whether each reviewer and author in `ORG` is a bot. It counts a member of one of the org's teams as human, and it reads every other account from `~/.dotfiles/ai/config/github-accounts.tsv`. `UNKNOWN` lists the accounts it could not classify, and the script counts them as humans.
- `BEHIND`: base commits the branch lacks.
- `REMOTE_SHA`: the remote branch's sha at the time of this read, empty when the branch was never pushed. The force push uses it as its lease.
- `HEAD_SHA`: the local branch's sha at the time of this read. The restack script uses it to find stacked PRs that hold this branch's unpushed commits, and refuses a facts file without it.
- `STACKED_PRS` and `STACKED`: the open PRs stacked on the branch at any level, such as `#12, #15`, and one tab-separated row per PR. The header of `sync-branch-facts.sh` lists the row's columns. A row's `eligible` is `yes` only when all of these hold: the user authored the PR; `gh` and origin name the same repository; its branch is on origin and not in a fork; its branch is not the base or default branch; no other open PR in the stack has the same branch; the local branch is absent or matches origin; no worktree has it checked out, rebasing, or bisecting; and it contains its parent's tip, with no merge commits and none of this branch's unpushed commits on top. Otherwise `reason` says which conditions failed. The automatic strategy is merge when any stacked PR exists, because a merge does not rewrite the commits the stacked PRs are built on, and no other branch is pushed.
- `PROTECTED`: the branches that nothing may rebase or force-push, one per line: `BASE`, `DEFAULT`, and the branch origin's HEAD names. The restack script refuses a facts file without it.
- `UNCLEAR`: facts the script could not settle, such as a failed GitHub lookup or an author who shares the user's name under another email. A failed lookup of stacked PRs lands here, so a squash or rebase asks first. So does a `gh` that reads PRs from a repository other than origin, or one the script could not compare with origin, because the PRs it found may then belong to another repository.

### 2. Classify Unknown Accounts

Skip this step when `strategy_arg` is set or `UNKNOWN` is empty. Otherwise ask the user whether each account in `UNKNOWN` is a bot or a human, and record each answer:

```bash
bash ~/.dotfiles/bin/lib/github-accounts.sh record "$ORG" <account> bot   # or human
```

Then run Step 1 again. If `ORG` is empty, or the user leaves an account unclassified, it stays a human. Tell the user when a recorded answer adds an uncommitted change to `~/.dotfiles`.

### 3. Choose and Announce

The strategy is `strategy_arg` when given, otherwise `STRATEGY`. Before acting, tell the user which strategy runs and why: quote `REASON`, or say the argument chose it. When the argument differs from `STRATEGY`, also state `REASON` so the user sees what the facts say.

If `BEHIND` is `0`, report that the branch already contains `$BASE` and **stop**.

Ask the user before running squash or rebase when any of these hold, and stop unless they confirm:

- `UNCLEAR` is non-empty.
- `NOTES` from the helper is non-empty.
- `BASE` differs from `DEFAULT`, so the branch is stacked on another branch. Name the base and how the helper found it (`SOURCE`, `PR`).
- `STACKED_PRS` is non-empty. List each PR with its author and, when `eligible` is `no`, its `reason`. Say that a squash or rebase leaves those branches built on the old commits. Ask this together with any other question in this list, as one message, and offer:
  1. Switch to merge (recommended), because a merge does not rewrite the commits the stacked PRs are built on and pushes no other branch.
  2. Rewrite, then restack the eligible PRs and print the commands for the rest.
  3. Rewrite and only print the commands for every PR.

  Only an explicit pick of 1, 2, or 3 counts; a bare "yes" or "continue" is not a pick, so ask again. Option 1 changes the strategy to merge for Steps 4 and 5. State the choice in your reply so Step 6 can find it. Restacking force-pushes branches other than this one, so it never runs without option 2.

For merge, report a non-empty `UNCLEAR` and continue, because a merge rewrites no history.

### 4. Update the Branch

**squash**: invoke the `squash` skill with `--parent $REF`. If it reports nothing to squash, continue. If it stops for any other reason, report that and **stop**. Then run the rebase below.

**rebase**:

```bash
git rebase "$REF"
```

**merge**:

```bash
git merge --no-edit "$REF"
```

If the rebase or merge stops on conflicts, invoke the `resolve-conflicts` skill. Then confirm the operation finished and the branch contains the base:

```bash
~/.dotfiles/ai/skills/resolve-conflicts/scripts/conflict-status.sh   # first field must be "none"
git merge-base --is-ancestor "$REF" HEAD
```

If either check fails, or `resolve-conflicts` could not resolve a conflict, **stop** without pushing. Report which files still conflict and that `/resolve-conflicts --abort` returns the branch to where it started.

### 5. Push

Confirm `git branch --show-current` still prints `$BRANCH`. Never pass `--force` or `-f`, and never push to `$BASE` or `$DEFAULT`.

| Strategy | `REMOTE_SHA` empty | `REMOTE_SHA` set |
| --- | --- | --- |
| squash, rebase | `git push -u origin "$BRANCH"` | `git push --force-with-lease="refs/heads/$BRANCH:$REMOTE_SHA" origin "$BRANCH"` |
| merge | `git push -u origin "$BRANCH"` | `git push origin "$BRANCH"` |

The lease names `REMOTE_SHA` instead of relying on `origin/$BRANCH`, because any fetch moves that tracking ref and would let the push overwrite commits nobody here has seen.

If the push is rejected, report git's message and **stop**. Do not retry with a stronger force.

### 6. Restack Stacked PRs

Skip this step unless the user chose option 2 or 3 in Step 3. The restack script runs after the push, because it refuses to run until origin has the new tip.

First print the facts file's `STACKED_PRS` line with `grep '^STACKED_PRS=' "$(git rev-parse --path-format=absolute --git-path sync-branch-facts)"`. If it does not list exactly the PRs you showed the user in Step 3, another run of Step 1 replaced the file: report that and **stop**, because the user has not seen the PRs it now lists. Otherwise run exactly one of these commands.

Option 2, which force-pushes the eligible PRs' branches:

```bash
FACTS_FILE=$(git rev-parse --path-format=absolute --git-path sync-branch-facts)
scripts/restack-children.sh "$FACTS_FILE" "$(git rev-parse HEAD)"
```

Option 3, which pushes nothing:

```bash
FACTS_FILE=$(git rev-parse --path-format=absolute --git-path sync-branch-facts)
scripts/restack-children.sh --print-only "$FACTS_FILE" "$(git rev-parse HEAD)"
```

The script rebases each eligible PR's branch in a temporary worktree onto its parent's new tip, and pushes it with a lease on the sha in the facts file. It never touches the current worktree and never moves a local branch. For a restacked PR whose local branch exists, it prints the `git branch --force` command that moves that branch to the pushed commit. A PR on top of one it did not restack stays untouched. For every PR it does not restack, it prints the reason and the commands that restack the PR by hand. It prints no commands for a PR whose branch is the base or default branch, could not be read from origin, has merge commits, does not contain its parent's tip, or holds this branch's unpushed commits. If it exits non-zero, report its message.

### 7. Report

```bash
git log --oneline "$REF"..HEAD
```

Summarize the strategy and its reason, what `squash` and `resolve-conflicts` changed, and the push result. When `STACKED_PRS` is non-empty, include the restack script's output as it printed it. Under merge, list each stacked PR as untouched, because the merge did not rewrite the commits they are built on.
