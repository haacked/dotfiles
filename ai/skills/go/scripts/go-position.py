#!/usr/bin/env python3
"""Compute where a /go run resumes, from .notes/go-state.md, git, both review runners, and GitHub.

The script is read-only. It reads the header's merge-pr, skip-ci,
skip-reviewhog, and max-fix-rounds fields, which Determine position writes before it runs. It prints one JSON object and exits 0 when it computed a
position, 1 when an input could not be read, and 2 on a usage error:

  next      the heading of the step to resume at, "Final status", "stop" when the
            PR is closed or merged, or null when the state file is missing or
            names another branch
  substep   where to enter a step that stopped partway, or null for its start
  reason    why
  actions   writes to make before entering the step
  handback  judgments the script leaves to the caller
  step_file the file that holds the next step's instructions, or null when next names no step
  steps     one row per step for the position report: done, stale, missing, or
            next, with the recorded value and why

A rebase in progress is an error, because HEAD is detached until it ends and no
state file then matches the branch.

The rules apply in this order. The first one that matches decides.

 1. Completion: ci-started, veria (skipped, or at HEAD with any outcome), ci
    (unless skip-ci), test-plan (any outcome but not-run), stamphog (skipped, or at
    HEAD without ci-pending), and report are at HEAD, merge passes the Merge row
    under merge-pr, and the tree is clean.
 2. run-review.py reports a running review: wait for it.
 3. active-stage is final-simplify and HEAD is the reviews-addressed commit or one
    "Simplify review fixes" commit on top of it: a dirty tree resumes at the commit,
    a clean tree on the simplify commit at the bookkeeping, and a clean tree at
    reviews-addressed at the start.
 4. active-stage is correctness-review or correctness-fix-review: a running review
    waits; in the fix review, a runner whose run_id equals correctness-run still
    reports the last finished review, so the step starts over, as it does when a
    fresh result's fixes_run is not correctness-run, unless it has none and the tree
    is dirty; a reviewed result
    that is not stale resumes at verify and fix, and in the fix review with
    correctness-fix-rounds at the cap or above, it hands back the cap; a clean
    tree whose HEAD is the step's commit with the runner's input_sha as its parent
    resumes at the bookkeeping in Correctness review, at the next round in the fix
    review below the cap when the result's fixes_run is correctness-run, and starts the fix review over at the cap, because go
    commits no fix there; a failed or interrupted run needs inspection; anything else
    starts the step over. A missing correctness-fix-rounds counts as 1, and a value
    that is not a count counts as the cap, so an unreadable count never allows a fix.
    The cap is the header's max-fix-rounds: 5 when it is missing, and 1 when it is not
    a whole number of 1 or more.
 5. active-stage is wait-for-ci, next-action is watch-ci, the tree is clean, and
    ci-started is a strict ancestor of HEAD: run Wait for CI's Repairs move HEAD
    bookkeeping, then this script again.
 6. active-stage is veria-review and next-action is address-veria: a dirty tree
    resumes at the commit, and a clean tree whose ci-started is a strict ancestor of
    HEAD at the bookkeeping. Neither pushes nor invokes wait-for-pr-reviews. Each
    hands back a check that the edits and the commits past ci-started came from
    the step's address pass. Each also hands back that the bookkeeping records no
    veria entry and leaves the correctness entries where they are. Correctness
    review then reads the fixes, CI pushes them, and Veria review runs once at
    that head.
 7. active-stage is sync-branch, sync-branch is not recorded, and HEAD's history no
    longer holds the header's sync-from commit: the step stopped after it rewrote
    the branch, so finish or undo the rewrite. When HEAD still descends from
    sync-from, nothing was rewritten and the table decides.
 8. review-code is not at HEAD, and either active-stage is review-code with a
    review next-action or the runner holds a reviewed result that is not stale:
    matching validation evidence resumes at the commit, a reviewed result that is
    not stale at validation, a run-review next-action whose reviewed result is from
    an earlier commit starts the step over, a clean tree whose HEAD is the
    "Address review findings" commit with review-validated-sha as its parent
    resumes at the bookkeeping, and a stale, failed, or interrupted result needs
    inspection.
 9. Otherwise the position table: the first step in pipeline order that is missing
    or stale.

   Step (state key)                       Done when
   Plan (plan)                            plan recorded and not pending, or implement recorded
   Implement (implement)                  entry present
   Quality passes (simplify-commit)       entry present and the tree is clean, or the dirty
                                          tree is a reviewed review run's saved fixes
   Open the PR (pr)                       the recorded PR is open; with none recorded the
                                          row reads missing and Open the PR looks it up
                                          with git-pr-base.sh; a closed or merged PR stops
                                          the run
   Request ReviewHog (reviewhog-requested) skipped, at HEAD, or (without skip-reviewhog) a
                                          ReviewHog round in flight
   Review (review-code)                   at HEAD
   Address reviews (reviews-addressed)    at HEAD
   Final simplify (final-simplify)        at HEAD
   Correctness review (correctness-review) at HEAD
   Correctness fix review (correctness-fix-review) at HEAD
   Sync branch (sync-branch)              entry present, or ci-started present, because the PR
                                          was then already marked ready
   CI (ci-started)                        at HEAD
   Veria review (veria)                   skipped, or at HEAD with any outcome
   Test plan (test-plan)                  at HEAD with any outcome but not-run
   Request stamphog (stamphog)            skipped, or at HEAD with any suffix
   Report (report)                        at HEAD
   Wait for CI (ci)                       skip-ci, or at HEAD while stamphog does not end in ci-pending
   Merge (merge)                          merge-pr off; merged at HEAD; or enqueued at HEAD and
                                          the PR merged, sits in GitHub's merge queue, or
                                          ci-queue-status.sh reports landed, testing, or blocked
                                          with blocked_reason waiting

--after <step> skips the rules above and returns the first step after <step> that
the table finds missing or stale, or "Final status" when none is.

A recorded sha counts as at HEAD only when it resolves to HEAD's commit, so a sha
that a rebase removed is stale. GitHub is read only when a rule needs it, and a
failed read exits 1 rather than count as "no PR" or "no round in flight".
"""

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

