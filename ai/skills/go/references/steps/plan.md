# Plan

If `PLAN_FILE` was supplied via `--plan-file`, skip the planner and the existing-plan search below entirely: read the plan file with the Read tool, and derive `SLUG` from its first `#` heading (kebab-cased) if `TASK` wasn't otherwise provided — fall back to slugifying `TASK` or the current branch name if the plan has no clear heading. Still compute `plan_dir` using the snippet below, then copy the plan file to `$plan_dir/$SLUG.md` (creating the directory if needed) so it participates in the same archival convention as planner-authored plans and a later `/go` re-invocation on this branch still finds it — unless `plan_dir` comes back empty (unrecognized repo), in which case skip the copy and just proceed with the original `PLAN_FILE` path. Tell the user which plan you're using, record it, and go to Implement.

If `SKIP_PLANNER` is true, skip the planner but still write a brief: one paragraph covering goal, files in scope, definition of done, and out of scope. Without it, every subagent spawned later interprets the raw task description independently and they diverge. When the task adds a guard that decides when a transformation is safe, or swaps one table or path for another, the definition of done names the property the change must preserve. Use the brief as the spec wherever later steps reference the plan, record `plan: brief` with the brief's text under a `## Brief` section at the end of the state file (a later resume in a fresh session has no other copy), then go to Implement.

First, check whether a plan already exists for this work. Compute the plan directory using the repository documentation conventions:

```bash
repo=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || echo "")
branch=$(git branch --show-current)
if [[ "$repo" == */* ]]; then
  plan_dir=$(~/.dotfiles/ai/skills/note/scripts/notes-path.sh "$repo" plans)
else
  plan_dir=""
fi
```

If `$plan_dir` is set, look for an existing plan in this preference order:

1. `$plan_dir/$SLUG.md`
2. `$plan_dir/${branch##*/}.md` (branch name minus any `owner/` prefix)
3. If the directory contains exactly one `.md` file, use it

If a plan was found, read its first 100 lines with the Read tool (read specific later sections only when a step needs them), briefly tell the user which plan you're using, record it, and skip to Implement.

Otherwise spawn the planner as a sub-agent so its research stays out of the main context:

```text
Agent tool with:
  subagent_type: implementation-planner
  description: "Plan: $SLUG"
  prompt: <TASK> plus any relevant context from this conversation.
    When UNATTENDED is true, add that nobody can answer questions, so the
    planner records each open question and the assumption it made under
    the plan's ## Decisions instead of asking.
```

The planner writes a plan file per its own contract.

When the plan is settled — found, copied, generated, or a brief — record `plan: <path>` (or `plan: brief`) in the state file header.
