# Final status

This step ends every run that reaches Wait for CI, and the completion check in Determine position gives the same message. It records no entry. Give a short message, not a second report. Read the Final status section of [references/report.md](../report.md) and follow it.

Clear `active-stage` and `next-action` only if every stage completed. Otherwise keep the incomplete stage and its next action. Once every step through Report and Wait for CI is recorded at HEAD, re-running `/go` reports completion and stops. New commits or edits make the affected steps stale.
