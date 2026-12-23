# Implement

`EXECUTION` picks the path, and `plan` means the plan's `**Execution**` line picks it. The stage loop runs when that choice is `staged` and the plan has two or more `### Stage <N>:` headings. Everything else takes the single pass: a brief, a plan with no `**Execution**` line (such as one from Plan Mode, or one written before the planner added the line), a `single pass` plan, and a plan with fewer than two stages.

When `EXECUTION` is `staged` but the run has only a brief or a plan with fewer than two `### Stage <N>:` headings, the flag cannot take effect. Take the single pass and flag the override under `## Flagged calls`.

Two rules in [references/change-rules.md](../change-rules.md), Judgment calls and Smallest complete change, govern the code edits. Read that file before you start either path. The single pass follows both in main context, and the stage loop gives both to each stage implementer. The only other agent that gets them is the Fable agent that fixes correctness findings. The test writer, the `review-code --fix` agents, and the correctness reviewer do not get them. The fixes in Correctness review and Correctness fix review follow both.

## Single pass

Read [references/single-pass.md](../single-pass.md) and follow it. It records `- implement: done`.

## Stage loop

Each stage is written, checked, and committed by fresh agents, one stage at a time. The parent orchestrates and reads no code, so a five-stage plan costs main context about what a one-stage plan does, and an interrupted run resumes in the substep it stopped in.

A stage's commit is the newest first-parent commit that `git log --first-parent -F --grep "Implement $SLUG stage <N>:" -1 --format=%h` finds. The *loop base* is the parent of the stage 1 commit. When that parent is the `Continue work on $SLUG` commit that the stage loop makes when it starts on a dirty tree, the loop base is that commit's parent instead, so every `<loop base>..HEAD` range includes the pre-loop edits.

Read [references/stage-loop.md](../stage-loop.md) and follow it. It covers the loop's start, each stage's tests, implementation, check, and commit, and the prompt optimizer after the last stage, which records `- implement: done`.
