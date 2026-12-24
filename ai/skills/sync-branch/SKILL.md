---
name: sync-branch
description: Bring the current branch up to date with its base branch and push it. Picks squash, rebase, or merge from the branch's reviewers, commit authors, commit count, and the PRs stacked on it, or takes the strategy as an argument.
argument-hint: "[squash|rebase|merge] [--abort-on-conflict]"
model: sonnet
metadata:
  execution-tier: balanced
---

# Sync Branch

Update the current branch with its base branch, then push it. The `squash` and `resolve-conflicts` skills do the history work; this skill picks the strategy, runs them in order, and pushes. It also finds open PRs stacked on the branch (PRs whose base is this branch, and PRs on top of those), because a squash or rebase leaves their branches built on commits the branch no longer has.

`strategy_arg` = the text after `/sync-branch` once an `--abort-on-conflict` flag (if present) is stripped: `squash`, `rebase`, `merge`, or empty. Any other text: show the accepted values and **stop**. `--abort-on-conflict` aborts a rebase or merge that conflicts instead of resolving it, and returns the branch to where it started, for a caller that nobody is watching.

Example invocations:

- `/sync-branch`
- `/sync-branch merge`
- `/sync-branch squash --abort-on-conflict`

## Strategies

| Strategy | Steps | Push |
| --- | --- | --- |
| squash | `squash` skill, then rebase onto the base | `--force-with-lease` |
| rebase | rebase onto the base | `--force-with-lease` |
| merge | merge the base into the branch | plain push |

## Steps

### 1. Gather the Facts

```bash
unset BASE REF SOURCE PR PR_HEAD DEFAULT NOTES
PRBASE=$(bash "$HOME/.dotfiles/bin/lib/git-pr-base.sh") && eval "$PRBASE"
if [ -z "$BASE" ] || [ -z "$REF" ]; then
  echo "lookup failed"
else
  git fetch origin "+refs/heads/${BASE}*:refs/remotes/origin/${BASE}*"
  git rev-parse --verify --quiet "refs/remotes/origin/$BASE" >/dev/null && REF="origin/$BASE"
  FACTS=$(scripts/sync-branch-facts.sh "$REF" "$BASE" "$DEFAULT") && eval "$FACTS" && printf '%s\n' "$PRBASE" "$FACTS" && printf 'REF=%q\n' "$REF"
fi
```

The command prints the helper's keys (`BASE`, `REF`, `SOURCE`, `PR`, `PR_HEAD`, `DEFAULT`, `NOTES`), then the facts, and then `REF` again. The helper's `PR` is the first `PR=` line, and the facts' `PR` is the second. The last `REF=` line holds the `REF` that the script ran with, which the line after the fetch can change, so take `REF` from that line and not from the helper's. A later step can run in a new shell that no longer has these variables, so take every value a later step names, `$REF`, `$BASE`, `$DEFAULT`, `$BRANCH`, and `$REMOTE_BRANCH` included, from this output. Never run the helper or the script again after Step 4 to get them.

The block unsets the helper's keys first, so `BASE` and `REF` are empty when the helper is missing or failed. It then prints `lookup failed` and fetches nothing, because the fetch's glob with an empty `BASE` matches every branch on origin: tell the user and **stop**. If `NOTES` says an open PR targets a branch that has no local ref, the helper fell back to another base: run the `git fetch` command the note names once. If the fetch fails, tell the user its error and **stop**. Otherwise repeat this step. If the note is still there after a fetch that succeeded, origin has no such branch, as when the PR targets a branch of another repository than origin: tell the user to fetch the PR's base into a local branch of the same name, and **stop**. The helper resolves `REF` before the fetch, so it names a local branch when `origin/$BASE` did not exist yet. That local branch can be behind the fetched one, so the line after the fetch points `REF` at `origin/$BASE`. The fetch names its destination, because a clone that fetches only some branches, such as a single-branch clone, otherwise leaves `origin/$BASE` missing or old. Its refspec is a glob, because git matches a single-name source such as `refs/heads/release` against origin's `refs/heads/refs/heads/release` when origin has no `release` branch. A glob maps each of origin's branches that start with `$BASE` to the tracking ref of the same name, and it writes nothing for `$BASE` when origin has no such branch. If `sync-branch-facts.sh` exits non-zero, it refused the branch (detached HEAD, the base branch itself, an operation in progress, uncommitted changes, remote commits that HEAD lacks, or an open PR that targets another base than `BASE`): report its message and **stop**.

