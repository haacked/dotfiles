# Final simplify

The Review and Address reviews steps commit review fixes that Quality passes never read. Save `active-stage: final-simplify`, then list the branch's own commits since the later of `simplify-commit` and a `final-simplify` entry from an earlier pass, using the `git log --first-parent --no-merges` command from Quality passes, so a later pass reads only the commits added since the last simplify pass. If `git merge-base --is-ancestor <start sha> HEAD` fails, a rebase has rewritten the branch since that pass and the fixes can no longer be told apart, so list from the branch's base as Quality passes resolves it. An empty list means the reviews changed nothing: go to the bookkeeping below.

Otherwise decide whether the commits need a simplify pass. Run the tier script from the start sha the list used:

```bash
python3 "$GO_SKILL_DIR/scripts/review-tier.py" --purpose final-simplify --base <start sha>
```

Record `final-simplify-tier: <tier> <short start sha>..<short HEAD> (<reasons, or the line count for skip>)` in the header, replacing an earlier entry. `skip`, which the script returns for a few changed lines or a docs-only change, goes to the bookkeeping below.

Otherwise run `simplify` over those commits, recording declined findings and held comments as Quality passes does:

- Pass the list as the scope, because the fixes are usually pushed by now: `Skill("simplify", args: "Review only the changes these commits made: <shas>. They are review fixes. The rest of the branch already had a simplify pass.")`
- If `simplify` leaves the tree clean, go to the bookkeeping.
- Otherwise run the default `comment-cleanup` over its fixes and the test suite, then commit with `Skill("commit", args: "--force Simplify review fixes")`. Leave the push to the CI step, which checks the merge queue before pushing in Codex.

**Bookkeeping.** Every exit from this step ends here. The simplify commit does not reopen review, so a later resume goes on to Correctness review, which reads it. In one state-file write, move the review entries before `final-simplify` to HEAD, record `- final-simplify: <short HEAD sha>`, and set `active-stage: correctness-review`. `/ran` still shows `review-code` and `address-pr-reviews` as stale after a simplify commit, because neither read it.
