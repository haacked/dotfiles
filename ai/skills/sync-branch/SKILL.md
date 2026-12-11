---
name: sync-branch
description: Bring the current branch up to date with its base branch and push it. Picks squash, rebase, or merge from the branch's reviewers, commit authors, and commit count, or takes the strategy as an argument.
argument-hint: "[squash|rebase|merge]"
model: sonnet
metadata:
  execution-tier: balanced
---

# Sync Branch

Update the current branch with its base branch, then push it. The `squash` and `resolve-conflicts` skills do the history work; this skill picks the strategy, runs them in order, and pushes.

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
git fetch origin "+refs/heads/${BASE}*:refs/remotes/origin/${BASE}*"
git rev-parse --verify --quiet "refs/remotes/origin/$BASE" >/dev/null && REF="origin/$BASE"
FACTS=$(scripts/sync-branch-facts.sh "$REF" "$BASE" "$DEFAULT") && eval "$FACTS"
```

If the helper leaves `BASE` or `REF` empty, tell the user and **stop**. If `NOTES` says an open PR targets a branch that has no local ref, the helper fell back to another base: run the `git fetch` command the note names, then repeat this step. The helper resolves `REF` before the fetch, so it names a local branch when `origin/$BASE` did not exist yet. That local branch can be behind the fetched one, so the line after the fetch points `REF` at `origin/$BASE`. The fetch names its destination, because a clone that fetches only some branches, such as a single-branch clone, otherwise leaves `origin/$BASE` missing or old. Its refspec is a glob, because git matches a single-name source such as `refs/heads/release` against origin's `refs/heads/refs/heads/release` when origin has no `release` branch. A glob maps each of origin's branches that start with `$BASE` to the tracking ref of the same name, and it writes nothing for `$BASE` when origin has no such branch. If `sync-branch-facts.sh` exits non-zero, it refused the branch (detached HEAD, the base branch itself, an operation in progress, uncommitted changes, remote commits that HEAD lacks, or an open PR that targets another base than `BASE`): report its message and **stop**.

The script prints these keys. `SQUASH_THRESHOLD` at the top of the script sets the commit count above which it picks squash.

- `STRATEGY` and `REASON`: the automatic choice. It is `merge` when someone other than the PR author reviewed the PR (`REVIEWERS`) or the branch has commits from other people (`OTHER_AUTHORS`), `squash` when the branch has more than `SQUASH_THRESHOLD` commits, and `rebase` otherwise. Bots never count as reviewers or authors. A branch with no open PR has no reviewers.
- `ORG` and `UNKNOWN`: `~/.dotfiles/bin/lib/github-accounts.sh` decides whether each reviewer and author in `ORG` is a bot. It counts a member of one of the org's teams as human, and it reads every other account from `~/.dotfiles/ai/config/github-accounts.tsv`. `UNKNOWN` lists the accounts it could not classify, and the script counts them as humans.
- `BEHIND`: base commits the branch lacks.
- `BRANCH` and `REMOTE_BRANCH`: the local branch, and the branch on `origin` it pushes to. `REMOTE_BRANCH` is the name of the branch's upstream when that upstream is on `origin` and is not `BASE` or `DEFAULT`, and `BRANCH` otherwise. The two differ after `gh pr checkout` or `git switch -c <name> --track origin/<branch>`. When git's `branch.autoSetupMerge` is `simple`, a branch created under another name without `--track` gets no upstream, so `REMOTE_BRANCH` is `BRANCH`. A branch created with `--track` from a stacked parent also has the parent as `REMOTE_BRANCH`, and git cannot tell that apart, so the script then adds a note to `UNCLEAR`. The PR lookup and `REMOTE_SHA` use `REMOTE_BRANCH`.
- `REMOTE_SHA`: the sha of `REMOTE_BRANCH` on `origin` at the time of this read, empty when the branch was never pushed. The force push uses it as its lease.
- `UNCLEAR`: facts the script could not settle, such as a failed GitHub lookup or an author who shares the user's name under another email.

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

For merge, report a non-empty `UNCLEAR` and continue, because a merge rewrites no history. The exception is a `REMOTE_BRANCH` that differs from `BRANCH`: ask the user and stop unless they confirm, because the push updates `origin/$REMOTE_BRANCH`. For every strategy, that question names both branches and `PR`.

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
| squash, rebase | `git push -u origin "refs/heads/${BRANCH}:refs/heads/${REMOTE_BRANCH}"` | `git push --force-with-lease="refs/heads/$REMOTE_BRANCH:$REMOTE_SHA" origin "refs/heads/${BRANCH}:refs/heads/${REMOTE_BRANCH}"` |
| merge | `git push -u origin "refs/heads/${BRANCH}:refs/heads/${REMOTE_BRANCH}"` | `git push origin "refs/heads/${BRANCH}:refs/heads/${REMOTE_BRANCH}"` |

Each push names `refs/heads/$BRANCH` as its source instead of `HEAD`, so a checkout that moved to another branch after the check above cannot publish that branch's commit. Each push names `REMOTE_BRANCH` as its destination, so a local branch with another name from its PR's branch updates the PR instead of creating a branch named `BRANCH` on `origin`. The lease names `REMOTE_SHA` instead of relying on `origin/$REMOTE_BRANCH`, because any fetch moves that tracking ref and would let the push overwrite commits nobody here has seen.

If the push is rejected, report git's message and **stop**. Do not retry with a stronger force.

### 6. Report

```bash
git log --oneline "$REF"..HEAD
```

Summarize the strategy and its reason, what `squash` and `resolve-conflicts` changed, and the push result.