The script prints these keys. `SQUASH_THRESHOLD` at the top of the script sets the commit count above which it picks squash.

- `STRATEGY` and `REASON`: the automatic choice. It is `merge` when someone other than the PR author reviewed the PR (`REVIEWERS`), the branch has commits from other people (`OTHER_AUTHORS`), or open PRs are stacked on the branch (`STACKED_PRS`), `squash` when the branch has more than `SQUASH_THRESHOLD` commits, and `rebase` otherwise. Bots never count as reviewers or authors. A branch with no open PR has no reviewers.
- `ORG` and `UNKNOWN`: `~/.dotfiles/bin/lib/github-accounts.sh` decides whether each reviewer and author in `ORG` is a bot. It counts a member of one of the org's teams as human, and it reads every other account from `~/.dotfiles/ai/config/github-accounts.tsv`. `UNKNOWN` lists the accounts it could not classify, and the script counts them as humans.
- `BEHIND`: base commits the branch lacks.
- `BRANCH` and `REMOTE_BRANCH`: the local branch, and the branch on `origin` it pushes to. `REMOTE_BRANCH` is the name of the branch's upstream when that upstream is on `origin` and is not `BASE` or `DEFAULT`, and `BRANCH` otherwise. The two differ after `gh pr checkout` or `git switch -c <name> --track origin/<branch>`. When git's `branch.autoSetupMerge` is `simple`, a branch created under another name without `--track` gets no upstream, so `REMOTE_BRANCH` is `BRANCH`. A branch created with `--track` from a stacked parent also has the parent as `REMOTE_BRANCH`, and git cannot tell that apart, so the script then adds a note to `UNCLEAR`. The PR lookup and `REMOTE_SHA` use `REMOTE_BRANCH`.
- `REMOTE_SHA`: the sha of `REMOTE_BRANCH` on `origin` at the time of this read, empty when the branch was never pushed. The force push uses it as its lease.
- `STACKED_PRS` and `STACKED`: the open PRs stacked on the branch at any level, such as `#12, #15`, and one tab-separated row per PR with the columns `level`, `pr`, `head`, `parent`, `parent_sha`, `author`, and `cross_repo`. `level` is 1 for a PR whose base is `REMOTE_BRANCH` and 2 for a PR on top of that. `parent_sha` is the tip on origin of the branch the PR targets at the time of this read, or `-` when it is unknown or when `gh` reads PRs from a repository other than origin. The script does not check that the PR's branch contains that commit. The automatic strategy is merge when any stacked PR exists, because a merge does not rewrite the commits the stacked PRs are built on. This skill never rebases or pushes a stacked PR's branch.
- `UNCLEAR`: facts the script could not settle, such as a failed GitHub lookup or an author who shares the user's name under another email. A failed lookup of stacked PRs lands here, so a squash or rebase asks first. So does a `gh` that reads PRs from a repository other than origin, or one the script could not compare with origin, because the PRs it found may then belong to another repository.

### 2. Classify Unknown Accounts

Skip this step when `strategy_arg` is set or `UNKNOWN` is empty. Otherwise ask the user whether each account in `UNKNOWN` is a bot or a human, and record each answer:

```bash
bash ~/.dotfiles/bin/lib/github-accounts.sh record "$ORG" <account> bot   # or human
```

Then run Step 1 again. If `ORG` is empty, or the user leaves an account unclassified, it stays a human. Tell the user when a recorded answer adds an uncommitted change to `~/.dotfiles`.

### 3. Choose and Announce

