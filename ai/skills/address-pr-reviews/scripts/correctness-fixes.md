# Fixing correctness findings

`go` and `address-pr-reviews` both follow this file when they fix the findings of a correctness review, and `address-pr-reviews` follows it when a legit review comment's fix adds or changes a rule. The skill that sent you here says which runner command, namespace, and model names to use. `scripts/correctness-review.py` is the runner in both skills, and the commands below resolve it against the calling skill's directory, not this file's.

Most findings in a later review come from the fix before it: a fix broke an input that worked, handled only the reported input, or shipped a test that did not test the fix. These rules exist to stop that. Each one leaves a record that the next step can check, so do not skip one because the fix looks small.

## Record each verdict

Record every finding's verdict through the runner before you edit code, one call per finding:

```bash
python3 scripts/correctness-review.py verdict --namespace <namespace> --run <run_id> --finding <n> \
  --verdict confirmed|dismissed|deferred --reason "<why>" \
  [--rule "<rule>"] [--mechanism "<mechanism>"] [--origin <origin>] [--dimensions "<dimensions>"] \
  [--test "<path::name>"] [--changed-rows "<rows>"] [--reverses-fix | --no-reverses-fix]
```

- `<n>` counts the findings in `findings_file` from 1.
- `--reason` is required for every verdict. For a dismissed finding, name the guard that catches the input or the caller that never passes it. For a deferred one, say why this change neither introduced nor exposed it.
- A confirmed finding needs `--mechanism` and `--origin`.
  - `--mechanism` names the code mechanism that the finding's input goes through, in a few words that stay the same across reviews, such as `wildcard host matching` or `schedule author predicate`. Two findings that the same function or rule produces share a mechanism.
  - `--origin` is `regression` (the input worked before an earlier fix of this pass and breaks after it), `incomplete` (an earlier finding had the same root cause, and its fix handled only the reported input), `bad-test` (the test an earlier fix added does not test the fix, or the fix has no test), `pre-existing` (no fix of this pass introduced it), `again` (an earlier review raised it and the author dismissed or deferred it), or `new`. In the first review of a pass, use `new` or `pre-existing`, or the origin relative to the fix for a review comment when the pass reviews those fixes.
  - `--rule` and `--dimensions` are the rule and the input dimensions from **State the rule** below.
  - `--reverses-fix` marks a finding whose fix would undo an earlier fix of this pass, such as switching a decision back.
- Add `--test` once the fix's table test exists, and `--changed-rows` with the list from **Compare behavior before and after** and the reverted parts from **Test a table, not the reported input** below.
- Recording the same verdict again for a finding keeps each field the call leaves out, so `--test` and `--changed-rows` can be added alone with `--reason`. `--no-reverses-fix` clears that mark. A different verdict replaces the whole record.

The runner keeps these records in its fix log, which survives a context compaction. It puts every earlier review's findings, verdicts, reasons, and rules in the next review's prompt, so the reviewer does not raise a dismissed finding again without saying why the reason is wrong. It refuses the next review while a finding of the last one has no verdict. It records a verdict only for the last review of the pass, because the reviewer of each later review has read the earlier verdicts.

Then run `python3 scripts/correctness-review.py status --namespace <namespace>` and follow `.loop.next_action`:

- `fix`: fix the confirmed findings with the rules below.
- `checkpoint`: run **The checkpoint** below, and fix nothing until it says to.
- `review`: a fix commit exists, so run the next review.
- `stop`: the pass is over. `.loop.reason` says whether the fixes converged, the pass stopped at the cap or after the checkpoint, or a rebase or an amend replaced the commit the last review read, so that no review can continue the pass. The calling skill says how to report each confirmed finding that is left.

## State the rule

Before you edit code for a confirmed finding, write in the verdict's `--rule`:

- The rule the code must satisfy for every input, in one sentence. Not "handle a paused schedule" but "a save that changes when the schedule next fires requires the saver to pass the access check".
- For a guard that lists cases, the property that the guarded transformation needs, such as "every name in the copied filter resolves on the new table". The guard checks the property and refuses when it cannot show that the property holds.