SCRIPTS_DIR = Path(__file__).resolve().parent
# python3 -I leaves the script's own directory off sys.path.
sys.path.insert(0, str(SCRIPTS_DIR))
from review_runner import DEFAULT_MAX_FIX_ROUNDS, PATHSPEC, current_branch, git  # noqa: E402

SKILLS_DIR = SCRIPTS_DIR.parents[1]
CHECK_PENDING_REVIEWS = SKILLS_DIR / "wait-for-pr-reviews" / "scripts" / "check-pending-reviews.sh"
CI_QUEUE_STATUS = SKILLS_DIR / "ci-monitor" / "scripts" / "ci-queue-status.sh"

STEPS = [
    ("Plan", "plan"),
    ("Implement", "implement"),
    ("Quality passes", "simplify-commit"),
    ("Open the PR", "pr"),
    ("Request ReviewHog", "reviewhog-requested"),
    ("Review", "review-code"),
    ("Address reviews", "reviews-addressed"),
    ("Final simplify", "final-simplify"),
    ("Correctness review", "correctness-review"),
    ("Correctness fix review", "correctness-fix-review"),
    ("Sync branch", "sync-branch"),
    ("CI", "ci-started"),
    ("Veria review", "veria"),
    ("Test plan", "test-plan"),
    ("Request stamphog", "stamphog"),
    ("Report", "report"),
    ("Wait for CI", "ci"),
    ("Merge", "merge"),
]
STEP_FILES_DIR = SCRIPTS_DIR.parent / "references" / "steps"


def slug(heading):
    return re.sub(r"[^a-z0-9]+", "-", heading.lower())


def step_file(heading):
    if heading is None or heading == "stop":
        return None
    return str(STEP_FILES_DIR / f"{slug(heading)}.md")


SLUGS = [slug(heading) for heading, _ in STEPS]
HEADINGS = {key: heading for heading, key in STEPS}
STEP_INDEX = {heading: index for index, (heading, _) in enumerate(STEPS)}
AFTER_REPORT = {"Wait for CI", "Merge", "Final status"}
# The resume rules that read whether ci-started is an ancestor of HEAD, keyed by active-stage, with the next-action each needs.
ANCESTRY_STAGES = {"wait-for-ci": "watch-ci", "veria-review": "address-veria"}
REVIEW_NEXT_ACTIONS = {"run-review", "validate-review-fixes", "commit-review-fixes"}
CORRECTNESS_COMMITS = {
    "correctness-review": "Address correctness review findings",
    "correctness-fix-review": "Address findings in correctness fixes",
}
SIMPLIFY_COMMIT = "Simplify review fixes"
REVIEW_COMMIT = "Address review findings"
QUEUED_STATES = {"landed", "testing"}
TEST_PLAN_OUTCOMES = {"skipped", "manual", "passed", "failed", "not-run"}
MERGE_STATE_QUERY = "query($owner: String!, $name: String!, $number: Int!) { repository(owner: $owner, name: $name) { pullRequest(number: $number) { state isInMergeQueue } } }"


