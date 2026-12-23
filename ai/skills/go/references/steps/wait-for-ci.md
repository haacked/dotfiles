# Wait for CI

Save `active-stage: wait-for-ci` and `next-action: watch-ci`. When `ci` already equals HEAD, CI passed at this head in an earlier pass: skip to **CI green** below. When `ci-started` does not equal HEAD, a commit reached HEAD after the CI step pushed, such as a bot commit that Request stamphog pulled. That commit is not a repair, so go back to CI. Commits that the route makes during this step are repairs, and **Repairs move HEAD** handles them.

When `SKIP_CI` is true and `ci-started` equals HEAD, record nothing for `ci`, remove `next-action`, and continue at Merge. Do not invoke `ci-monitor`, follow `references/codex-ci.md`, repair failures, or ask stamphog again after CI.

In Claude, invoke `ci-monitor` with `--no-requeue`, so it never re-enqueues a PR the merge queue dropped. `--merge-pr` keeps `--no-requeue`, because only the Merge step adds the PR to a queue, and only after its gate passes. When `UNATTENDED` is true, add `--unattended`, so `ci-monitor` takes the default at its approval prompts:

```text
Skill("ci-monitor", args: "--no-requeue")            # attended
Skill("ci-monitor", args: "--no-requeue --unattended")  # UNATTENDED
```

Under Switchboard in an attended run, `ci-monitor` may end the turn with an `sb wait`, as Run to the end allows.

In Codex, follow the Watch CI section of [references/codex-ci.md](../codex-ci.md).

Both routes watch checks, rerun confirmed flaky failures, and fix failures caused by this branch. Save the route's outcome with the head it describes under a `## CI` section at the end of the state file, replacing an earlier one:

- `passed`: every check passed at the head.
- `failed`: a check failed and the route could not repair it. Save the failing checks, their links, and what the route tried.
- `timed-out`: checks were still running when the route's time budget ran out. Save the checks still pending.
- `waiting`: CI waits on something outside the run, such as fork workflows that need a maintainer's approval or a merge queue that blocked the PR. Save the reason and the links.

**Repairs move HEAD.** When HEAD has moved past `ci-started`, check `git log --format=%s <ci-started>..HEAD`. Both routes commit a repair with a subject that starts with `Fix CI:`. When every subject does, the commits are the route's repairs. In one state-file write, move every review entry to the new HEAD, move `ci-started` there too when `git log @{u}..HEAD --oneline` lists nothing, and remove `next-action`. The repairs do not reopen review, Final simplify, or the correctness reviews. A repair the route could not push leaves `ci-started` behind, so the next pass goes through CI, which pushes it. When any subject does not start with `Fix CI:`, something other than the route committed it. Remove `next-action` and move nothing, so the position table sends HEAD back through review. `test-plan`, `stamphog`, and `merge` keep the sha they ran against, so the position table finds them stale: the test plan and the stamphog verdict run again at the new head. Test plan removes `report` when it finishes, so Report runs again at the new head.

**CI not green.** When the outcome is not `passed`, leave `ci` unrecorded at HEAD, remove `next-action`, and go to Final status with `active-stage: wait-for-ci` left in place. Skip Merge, even when stamphog approved, because an approval of a red head does not let the user merge. When a repair moved HEAD and CI is still red, do not run Test plan or Request stamphog again in this run. The next `/go` resumes from the first stale step.

**CI green.** Record `- ci: <short HEAD sha>` and remove `next-action`. When `stamphog` equals HEAD and ends in `ci-pending`, stamphog answered before CI finished. Run the Request and wait and Record the verdict sections of [references/stamphog.md](../stamphog.md) again, skipping the draft, label, and code-owner checks, whose answers cannot have changed at this head. Because `ci` now equals HEAD, the entry gets no `ci-pending`. When **Repairs move HEAD** ran in this pass, continue at the first step that the position table lists as missing or stale, because the test plan and the stamphog verdict describe the old head. Otherwise continue at the first step after Wait for CI that the table lists as missing or stale, because a `not-run` test plan stays stale at the same head. Set `active-stage` to that step, or go to Final status when none is.