Then list in the verdict's `--dimensions` the dimensions of input that reach the code, and the values of each. For a schedule predicate, those are the schedule's state, whether it recurs, and which fields the save changes.

## Test a table, not the reported input

Write the test as a table over those dimensions, with one row per combination that the rule decides. Run each row as its own test case, such as a parametrized test or a subtest, so a row that passes before the fix is visible. One loop of asserts hides the rows after the first failure.

The table keeps the input of every finding from every earlier review of this pass, confirmed or dismissed, with its expected result. A dismissed finding's row asserts the behavior the verdict said is correct. Run the whole table and the tests of every file the pass has touched before each fix commit. A fix that flips an earlier row then fails before the reviewer reads it.

Run the table before the fix and see the rows for the finding fail. When a row passes before the fix, the row does not test the fix.

That check reverts the whole fix, so it does not show that each part has a test. For each guard, lock and call site that the fix adds or changes, revert that one alone, run the table, see a row fail, and restore it. Revert the behavior and keep the code running: a row that fails on a missing import or a build error does not test the part. When every row passes, add a row that fails, or record why the part changes no result. List the parts you reverted, and what you did for each one that no row caught, at the end of the verdict's `--changed-rows`.

## Compare behavior before and after

When the fix changes a function with a clear input and output, run the table against the function as it is before this fix's edit and against the fixed function. Copy the file to a scratch file before the edit. The copy holds the code the last review read and each earlier fix that is not committed, so a row that an earlier fix of the same round changed does not count for this one. List each row whose result changed. Each changed row must be one that the rule says should change. When the code cannot run that way, list by reading which callers and which inputs now take a different path. Record the list in the verdict's `--changed-rows`, so the diff reader below and the summary can read it from the fix log after a context compaction.

## A second model reads the fix diff

After the fix and before the commit, dispatch one fresh agent that cannot edit, on a model other than the one that wrote the fix: Opus when Fable fixed, and Fable when another model fixed. In Codex, ask the reviewer CLI the same question. Give it the findings, their rules, the fix diff, the path of the fix log (`.notes/<namespace>-correctness-review-fix-log.json`), and the list of changed rows. The fix diff is `git diff <input_sha> -- . ':(exclude).notes'`, where `input_sha` in the runner's output is the commit the last review read. It shows every tracked change outside `.notes` since that commit, staged or not. Add the contents of each untracked file that the fix added. A new test file is often untracked, and no `git diff` shows it. `git status --porcelain --untracked-files=all -- . ':(exclude).notes'` lists the untracked files, and one that the fix did not add, such as a local note, stays out. Its one job is to name any of these:

- an input that behaved correctly before this diff and behaves wrongly after it
- an input that the rule covers and the diff does not
- a test row that passes without the fix

It runs once per fix commit. Fix what it names, add each input it names to the table, and then commit. It does not replace the correctness review, which still reads the commit.

## The checkpoint

The runner sets `next_action` to `checkpoint` once per pass, before any fix, at the first of these:

- The third review confirms a finding, so two fix commits exist.
- A review confirms a `regression` in a mechanism that already had a confirmed `regression` in an earlier review.
- A confirmed finding is marked `--reverses-fix`.

In a trial, the runner also sets `next_action` to `checkpoint` after the first review of a `go` pass that confirms 7 or more findings. Dismissed and deferred findings do not count. This early checkpoint has these rules:

- It never converges, because one review shows no trend, so it always asks a second model for the options below. No fix of this pass exists yet, so pick the strongest model other than this session's. **Remove** then drops the part of the PR's change that a mechanism comes from, and **Continue** states the rule that the first fix must follow.
- It does not use up the pass's own checkpoint, which a later review still triggers as the list above says. A finding that a later review confirms in a mechanism that the early redesign or removal covered does not stop the pass, but an early `stop` does. `.loop.early_checkpoint` and `.loop.checkpoint` hold the two decisions.
- When the first review already triggers the pass's checkpoint, that one runs in place of the early one, and it is not a use of the trial.
- The trial ends once five pull requests have a record of the early checkpoint. A later pass of one of those five can still run it. The runner decides whether the checkpoint is due, and writes its record, when the seventh finding is confirmed. A later change to the trial does not change that. When the record cannot be written, the runner prints a warning and the pass gets no early checkpoint.