def resumes_ancestry_stage(header):
    stage = header.get("active-stage")
    return stage in ANCESTRY_STAGES and header.get("next-action") == ANCESTRY_STAGES[stage]


class InputError(Exception):
    pass


def parse_state(text):
    """Reads the header fields and step entries above the first "## " section.

    An older state file records ci without ci-started. Its ci sha stands in for
    ci-started, and migrated tells the caller to record it.
    """
    header, entries = {}, {}
    for line in text.splitlines():
        if line.startswith("## "):
            break
        if line.startswith("# ") or not line.strip():
            continue
        target = header
        if line.startswith("- "):
            target, line = entries, line[2:]
        key, separator, value = line.partition(":")
        if separator:
            target[key.strip()] = value.strip()
    migrated = "ci" in entries and "ci-started" not in entries
    if migrated:
        entries["ci-started"] = entries["ci"]
    return {"header": header, "entries": entries, "migrated": migrated}


def sha_token(value):
    return (value or "").split(" ", 1)[0]


def suffix(value):
    # The model sometimes writes a note after the outcome word, such as "merged (by the user)".
    parts = (value or "").split()
    return parts[1] if len(parts) > 1 else ""


class Position:
    def __init__(self, facts, github):
        self.facts = facts
        self.github = github
        state = facts["state"]
        self.header = dict(state["header"]) if state else {}
        self.merge_pr = self.header.get("merge-pr") == "true"
        # Parse arguments ignores skip-ci without merge-pr.
        self.skip_ci = self.merge_pr and self.header.get("skip-ci") == "true"
        self.entries = dict(state["entries"]) if state else {}
        self.actions = []
        self.handback = []
        self.decided_rows = {}
        if state and state.get("migrated"):
            self.actions.append(f"record - ci-started: {self.entries['ci']}, because this older state file records ci without it")

    def resolves_to_head(self, value):
        token = sha_token(value)
        return bool(token) and self.facts["resolved"].get(token) == self.facts["head"]

    def at_head(self, key):
        return key in self.entries and self.resolves_to_head(self.entries[key])

    def head_short(self):
        return self.facts["head"][:7]

    def by_head(self, key):
        """Returns (state, why) for a row that is done when its sha equals HEAD."""
        if key not in self.entries:
            return "missing", "not recorded"
        if self.at_head(key):
            return "done", ""
        if self.facts["resolved"].get(sha_token(self.entries[key])) is None:
            return "stale", f"{sha_token(self.entries[key])} no longer resolves to a commit"
        return "stale", f"HEAD moved to {self.head_short()}"

    def remote_row(self, index):
        """Evaluates one table row with GitHub reads, once per run."""
        if index not in self.decided_rows:
            self.decided_rows[index] = self.row(index, remote=True)
        return self.decided_rows[index]

    def row(self, index, remote, tree_owned=False):
        """Evaluates one table row. remote=False reports without reading GitHub.

        tree_owned means a step that stopped partway holds the uncommitted edits.
        """
        key = STEPS[index][1]
        value = self.entries.get(key)
        if key == "plan":
            plan = self.header.get("plan", "")
            if (plan and plan != "pending") or self.entries.get("implement"):
                return "done", ""
            return "missing", "no plan recorded"
        if key == "implement":
            return ("done", "") if value else ("missing", "not recorded")
        if key == "sync-branch":
            # The step runs once, so commits that later steps add do not make it stale.
            return ("done", "") if value or "ci-started" in self.entries else ("missing", "not recorded")
        if key == "simplify-commit":
            if not value:
                return "missing", "not recorded"
            if self.facts["dirty"] and not self.review_fixes_in_tree() and not tree_owned:
                return "stale", "the tree is dirty"
            return "done", ""
        if key == "pr":
            # Open the PR looks an unrecorded PR up with git-pr-base.sh. It
            # stops when the helper found the PR only through the upstream
            # branch.
            if not value:
                return "missing", "not recorded"
            if not remote:
                return "done", ""
            pr = self.github.pr(value)
            if pr["state"] != "OPEN":
                return "stop", f"PR #{pr['number']} is {pr['state'].lower()}; this branch is finished"
            return "done", ""
        if key == "reviewhog-requested":
            state, why = self.by_head(key)
            if value == "skipped" or state == "done":
                return "done", ""
            if remote and self.header.get("skip-reviewhog") != "true" and self.github.reviewhog_in_flight(self.entries.get("pr")):
                return "done", "a ReviewHog round is in flight"
            return state, why
        if key == "test-plan":
            state, why = self.by_head(key)
            if state == "done" and suffix(value) == "not-run":
                return "stale", "the test plan did not run"
            if state == "done" and suffix(value) not in TEST_PLAN_OUTCOMES:
                return "stale", f"the entry records no outcome the step defines: {value}"
            return state, why
        if key in ("stamphog", "veria"):
            if value == "skipped":
                return "done", ""
            return self.by_head(key)
        if key == "ci":
            if self.skip_ci:
                return "done", "skip-ci"
            state, why = self.by_head(key)
            if state == "done" and suffix(self.entries.get("stamphog")) == "ci-pending":
                return "stale", "stamphog ends in ci-pending"
            return state, why
        if key == "merge":
            return self.merge_row(remote)
        return self.by_head(key)

    def merge_row(self, remote):
        if not self.merge_pr:
            return "done", "merge-pr is off"
        state, why = self.by_head("merge")
        if state != "done":
            return state, why
        outcome = suffix(self.entries["merge"])
        if outcome == "merged":
            return "done", ""
        if outcome != "enqueued":
            return "stale", f"the merge was {outcome or 'not recorded'}; an approval may have arrived since"
        if not remote:
            return "unchecked", "enqueued, and the queue was not read"
        if self.github.merged_or_queued(self.entries.get("pr")):
            return "done", "merged or still queued"
        return "stale", "the PR left the merge queue without merging"

    def review_fixes_in_tree(self):
        # A new cycle can find the earlier task's review still fresh. Review cannot have run in this cycle before Quality passes, and its result must be for this PR.
        review = self.facts["review"]
        pr = self.entries.get("pr")
        ours = bool(pr) and (review.get("pr_url") or "").rstrip("/").endswith(f"/pull/{pr}")
        return bool(self.entries.get("simplify-commit")) and ours and fresh(review)

    def table(self, start=0):
        """Returns (index of the first row that is not done, its state, why), or None."""
        for index in range(start, len(STEPS)):
            state, why = self.remote_row(index)
            if state != "done":
                return index, state, why
        return None

    def checklist(self, resume_index, tree_owned):
        """Renders the position report: ✓ done with its value, → the resume point, · the rest."""
        if self.facts["state"] is None:
            return []
        lines = []
        for index, (heading, key) in enumerate(STEPS):
            if index == resume_index:
                lines.append(f"→ {heading}")
                continue
            state, why = self.decided_rows.get(index) or self.row(index, remote=False, tree_owned=tree_owned)
            value = self.header.get("plan") if key == "plan" else self.entries.get(key)
            if state == "done":
                lines.append(f"✓ {heading}" + (f": {value}" if value else "") + (f" ({why})" if why else ""))
            else:
                lines.append(f"· {heading} ({state}: {why})")
        return lines

    def result(self, next_step, substep, reason):
        if next_step in AFTER_REPORT and self.at_head("report"):
            self.handback.append("report is recorded at HEAD: run Report again if open items were added since it ran")
        return {
            "next": next_step,
            "substep": substep,
            "step_file": step_file(next_step),
            "reason": reason,
            "actions": self.actions,
            "handback": self.handback,
            "steps": self.checklist(STEP_INDEX.get(next_step), tree_owned=substep is not None),
        }

    def complete(self):
        """Checks the rows from CI on, plus a stamphog verdict that is not ci-pending even under skip-ci."""
        if self.facts["dirty"] or suffix(self.entries.get("stamphog")) == "ci-pending":
            return False
        return all(self.remote_row(index)[0] == "done" for index in range(STEP_INDEX["CI"], len(STEPS)))

    def final_status(self, reason):
        stamphog = self.entries.get("stamphog")
        if suffix(stamphog) == "codeowners":
            self.actions.append("run only the code-owners.py command from the Code-owner check section of references/stamphog.md, record nothing, and do not follow that section's routing; when it exits nonzero, report its error next to the saved outcome and say that the pending owners could not be refreshed; read reviewDecision once, and report the code owners' review in place of the saved outcome when it differs")
        elif stamphog and stamphog != "skipped":
            self.actions.append("read the newest stamphog[bot] review at HEAD once, and report it in place of the saved outcome when it differs")
        return self.result("Final status", None, reason)

    def decide(self, after=None):
        if self.facts["state"] is None:
            self.handback.append("no state file records this branch: infer one as Resuming without a state file describes, then run this script again")
            return self.result(None, None, "no state file for this branch")
        if after is not None:
            found = self.table(SLUGS.index(after) + 1)
            return self.found(found)
        if self.complete():
            return self.final_status(f"every step is recorded at HEAD {self.head_short()}")
        decided = (
            self.running_review()
            or self.final_simplify()
            or self.correctness()
            or self.ci_repairs()
            or self.veria_step()
            or self.sync_branch()
            or self.review_substep()
        )
        if decided:
            return decided
        return self.found(self.table())

    def found(self, found):
        if found is None:
            return self.final_status("no later step is missing or stale")
        index, state, why = found
        if state == "stop":
            return self.result("stop", None, why)
        return self.result(STEPS[index][0], None, f"{STEPS[index][1]} is {state}: {why}")

    def on_commit(self, subject, parent):
        """HEAD is the step's commit: its subject matches and its only parent is the sha the step started from."""
        return bool(parent) and self.facts["head_subject"] == subject and self.facts["head_parents"] == [parent]

    def running_review(self):
        if self.facts["review"].get("phase") == "running":
            return self.result("Review", "wait", "run-review.py reports a running review; wait for it before editing or launching another review")
        return None

    def final_simplify(self):
        if self.header.get("active-stage") != "final-simplify":
            return None
        addressed = self.facts["resolved"].get(sha_token(self.entries.get("reviews-addressed")))
        head = self.facts["head"]
        on_simplify_commit = self.on_commit(SIMPLIFY_COMMIT, addressed)
        if addressed is None or not (head == addressed or on_simplify_commit):
            return None
        if self.facts["dirty"]:
            return self.result("Final simplify", "commit", "the dirty tree holds Final simplify's uncommitted fixes: run comment cleanup, the tests, and the commit, then the bookkeeping")
        if on_simplify_commit:
            return self.result("Final simplify", "bookkeeping", "the Simplify review fixes commit landed but the bookkeeping did not; do not run simplify again")
        return self.result("Final simplify", None, "Final simplify stopped before it changed anything")

    def correctness(self):
        stage = self.header.get("active-stage")
        if stage not in CORRECTNESS_COMMITS:
            return None
        heading = HEADINGS[stage]
        review = self.facts["correctness"]
        phase = review.get("phase")
        if phase == "running":
            return self.result(heading, "wait", "correctness-review.py reports a running review; wait for it")
        run_id = review.get("run_id")
        fix_review = stage == "correctness-fix-review"
        if fix_review and run_id and run_id == self.header.get("correctness-run"):
            return self.result(heading, None, "the runner still holds the last finished review, so this round's review never launched")
        cap = self.fix_cap()
        rounds = self.fix_rounds(cap)
        answers = review.get("fixes_run") == self.header.get("correctness-run")
        # The runner on main saved no fixes_run. Its fix review resumes only to finish edits already in the tree.
        older_partial = review.get("fixes_run") is None and self.facts["dirty"]
        if fix_review and fresh(review) and not (answers or older_partial):
            return self.result(heading, None, "the runner's review does not answer the last finished review's findings, so this round's review never launched")
        if fresh(review):
            if stage == "correctness-review" and self.header.get("correctness-run") != run_id:
                self.actions.append(f"record correctness-run: {run_id}")
            if fix_review and rounds >= cap:
                self.handback.append(f"correctness-fix-rounds is {rounds}, the cap of {cap} or above: when this run has a confirmed line, record each one as unresolved, fix nothing, and stop as Stop at the cap describes; otherwise continue as step 6 of Correctness fix review says")
            return self.result(heading, "verify-and-fix", "the review finished and is not stale; ## Correctness findings says which findings already have a verdict")
        if phase == "reviewed" and not self.facts["dirty"] and self.on_commit(CORRECTNESS_COMMITS[stage], review.get("input_sha")):
            if not fix_review or (rounds < cap and answers):
                self.actions.append("run ~/.dotfiles/ai/bin/log-step-done.sh correctness-review")
            if not fix_review:
                return self.result(heading, "bookkeeping", f"the {CORRECTNESS_COMMITS[stage]} commit landed but the bookkeeping did not")
            if not answers:
                return self.result(heading, None, "the commit landed on a review that does not answer the last finished review's findings, so the round starts over from the same base")
            if rounds < cap:
                self.actions.append(f"record correctness-run: {run_id} and correctness-fix-rounds: {rounds + 1} in one write")
                return self.result(heading, "next-round", f"the {CORRECTNESS_COMMITS[stage]} commit landed but the round was not recorded")
            # At the cap the step commits nothing, so this commit is the user's.
            return self.result(heading, None, f"correctness-fix-rounds is at the cap of {cap}, so the commit on the last reviewed head is the user's: the round starts over from the same base")
        if phase in {"failed", "interrupted"}:
            return self.result(heading, "inspect-failure", f"the review is {phase}{diagnostics(review)}: inspect its error, its error_log, and any partial fixes")
        return self.result(heading, None, "the step stopped before its review launched")

    def fix_cap(self):
        """The header's max-fix-rounds: the default when the header has none, and 1 when the value is not a whole number of 1 or more."""
        value = self.header.get("max-fix-rounds")
        if value is None:
            return DEFAULT_MAX_FIX_ROUNDS
        if not re.fullmatch(r"[1-9][0-9]*", value):
            return 1
        # int() refuses a digit string past its conversion limit.
        return int(value) if len(value) <= 9 else 10**9

    def fix_rounds(self, cap):
        """The header's correctness-fix-rounds: 1 when a state file from before the entry existed has none, and the cap when the value is not a count."""
        value = self.header.get("correctness-fix-rounds")
        if value is None:
            return 1
        return int(value) if re.fullmatch(r"[0-9]{1,9}", value) else cap

    def moved_past_ci_started(self):
        return "ci-started" in self.entries and not self.at_head("ci-started") and self.facts["ci_started_is_ancestor"]

    def resuming(self, stage):
        return self.header.get("active-stage") == stage and resumes_ancestry_stage(self.header)

    def ci_repairs(self):
        if not (self.resuming("wait-for-ci") and not self.facts["dirty"] and self.moved_past_ci_started()):
            return None
        self.actions.append("run this script again after the bookkeeping")
        return self.result("Wait for CI", "repairs-bookkeeping", "HEAD moved past ci-started while Wait for CI watched CI, so the route may have committed a repair")

    def veria_step(self):
        if not self.resuming("veria-review") or not (self.facts["dirty"] or self.moved_past_ci_started()):
            return None
        if "ci-started" in self.entries and not self.at_head("ci-started"):
            self.handback.append("before the bookkeeping, verify that every commit in ci-started..HEAD came from the Veria review step's address pass; when any did not, remove next-action and move nothing, so the position table sends HEAD back through review")
        self.handback.append("in the step's bookkeeping, record no veria entry and leave correctness-review and correctness-fix-review where they are, because the step stopped before address-pr-reviews finished; the position table then sends the run to Correctness review, and Veria review runs after CI pushes")
        if self.facts["dirty"]:
            self.handback.append("verify that the uncommitted edits came from the Veria review step's address pass; when any did not, remove next-action and record nothing, so the position table sends HEAD back through review")
            return self.result("Veria review", "commit", "the dirty tree holds the Veria review step's uncommitted fixes: commit them without pushing, then the bookkeeping")
        return self.result("Veria review", "bookkeeping", "HEAD moved past ci-started while the Veria review step ran, so the step stopped after a fix commit and before its bookkeeping")

    def sync_branch(self):
        if self.header.get("active-stage") != "sync-branch" or self.entries.get("sync-branch") or not self.facts["sync_rewrote"]:
            return None
        return self.result("Sync branch", "finish-or-undo", "the step stopped after it rewrote the branch and before its bookkeeping")

    def review_substep(self):
        if self.at_head("review-code"):
            return None
        review = self.facts["review"]
        reviewed = review.get("phase") == "reviewed"
        action = self.header.get("next-action")
        in_review = self.header.get("active-stage") == "review-code" and action in REVIEW_NEXT_ACTIONS
        if not (in_review or self.review_fixes_in_tree()):
            return None
        evidence = {
            "review-run": review.get("run_id"),
            "review-validated-sha": review.get("current_sha"),
            "review-validated-branch": review.get("current_branch"),
            "review-validated-fingerprint": review.get("current_fingerprint"),
        }
        if (
            reviewed
            and review.get("artifact_valid") is True
            and all(value and self.header.get(key) == value for key, value in evidence.items())
        ):
            return self.result("Review", "commit-review-fixes", "the saved validation evidence matches the runner and the tree")
        if fresh(review):
            return self.result("Review", "validate-review-fixes", "the review finished and is not stale")
        # run-review.py refuses some launches before it saves running. The earlier pass's result, or another branch's, then stays in place.
        other_branch = review.get("branch") != self.facts["branch"] and not self.facts["dirty"]
        earlier_pass = review.get("run_id") == self.header.get("review-run") and review.get("input_sha") != self.facts["head"]
        if action == "run-review" and reviewed and (other_branch or earlier_pass):
            return None
        if (
            action == "commit-review-fixes"
            and not self.facts["dirty"]
            and review.get("run_id") == self.header.get("review-run")
            and self.on_commit(REVIEW_COMMIT, self.header.get("review-validated-sha"))
        ):
            self.handback.append("verify that HEAD holds exactly the saved review fixes and that the saved test evidence still applies; rerun the review when that cannot be established")
            return self.result("Review", "bookkeeping", f"the {REVIEW_COMMIT} commit landed but review-code was not recorded")
        if (reviewed and review.get("stale")) or review.get("phase") in {"failed", "interrupted"}:
            state = "stale" if reviewed else review["phase"]
            return self.result("Review", "inspect-failure", f"the review result is {state}{diagnostics(review)}: inspect its diagnostics and partial edits, preserve them, and leave Review incomplete until the failure is resolved")
        return None