The strategy is `strategy_arg` when given, otherwise `STRATEGY`. Before acting, tell the user which strategy runs and why: quote `REASON`, or say the argument chose it. When the argument differs from `STRATEGY`, also state `REASON` so the user sees what the facts say.

If `BEHIND` is `0`, report that the branch already contains `$BASE` and **stop**, unless `strategy_arg` is `squash` and `COMMITS` is more than `1`. That squash still runs, after the same questions below.

Ask the user before running any strategy, merge included, when `UNCLEAR` says that `gh` and origin name different repositories, or that the two could not be compared, while `SOURCE` is `pr`. The base then came from a PR that may belong to another repository. Name the base and that PR, ask whether that base is right, and stop unless the user confirms it. An answer to another question in this step, such as a pick of "Rewrite anyway", does not confirm the base.

Ask the user before running squash or rebase when any of these hold, and stop unless they confirm:

- `UNCLEAR` is non-empty.
- `NOTES` from the helper is non-empty.
- `BASE` differs from `DEFAULT`, so the branch is stacked on another branch. Name the base and how the helper found it (`SOURCE`, `PR`).
- `STACKED_PRS` is non-empty. List each PR with its author. Say that a squash or rebase can replace the commits those branches are built on, and each author then has to restack their PR. Ask this together with any other question in this list, as one message, and offer:
  1. Switch to merge (recommended), because a merge does not rewrite the commits the stacked PRs are built on.
  2. Rewrite anyway.

  Only an explicit pick of 1 or 2 counts; a bare "yes" or "continue" is not a pick, so ask again. Option 1 changes the strategy to merge for Steps 4 and 5.

For merge, report a non-empty `UNCLEAR` and continue, because a merge rewrites no history. The exception is a `REMOTE_BRANCH` that differs from `BRANCH`: ask the user and stop unless they confirm, because the push updates `origin/$REMOTE_BRANCH`. For every strategy, that question names both branches and `PR`. The question about a base that came from a PR, above, still comes first.

### 4. Update the Branch

**squash**: save the output of `git rev-parse HEAD`, then invoke the `squash` skill with `--parent $REF`. If it reports nothing to squash, continue. If it stops for any other reason, report that and **stop**. Then run the rebase below.

**rebase**:

```bash
git rebase "$REF"
```

**merge**:

```bash
git merge --no-edit "$REF"
```

If the rebase or merge stops on conflicts and `--abort-on-conflict` was given, list the conflicting files with `git diff --name-only --diff-filter=U`, run `git rebase --abort` or `git merge --abort`, undo a squash that ran with `git reset --keep <the saved sha>`, report the files and that nothing was pushed, and **stop**. Without the flag, invoke the `resolve-conflicts` skill. Then confirm the operation finished and the branch contains the base:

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

Summarize the strategy and its reason, what `squash` and `resolve-conflicts` changed, and the push result. When `STACKED_PRS` is non-empty, list each stacked PR with its author and the branch it targets, then add the first of these that applies, and give no commands:

- `UNCLEAR` says that `gh` and origin name different repositories, or that the two could not be compared: say that the stacked PRs may belong to another repository, and give no shas and no restack advice.
- The strategy was merge: say only that the merge did not rewrite the commits the stacked PRs are built on. Do not say that the stacked PRs need no change, because the merged base can conflict with one.
- The strategy was squash or rebase: give `REMOTE_SHA` as `origin/$REMOTE_BRANCH`'s tip at Step 1, or say that Step 1 found no `origin/$REMOTE_BRANCH` when `REMOTE_SHA` is empty. Give the new tip (`git rev-parse HEAD`). For each stacked PR, give its `parent` and its `parent_sha` as the tip that branch had on origin at Step 1, or "unknown" when `parent_sha` is `-`. Say that a squash or rebase can replace commits that the stacked PRs are built on, so their authors may need to restack them. Do not say which commits were replaced or kept, which commit a PR was built on, or that the stacked PRs need no change.

After a squash or rebase, leave out of the restack advice a PR whose `cross_repo` is `false` and whose branch is `$BASE` or `$DEFAULT`.
