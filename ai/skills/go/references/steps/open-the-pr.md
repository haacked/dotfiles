# Open the PR

If the test-gap dispatch from [references/adopt-branch.md](../adopt-branch.md) is still outstanding, collect and fold it in now as that file describes, so the PR opens at a head that includes the tests. On posthog/posthog, `create-pr` requests a Copilot review as it opens the PR, and ReviewHog may run a Standard round on its own at the head the PR opens at, depending on the author's PostHog Review settings.

Check for an existing PR on the current branch. The helper looks up the local branch name and then the name of the branch's upstream on origin, and it takes origin's PR over a fork's PR from a branch of the same name:

```bash
unset PR PR_HEAD NOTES
bash -c 'command -v gh' >/dev/null 2>&1 && eval "$(GIT_PR_BASE_TIMEOUT=30 bash "$HOME/.dotfiles/bin/lib/git-pr-base.sh" 2>/dev/null | grep -E '^(PR|PR_HEAD|NOTES)=')"
[ -n "${NOTES+set}" ] || echo "lookup failed"
```

The helper prints `NOTES` last, so the block prints `lookup failed` when the helper stopped before its end or printed nothing. The block also prints it when bash finds no `gh` on `PATH`, because the helper then skips its PR lookup and adds no note. The check runs in bash, as the helper does, because a shell function or alias named `gh` in the calling shell does not reach the helper. An empty `PR` then says nothing about whether the branch has a PR. Read that line and `NOTES` before `PR`, because `create-pr --force` updates a PR that it finds:

- The block printed `lookup failed`, or `NOTES` says GitHub was unreachable: repeat this lookup once. If either happens again, `/go` cannot tell whether the branch has a PR, so it stops with a `## Blocked` entry that says so.
- It says the PR's base has no local ref: an open PR exists, but `PR` is empty. Run the `git fetch` command it names once. If the fetch fails, `/go` stops with a `## Blocked` entry that quotes the fetch's error. Otherwise repeat this lookup. If the note is still there after a fetch that succeeded, origin has no such branch, as when the PR targets a branch of another repository than origin. `/go` then stops with a `## Blocked` entry that quotes the note and says to fetch the PR's base into a local branch of the same name and run `/go` again.
- It says the helper found the PR through the upstream branch: `/go` stops. Its later pushes and PR lookups use the local branch name, so they would miss PR `$PR` on `origin/$PR_HEAD`. Write a `## Blocked` entry that names `PR` and `PR_HEAD` and gives both ways on. When that PR is this branch's PR, run `git branch -m "$PR_HEAD"` and change the `branch:` line of `.notes/go-state.md` to `$PR_HEAD`, because `/go` ignores a state file that names another branch. When it is not, `origin/$PR_HEAD` is the branch this one was created from: run `git config branch.<branch>.parent "$PR_HEAD"` with the local branch name, so the helper leaves that branch out of its upstream lookup. Then open the PR with `/create-pr --parent "$PR_HEAD"`, because the helper can ignore a recorded parent as rewritten or stale, and `create-pr --force` would then open the PR against the default branch. Then run `/go` again.

When `UNATTENDED` is true, each stop follows Unattended runs, and in an attended run it stops the same way. Otherwise, if `PR` is non-empty, a PR already exists: leave it alone and move on. If `PR` is empty, open one as a draft:

```text
Skill("create-pr", args: "--force")
```

Record `- pr: <number>` in the state file, using the existing PR number when one was found.