def diagnostics(status):
    details = [f"{name}: {status[name]}" for name in ("error", "error_log") if status.get(name)]
    return f" ({'; '.join(details)})" if details else ""


def fresh(status):
    """A runner status whose finished review still describes the checkout."""
    return status.get("phase") == "reviewed" and status.get("stale") is False


class GitHub:
    def __init__(self, root):
        self.root = root
        self._pr = None

    def run(self, command, what):
        result = subprocess.run(command, cwd=self.root, capture_output=True, text=True)
        if result.returncode != 0:
            raise InputError(f"could not read {what}: {(result.stderr or result.stdout).strip()}")
        try:
            if not result.stdout.strip():
                raise InputError(f"could not read {what}: the command printed nothing")
            return json.loads(result.stdout)
        except ValueError as error:
            raise InputError(f"could not parse {what}: {error}") from error

    def pr(self, number):
        if not number:
            return None
        if self._pr is None:
            self._pr = self.run(["gh", "pr", "view", number, "--json", "number,state,url"], f"PR #{number}")
        return self._pr

    def repo(self, number):
        pr = self.pr(number)
        if pr is None:
            raise InputError("no PR to read")
        match = re.match(r"^https://[^/]+/([^/]+/[^/]+)/pull/\d+$", pr.get("url", ""))
        if not match:
            raise InputError(f"could not read the repository from the PR URL {pr.get('url')!r}")
        return match.group(1), str(pr["number"])

    def reviewhog_in_flight(self, number):
        repo, number = self.repo(number)
        pending = self.run(["bash", str(CHECK_PENDING_REVIEWS), repo, number], "pending reviews")
        return any(item.get("reviewer") == "reviewhog" for item in (pending or {}).get("pending", []))

    def merged_or_queued(self, number):
        repo, number = self.repo(number)
        owner, name = repo.split("/")
        data = self.run(
            ["gh", "api", "graphql", "-f", f"query={MERGE_STATE_QUERY}", "-f", f"owner={owner}", "-f", f"name={name}", "-F", f"number={number}"],
            "the PR's merge state",
        )
        pr = data
        for key in ("data", "repository", "pullRequest"):
            pr = pr.get(key) if isinstance(pr, dict) else None
        if not isinstance(pr, dict):
            raise InputError("could not read the PR's merge state: GraphQL returned no pull request")
        if pr["state"] == "MERGED" or pr["isInMergeQueue"]:
            return True
        queue = self.run(["bash", str(CI_QUEUE_STATUS), number, repo], "the merge queue")
        # ci-queue-status.sh reports some failures as {"error": ...} with exit 0.
        if not isinstance(queue, dict) or "error" in queue or not queue.get("state"):
            detail = queue.get("error", "no state") if isinstance(queue, dict) else f"unexpected reply {queue!r}"
            raise InputError(f"could not read the merge queue: {detail}")
        return queue.get("state") in QUEUED_STATES or (queue.get("state") == "blocked" and queue.get("blocked_reason") == "waiting")