The runner writes each use to `~/.local/state/early-checkpoint-trial/<run id of the first review>.json`, or to the directory that `EARLY_CHECKPOINT_TRIAL_DIR` names. The record holds the pull request, both decisions, and the findings confirmed and still unverified in each review, and once the early checkpoint has a decision, the runner updates it with every later verdict and review of the pass. It survives the removal of the worktree.

`status` prints the pass's confirmed findings grouped by mechanism under `.loop.mechanisms`, with the reviews each group spans and how many of its findings this pass's fixes caused. It prints the confirmed count and top severity per review, and the lines each fix commit changed, under `.loop.trend`, and its own answer to the converging test under `.loop.converging`.

`.loop.converging` applies the converging test, and `.loop.converging.reasons` names each condition that failed. The fixes are converging when three things hold:

- The confirmed findings fell in every review, or the top severity fell and the count did not rise.
- Each mechanism has findings that this pass's fixes caused in at most one review.
- Each finding still confirmed is `low` or `medium`.

A pass with one review shows no trend, so it is not converging.

When `.loop.converging.converging` is true, record the decision and go on to fix:

```bash
python3 scripts/correctness-review.py checkpoint --namespace <namespace> --decision continue \
  --reason "The fixes converge" --decided-by runner
```

Otherwise the approach is in question. Do not write another special case. Dispatch one fresh agent that cannot edit, on the strongest model that did not write this pass's fixes: Fable when Opus fixed, and Opus when Fable fixed. In Codex, ask the reviewer CLI. Give it the `status` output, the path of the fix log (`.notes/<namespace>-correctness-review-fix-log.json`), `.notes/go-state.md` and `.notes/review-skipped.md` when they exist, and for `address-pr-reviews` the review comment that started each failing mechanism. For each failing mechanism it returns three options and recommends one:

- **Redesign**: a design that makes the group's inputs impossible or handles them with one rule, even one that touches code outside this PR. Examples: compare hosts in Unicode space instead of restoring a wildcard by text search; derive a predicate from the worker's own state function instead of repeating its states; an allowlist in place of a list of bad error texts.
- **Remove**: drop this pass's fix for the review comment or the change that started the group, restore the base branch's behavior, and defer the ask with a reason and a follow-up. This is right when the comment asked for more than the PR set out to do.
- **Continue**: the reason the next fix will not repeat the pattern, stated as the rule that the earlier fixes lacked.

For each option it names the files, whether any are outside the PR's diff, the size in changed lines, and the earlier findings the option removes by construction. It says what would change its recommendation.

Take the recommendation without asking when it is **Continue**, or when it changes only files the PR already changes, keeps every behavior the PR title and body promise, and keeps every fix a human reviewer asked for. A redesign must also be about 150 changed lines or fewer, and a removal has no size limit. Otherwise the user decides. The calling skill says how to ask, and what to do when nobody can answer. Record the decision before any commit follows the review, with each mechanism that a redesign or a removal covers. Each `--mechanism` is the name of a group in `.loop.mechanisms`, written the same way, and the runner refuses any other name. The runner also refuses a redesign or a removal once a commit follows the review, because that commit cannot hold a design that was chosen after it:

```bash
python3 scripts/correctness-review.py checkpoint --namespace <namespace> --decision continue|redesign|remove|stop \
  --reason "<the recommendation and why>" --mechanism "<mechanism>" --decided-by "<the user, or the agent's model>"
```

`stop` ends the pass with the findings unresolved, as when the user chooses to stop or an unattended run cannot ask.

A redesign or a removal is one fix commit, and it follows every rule above. The whole table runs against it. The next review reads it with every earlier review and every rule in its prompt, and with the checkpoint's decision, mechanisms, and reason as recorded, so write in the checkpoint's `--reason` each earlier rule that the decision changes or drops. The checkpoint runs once in a pass, besides the trial's early one. When a review after its redesign or removal still confirms a finding in a mechanism it covered, the runner says `stop`, and the finding is unresolved.
