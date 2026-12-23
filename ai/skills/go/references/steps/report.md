# Report

This step runs while CI may still be running, so the user reads the open items instead of waiting on the checks. Save `active-stage: report`. Read the Report section of [references/report.md](../report.md) and follow it.

Present the report in a message that also makes Wait for CI's first tool call, because a message without a tool call ends the turn. In the same state-file write that starts Wait for CI, record `- report: <short HEAD sha>` and set `active-stage: wait-for-ci`. The report does not end the run. Final status gives the CI result once Wait for CI resolves it.