def resolve(root, tokens):
    """Maps each sha prefix to its full commit, or None when it names no single commit."""
    tokens = sorted(tokens)
    if not tokens:
        return {}
    output = subprocess.run(
        ["git", "-C", str(root), "cat-file", "--batch-check=%(objectname)"],
        input="".join(f"{token}^{{commit}}\n" for token in tokens),
        capture_output=True,
        text=True,
        check=True,
    ).stdout.splitlines()
    return {token: line if re.fullmatch(r"[0-9a-f]{40,64}", line) else None for token, line in zip(tokens, output)}


def runner_status(root, script):
    return subprocess.Popen([sys.executable, str(SCRIPTS_DIR / script), "status"], cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def read_status(process, script):
    stdout, stderr = process.communicate()
    if process.returncode != 0:
        raise InputError(f"{script} status failed: {stderr.strip()}")
    return json.loads(stdout)


def is_ancestor(root, ancestor, head, name):
    result = subprocess.run(["git", "-C", str(root), "merge-base", "--is-ancestor", ancestor, head], capture_output=True, text=True)
    if result.returncode not in (0, 1):
        raise InputError(f"could not tell whether {name} is an ancestor of HEAD: {result.stderr.strip()}")
    return result.returncode == 0


def rebase_in_progress(root):
    git_dir = Path(git(root, "rev-parse", "--absolute-git-dir").decode().strip())
    return any((git_dir / name).exists() for name in ("rebase-merge", "rebase-apply"))


def gather(root, after=None):
    state_path = root / ".notes" / "go-state.md"
    state = parse_state(state_path.read_text()) if state_path.exists() else None
    branch = current_branch(root)
    if state and not branch and rebase_in_progress(root):
        raise InputError("a rebase is in progress: finish it or run `git rebase --abort`, then run this script again")
    if state and state["header"].get("branch") != branch:
        state = None
    stage = state["header"].get("active-stage") if state else None
    processes = {}
    if state:
        processes["review"] = ("run-review.py", runner_status(root, "run-review.py"))
        # Only the correctness rule reads this status, and --after skips that rule.
        if after is None and stage in CORRECTNESS_COMMITS:
            processes["correctness"] = ("correctness-review.py", runner_status(root, "correctness-review.py"))
    head, parents, subject = git(root, "log", "-1", "--no-show-signature", "--format=%H%x00%P%x00%s", "HEAD").decode().rstrip("\n").split("\0", 2)
    status = git(root, "status", "--porcelain=v1", "-z", "--untracked-files=all", *PATHSPEC)
    facts = {"state": state, "branch": branch, "head": head, "dirty": bool(status), "resolved": {}, "ci_started_is_ancestor": False, "sync_rewrote": False}
    if state is None:
        return facts
    entries = state["entries"]
    facts["head_parents"] = parents.split()
    facts["head_subject"] = subject
    facts["resolved"] = resolve(root, {sha_token(value) for value in entries.values() if re.fullmatch(r"[0-9a-f]{4,40}", sha_token(value))})
    ci_started = facts["resolved"].get(sha_token(entries.get("ci-started")))
    if after is None and resumes_ancestry_stage(state["header"]) and ci_started:
        facts["ci_started_is_ancestor"] = is_ancestor(root, ci_started, head, "ci-started")
    if after is None and stage == "sync-branch":
        token = sha_token(state["header"].get("sync-from"))
        before = resolve(root, {token})[token] if re.fullmatch(r"[0-9a-f]{4,64}", token) else None
        facts["sync_rewrote"] = bool(before) and not is_ancestor(root, before, head, "sync-from")
    facts["correctness"] = {"phase": "pending"}
    for name, (script, process) in processes.items():
        facts[name] = read_status(process, script)
    return facts


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--after", choices=SLUGS, help="return the first step after this one that is missing or stale")
    args = parser.parse_args(argv)
    try:
        root = Path(git(Path.cwd(), "rev-parse", "--show-toplevel").decode().strip()).resolve()
        facts = gather(root, args.after)
        position = Position(facts, GitHub(root))
        print(json.dumps(position.decide(after=args.after), indent=2))
        return 0
    except (InputError, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(json.dumps({"error": str(error)}))
        return 1


if __name__ == "__main__":
    sys.exit(main())
