import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "go-position.py"
sys.path.insert(0, str(SCRIPT.parent))
SPEC = importlib.util.spec_from_file_location("go_position", SCRIPT)
go_position = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(go_position)

HEAD = "a" * 40
OLD = "b" * 40
PARENT = "c" * 40
H, O, P, GONE = "aaaaaaa", "bbbbbbb", "ccccccc", "ddddddd"
RESOLVED = {H: HEAD, "aaaaaaaaa": HEAD, O: OLD, P: PARENT, GONE: None}
RUN = "0b6e4c2a-5d1f-4e8b-9a3c-7f2d1e6b8a40"
OTHER_RUN = "11111111-2222-4333-8444-555555555555"


def done_entries(**changes):
    entries = {
        "implement": "done",
        "simplify-commit": H,
        "pr": "7",
        "reviewhog-requested": H,
        "review-code": H,
        "reviews-addressed": H,
        "final-simplify": H,
        "correctness-review": H,
        "correctness-fix-review": H,
        "sync-branch": H,
        "ci-started": H,
        "veria": H,
        "test-plan": f"{H} passed",
        "stamphog": H,
        "report": H,
        "ci": H,
    }
    for key, value in changes.items():
        key = key.replace("_", "-")
        if value is None:
            entries.pop(key, None)
        else:
            entries[key] = value
    return entries


ORDER = [key for _, key in go_position.STEPS if key != "plan"]


def entries_before(key, **changes):
    """Records every step before key at HEAD, then applies changes."""
    kept = ORDER[: ORDER.index(key)]
    return {name: value for name, value in done_entries(**changes).items() if name in kept or name.replace("-", "_") in changes}


def facts(entries=None, header=None, dirty=False, review=None, correctness=None, subject="Some commit", parents=None, ancestor=False, state=True, rewrote=False):
    return {
        "state": {"header": {"branch": "feature", "plan": "brief", **(header or {})}, "entries": done_entries() if entries is None else entries} if state else None,
        "branch": "feature",
        "head": HEAD,
        "dirty": dirty,
        "resolved": dict(RESOLVED),
        "head_subject": subject,
        "head_parents": [PARENT] if parents is None else parents,
        "ci_started_is_ancestor": ancestor,
        "sync_rewrote": rewrote,
        "review": review or {"phase": "pending"},
        "correctness": correctness or {"phase": "pending"},
    }


OPEN_PR = {"number": 7, "state": "OPEN", "url": "https://github.com/o/r/pull/7"}


def graphql(state, queued):
    return {"data": {"repository": {"pullRequest": {"state": state, "isInMergeQueue": queued}}}}


def real_github(*replies, pr=OPEN_PR):
    """A real GitHub whose gh and script calls return replies in order. pr=None makes it read the PR with gh too."""
    github = go_position.GitHub(Path("."))
    if pr is not None:
        github.pr = lambda number: pr
    answers = iter(replies)
    github.commands = []
    github.run = lambda command, what: (github.commands.append(command), next(answers))[1]
    return github


class FakeGitHub(go_position.GitHub):
    """The real adapter over a repository that holds PR number, or no PR when number is None."""

    def __init__(self, state="OPEN", number=7, in_flight=False, queued=False, error=None):
        super().__init__(Path("."))
        self.prs = {} if number is None else {str(number): dict(OPEN_PR, number=number, state=state)}
        self.in_flight = in_flight
        self.queued = queued
        self.error = error
        self.calls = []

    def call(self, name, value):
        self.calls.append(name)
        if self.error:
            raise go_position.InputError(self.error)
        return value

    def run(self, command, what):
        if command[:3] != ["gh", "pr", "view"] or command[3] not in self.prs:
            raise go_position.InputError(f"could not read {what}")
        return self.call("pr", self.prs[command[3]])

    def reviewhog_in_flight(self, number):
        return self.call("reviewhog_in_flight", self.in_flight)

    def merged_or_queued(self, number):
        return self.call("merged_or_queued", self.queued)


def decide(data, github=None, after=None, merge_pr=False, skip_ci=False):
    github = github or FakeGitHub()
    if data["state"]:
        data["state"]["header"].update({"merge-pr": str(merge_pr).lower(), "skip-ci": str(skip_ci).lower()})
    return go_position.Position(data, github).decide(after=after), github


class SkillLayoutTest(unittest.TestCase):
    SKILL_DIR = SCRIPT.parents[1]
    # After a compaction, Claude Code can cut a skill at 20,000 characters.
    MAX_SKILL_CHARS = 19_500

    def test_skill_file_survives_a_compaction(self):
        self.assertLessEqual(len((self.SKILL_DIR / "SKILL.md").read_text()), self.MAX_SKILL_CHARS)

    def test_every_step_has_a_file_with_its_heading(self):
        headings = [heading for heading, _ in go_position.STEPS] + ["Final status"]
        for heading in headings:
            with self.subTest(heading=heading):
                text = Path(go_position.step_file(heading)).read_text()
                self.assertEqual(text.splitlines()[0], f"# {heading}")
        names = {path.stem for path in go_position.STEP_FILES_DIR.glob("*.md")}
        self.assertEqual(names, {go_position.slug(heading) for heading in headings})

    def test_no_step_means_no_file(self):
        self.assertIsNone(go_position.step_file(None))
        self.assertIsNone(go_position.step_file("stop"))

    def test_references_do_not_point_at_sections_the_skill_file_lacks(self):
        skill = (self.SKILL_DIR / "SKILL.md").read_text()
        for path in (self.SKILL_DIR / "references").rglob("*.md"):
            for section in re.findall(r"the ([A-Z][A-Za-z ]+?) (?:section|step|paragraph)s? (?:of|in) (?:the `go` skill's )?`SKILL\.md`", path.read_text()):
                with self.subTest(file=path.name, section=section):
                    self.assertRegex(skill, rf"(?m)^(#+ |\*\*){re.escape(section)}")

    def skill_files(self):
        return [self.SKILL_DIR / "SKILL.md", *(self.SKILL_DIR / "references").rglob("*.md")]

    def assert_linked_names_exist(self, reference, split_names, definition):
        checked = 0
        for path in self.skill_files():
            for names, target in re.findall(reference, path.read_text()):
                text = (path.parent / target).read_text()
                for name in split_names(names):
                    checked += 1
                    with self.subTest(file=path.name, name=name, target=target):
                        self.assertRegex(text, definition.format(re.escape(name)))
        self.assertGreater(checked, 0)

    def test_linked_sections_exist(self):
        self.assert_linked_names_exist(
            r"\b[Tt]he ([A-Z][\w ]+?) sections? of \[[^]]*\]\(([^)#\s]+\.md)\)",
            lambda names: re.split(r" and (?=[A-Z])", names),
            r"(?m)^#+ {}$",
        )

    def test_linked_rules_exist(self):
        self.assert_linked_names_exist(
            r"([^.\n]+) are in \[[^]]*\]\(([^)#\s]+\.md)\)",
            lambda names: re.findall(r'(?:\*\*|")([A-Z][\w ]+)', names),
            r"(?m)^\*\*{}\.",
        )

    def test_relative_links_resolve(self):
        for path in self.skill_files():
            for target in re.findall(r"\]\(((?!https?:)[^)#\s]+\.md)[^)]*\)", path.read_text()):
                with self.subTest(file=path.name, target=target):
                    self.assertTrue((path.parent / target).is_file())


class PositionTest(unittest.TestCase):
    def assert_next(self, data, step, substep=None, **kwargs):
        result, github = decide(data, **kwargs)
        self.assertEqual((result["next"], result["substep"]), (step, substep), result)
        self.assertEqual(result["step_file"], go_position.step_file(step))
        return result, github

    def test_parser_ignores_bullets_under_sections(self):
        parsed = go_position.parse_state(textwrap.dedent(
            """\
            # /go state
            branch: feature
            active-stage: review-code

            - implement: done
            - pr: 7

            ## Correctness findings
            - review-code: 0b6e4c2a#1 confirmed a.py:3 bug
            """
        ))
        self.assertEqual(parsed["header"], {"branch": "feature", "active-stage": "review-code"})
        self.assertEqual(parsed["entries"], {"implement": "done", "pr": "7"})

    def test_missing_state_file_hands_back(self):
        result, github = self.assert_next(facts(state=False), None)
        self.assertIn("Resuming without a state file", result["handback"][0])
        self.assertEqual(result["steps"], [])
        self.assertEqual(github.calls, [])

    def test_complete_reaches_final_status_without_github(self):
        result, github = self.assert_next(facts(), "Final status")
        self.assertIn("stamphog[bot]", result["actions"][0])
        self.assertEqual(github.calls, [])

    def test_completion_needs_each_entry_at_head(self):
        for key in ("ci-started", "ci", "test-plan", "stamphog", "report"):
            with self.subTest(key=key):
                result, _ = decide(facts(done_entries(**{key: O})))
                self.assertNotEqual(result["next"], "Final status")

    def test_completion_needs_a_clean_tree(self):
        result, _ = decide(facts(dirty=True))
        self.assertEqual(result["next"], "Quality passes")

    def test_skip_ci_completes_without_ci(self):
        self.assert_next(facts(done_entries(ci=None, merge=f"{H} merged")), "Final status", skip_ci=True, merge_pr=True)
        self.assert_next(facts(done_entries(ci=None)), "Wait for CI")

    def test_not_run_test_plan_blocks_completion_and_is_stale(self):
        result, _ = self.assert_next(facts(done_entries(test_plan=f"{H} not-run")), "Test plan")
        self.assertIn("did not run", result["reason"])

    def test_ci_pending_stamphog_blocks_completion(self):
        self.assert_next(facts(done_entries(stamphog=f"{H} ci-pending")), "Wait for CI")

    def test_skipped_stamphog_never_goes_stale_and_needs_no_refresh(self):
        result, _ = self.assert_next(facts(done_entries(stamphog="skipped")), "Final status")
        self.assertEqual(result["actions"], [])

    def test_codeowners_stamphog_counts_and_refreshes_through_code_owners(self):
        result, _ = self.assert_next(facts(done_entries(stamphog=f"{H} codeowners")), "Final status")
        self.assertIn("code-owners.py", result["actions"][0])

    def test_a_note_after_the_outcome_word_keeps_the_outcome(self):
        self.assert_next(facts(done_entries(test_plan=f"{H} not-run (devbox down)")), "Test plan")
        self.assert_next(facts(done_entries(stamphog=f"{H} ci-pending (CI still running)")), "Wait for CI")
        result, _ = self.assert_next(facts(done_entries(stamphog=f"{H} codeowners (two teams)")), "Final status")
        self.assertIn("code-owners.py", result["actions"][0])
        self.assert_next(facts(done_entries(merge=f"{H} enqueued (position 2)")), "Final status", merge_pr=True, github=FakeGitHub(queued=True))
        result, _ = self.assert_next(facts(done_entries(ci=None, stamphog=f"{H} ci-pending (x)", merge=f"{H} merged (by the user)")), "Final status", skip_ci=True, merge_pr=True)
        self.assertIn("no later step", result["reason"])

    def test_report_at_head_hands_back_new_open_items(self):
        result, _ = decide(facts())
        self.assertIn("run Report again", result["handback"][0])

    def test_checklist_marks_done_and_resume_rows(self):
        result, _ = decide(facts(entries_before("reviews-addressed", review_code=O)))
        self.assertIn("✓ Plan: brief", result["steps"])
        self.assertIn("→ Review", result["steps"])
        self.assertIn("✓ Open the PR: 7", result["steps"])

    def test_running_review_waits_before_anything_else(self):
        header = {"active-stage": "final-simplify"}
        self.assert_next(facts(entries_before("final-simplify"), header=header, review={"phase": "running"}), "Review", "wait")

    def final_simplify(self, **kwargs):
        return facts(entries_before("final-simplify", reviews_addressed=kwargs.pop("addressed", H)), header={"active-stage": "final-simplify"}, **kwargs)

    def test_final_simplify_dirty_resumes_at_commit(self):
        self.assert_next(self.final_simplify(dirty=True), "Final simplify", "commit")

    def test_final_simplify_clean_on_its_commit_resumes_at_bookkeeping(self):
        self.assert_next(self.final_simplify(addressed=P, subject="Simplify review fixes"), "Final simplify", "bookkeeping")

    def test_final_simplify_clean_at_reviews_addressed_starts_over(self):
        self.assert_next(self.final_simplify(), "Final simplify")

    def test_final_simplify_ignores_active_stage_when_head_is_elsewhere(self):
        result, _ = decide(self.final_simplify(addressed=O, dirty=True))
        self.assertEqual(result["next"], "Quality passes")

    def test_final_simplify_ignores_two_commits_on_top(self):
        result, _ = decide(self.final_simplify(addressed=O, subject="Simplify review fixes"))
        self.assertEqual((result["next"], result["substep"]), ("Address reviews", None))

    def test_final_simplify_ignores_a_commit_with_another_subject(self):
        result, _ = decide(self.final_simplify(addressed=P, subject="Something else"))
        self.assertEqual((result["next"], result["substep"]), ("Address reviews", None))

    def correctness(self, stage="correctness-review", run=None, rounds=None, cap=None, **kwargs):
        header = {"active-stage": stage}
        if cap is not None:
            header["max-fix-rounds"] = cap
        if run:
            header["correctness-run"] = run
        if rounds is not None:
            header["correctness-fix-rounds"] = rounds
        entries = entries_before(stage)
        return facts(entries, header=header, **kwargs)

    def test_correctness_running_waits(self):
        for stage, heading in (("correctness-review", "Correctness review"), ("correctness-fix-review", "Correctness fix review")):
            with self.subTest(stage=stage):
                self.assert_next(self.correctness(stage, correctness={"phase": "running", "run_id": RUN}), heading, "wait")

    def test_correctness_reviewed_resumes_at_verify_even_when_dirty(self):
        reviewed = {"phase": "reviewed", "stale": False, "run_id": RUN}
        result, _ = self.assert_next(self.correctness(correctness=reviewed, dirty=True), "Correctness review", "verify-and-fix")
        self.assertIn(f"record correctness-run: {RUN}", result["actions"])

    def test_correctness_run_is_not_recorded_again(self):
        reviewed = {"phase": "reviewed", "stale": False, "run_id": RUN}
        result, _ = self.assert_next(self.correctness(run=RUN, correctness=reviewed), "Correctness review", "verify-and-fix")
        self.assertEqual(result["actions"], [])

    def test_fix_review_reviewed_records_no_run(self):
        reviewed = {"phase": "reviewed", "stale": False, "run_id": OTHER_RUN, "fixes_run": RUN}
        result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, correctness=reviewed), "Correctness fix review", "verify-and-fix")
        self.assertEqual(result["actions"], [])

    def test_fix_review_holding_the_first_run_starts_over(self):
        reviewed = {"phase": "reviewed", "stale": False, "run_id": RUN}
        self.assert_next(self.correctness("correctness-fix-review", run=RUN, correctness=reviewed), "Correctness fix review")

    def test_correctness_commit_landed_resumes_at_bookkeeping(self):
        stale = {"phase": "reviewed", "stale": True, "run_id": OTHER_RUN, "input_sha": PARENT, "fixes_run": RUN}
        result, _ = self.assert_next(self.correctness(run=RUN, rounds="3", correctness=stale, subject="Address correctness review findings"), "Correctness review", "bookkeeping")
        self.assertIn("log-step-done.sh correctness-review", result["actions"][0])

    def test_fix_review_commit_landed_starts_the_next_round(self):
        stale = {"phase": "reviewed", "stale": True, "run_id": OTHER_RUN, "input_sha": PARENT, "fixes_run": RUN}
        for rounds, recorded in ((None, 2), ("1", 2), ("2", 3)):
            with self.subTest(rounds=rounds):
                result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, rounds=rounds, correctness=stale, subject="Address findings in correctness fixes"), "Correctness fix review", "next-round")
                self.assertIn("log-step-done.sh correctness-review", result["actions"][0])
                self.assertEqual(result["actions"][1], f"record correctness-run: {OTHER_RUN} and correctness-fix-rounds: {recorded} in one write")

    def test_fix_review_commit_at_the_cap_starts_the_step_over(self):
        stale = {"phase": "reviewed", "stale": True, "run_id": OTHER_RUN, "input_sha": PARENT, "fixes_run": RUN}
        for rounds in ("5", "6", "abc", "-1", "", "5.0"):
            with self.subTest(rounds=rounds):
                result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, rounds=rounds, correctness=stale, subject="Address findings in correctness fixes"), "Correctness fix review")
                self.assertEqual(result["actions"], [])

    def test_max_fix_rounds_sets_the_cap(self):
        stale = {"phase": "reviewed", "stale": True, "run_id": OTHER_RUN, "input_sha": PARENT, "fixes_run": RUN}
        reviewed = {"phase": "reviewed", "stale": False, "run_id": OTHER_RUN, "fixes_run": RUN}
        # (max-fix-rounds, correctness-fix-rounds, whether the cap is reached)
        cases = (("5", "3", False), ("5", "5", True), ("1", "1", True), ("2", None, False), ("1", None, True), ("5", "abc", True))
        for cap, rounds, capped in cases:
            with self.subTest(cap=cap, rounds=rounds):
                landed, _ = decide(self.correctness("correctness-fix-review", run=RUN, rounds=rounds, cap=cap, correctness=stale, subject="Address findings in correctness fixes"))
                self.assertEqual(landed["substep"], None if capped else "next-round", landed)
                fresh, _ = decide(self.correctness("correctness-fix-review", run=RUN, rounds=rounds, cap=cap, correctness=reviewed))
                self.assertEqual(any("unresolved" in item for item in fresh["handback"]), capped, fresh["handback"])

    def test_an_unreadable_max_fix_rounds_allows_no_fix(self):
        stale = {"phase": "reviewed", "stale": True, "run_id": OTHER_RUN, "input_sha": PARENT, "fixes_run": RUN}
        for cap in ("0", "abc", "-2", "", "2.5", "03"):
            with self.subTest(cap=cap):
                result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, rounds="1", cap=cap, correctness=stale, subject="Address findings in correctness fixes"), "Correctness fix review")
                self.assertEqual(result["actions"], [])

    def test_fix_review_ignores_a_review_that_fixes_another_run(self):
        for fixes_run in (None, OTHER_RUN):
            with self.subTest(fixes_run=fixes_run):
                reviewed = {"phase": "reviewed", "stale": False, "run_id": OTHER_RUN, "fixes_run": fixes_run}
                result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, correctness=reviewed), "Correctness fix review")
                self.assertEqual(result["actions"], [])

    def test_a_count_too_long_to_parse_still_gives_a_position(self):
        huge = "9" * 4301
        reviewed = {"phase": "reviewed", "stale": False, "run_id": OTHER_RUN, "fixes_run": RUN}
        result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, rounds=huge, correctness=reviewed), "Correctness fix review", "verify-and-fix")
        self.assertTrue(any("unresolved" in item for item in result["handback"]))
        result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, rounds="1", cap=huge, correctness=reviewed), "Correctness fix review", "verify-and-fix")
        self.assertEqual(result["handback"], [])
        result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, rounds="1", cap="1000000000", correctness=reviewed), "Correctness fix review", "verify-and-fix")
        self.assertEqual(result["handback"], [])

    def test_fix_review_from_an_older_runner_resumes_its_partial_fixes(self):
        reviewed = {"phase": "reviewed", "stale": False, "run_id": OTHER_RUN}
        self.assert_next(self.correctness("correctness-fix-review", run=RUN, correctness=reviewed, dirty=True), "Correctness fix review", "verify-and-fix")

    def test_fix_review_commit_on_a_review_of_other_findings_starts_over(self):
        for fixes_run in (None, OTHER_RUN):
            with self.subTest(fixes_run=fixes_run):
                stale = {"phase": "reviewed", "stale": True, "run_id": OTHER_RUN, "input_sha": PARENT, "fixes_run": fixes_run}
                result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, rounds="1", correctness=stale, subject="Address findings in correctness fixes"), "Correctness fix review")
                self.assertEqual(result["actions"], [])

    def test_fix_review_round_already_recorded_starts_over(self):
        stale = {"phase": "reviewed", "stale": True, "run_id": RUN, "input_sha": PARENT}
        result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, rounds="2", correctness=stale, subject="Address findings in correctness fixes"), "Correctness fix review")
        self.assertEqual(result["actions"], [])

    def test_fix_review_at_the_cap_hands_back_the_cap(self):
        reviewed = {"phase": "reviewed", "stale": False, "run_id": OTHER_RUN, "fixes_run": RUN}
        for rounds, capped in (("5", True), ("6", True), ("abc", True), ("", True), ("4", False), (None, False)):
            with self.subTest(rounds=rounds):
                result, _ = self.assert_next(self.correctness("correctness-fix-review", run=RUN, rounds=rounds, correctness=reviewed), "Correctness fix review", "verify-and-fix")
                self.assertEqual(any("unresolved" in item for item in result["handback"]), capped, result["handback"])

    def test_correctness_review_ignores_a_round_count_left_from_an_earlier_pass(self):
        reviewed = {"phase": "reviewed", "stale": False, "run_id": RUN}
        result, _ = self.assert_next(self.correctness(rounds="3", correctness=reviewed), "Correctness review", "verify-and-fix")
        self.assertFalse(any("unresolved" in item for item in result["handback"]), result["handback"])

    def test_correctness_commit_landed_needs_subject_parent_and_clean_tree(self):
        stale = {"phase": "reviewed", "stale": True, "run_id": RUN, "input_sha": PARENT}
        for kwargs in ({"subject": "Address findings in correctness fixes"}, {"subject": "Address correctness review findings", "parents": [OLD]}, {"subject": "Address correctness review findings", "dirty": True}):
            with self.subTest(**{k: str(v) for k, v in kwargs.items()}):
                self.assert_next(self.correctness(correctness=stale, **kwargs), "Correctness review")

    def test_correctness_commit_on_a_failed_run_needs_inspection(self):
        failed = {"phase": "failed", "run_id": RUN, "input_sha": PARENT}
        self.assert_next(self.correctness(correctness=failed, subject="Address correctness review findings"), "Correctness review", "inspect-failure")

    def test_correctness_failed_or_interrupted_needs_inspection(self):
        for phase in ("failed", "interrupted"):
            with self.subTest(phase=phase):
                self.assert_next(self.correctness(correctness={"phase": phase, "run_id": RUN}), "Correctness review", "inspect-failure")

    def test_correctness_without_a_run_starts_over(self):
        self.assert_next(self.correctness(), "Correctness review")

    def ci_repairs(self, **kwargs):
        header = {"active-stage": "wait-for-ci", "next-action": "watch-ci", **kwargs.pop("header", {})}
        entries = done_entries(ci_started=O, veria=O, ci=None, test_plan=f"{O} passed", stamphog=O, report=O, **kwargs.pop("entries", {}))
        return facts(entries, header=header, ancestor=kwargs.pop("ancestor", True), **kwargs)

    def test_ci_repairs_run_bookkeeping_first(self):
        result, _ = self.assert_next(self.ci_repairs(), "Wait for CI", "repairs-bookkeeping")
        self.assertIn("again", result["actions"][0])

    def test_ci_repairs_need_every_condition(self):
        for kwargs in ({"header": {"active-stage": "report"}}, {"header": {"next-action": "address-reviews"}}, {"dirty": True}, {"ancestor": False}, {"entries": {"ci-started": H}}):
            with self.subTest(**{k: str(v) for k, v in kwargs.items()}):
                result, _ = decide(self.ci_repairs(**kwargs))
                self.assertNotEqual(result["substep"], "repairs-bookkeeping")

    def test_ci_repairs_fall_through_after_bookkeeping(self):
        data = self.ci_repairs(header={"next-action": ""})
        self.assert_next(data, "CI")

    VERIA_OUTCOMES = ("clean", "fixed", "timed-out", "not-started", "unchecked")

    def test_sync_branch_runs_once_between_the_fix_review_and_ci(self):
        self.assert_next(facts(entries_before("sync-branch")), "Sync branch")
        self.assert_next(facts(entries_before("ci-started")), "CI")
        self.assert_next(facts(entries_before("ci-started", sync_branch="skipped (stacked)")), "CI")
        self.assert_next(facts(entries_before("ci-started", sync_branch=O)), "CI")

    def test_sync_branch_is_done_in_a_state_file_that_already_reached_ci(self):
        self.assert_next(facts(entries_before("veria", sync_branch=None, ci_started=O)), "CI")

    def test_after_correctness_fix_review_returns_sync_branch(self):
        self.assert_next(facts(entries_before("sync-branch")), "Sync branch", after="correctness-fix-review")

    def test_sync_branch_rewrite_without_bookkeeping_resumes_in_the_step(self):
        stale = {"review_code": O, "correctness_review": O, "correctness_fix_review": O}
        header = {"active-stage": "sync-branch"}
        self.assert_next(facts(entries_before("sync-branch", **stale), header, rewrote=True), "Sync branch", "finish-or-undo")
        self.assert_next(facts(entries_before("sync-branch", **stale), header), "Review")
        self.assert_next(facts(entries_before("sync-branch", **stale), rewrote=True), "Review")
        self.assert_next(facts(entries_before("ci-started", correctness_review=O), header, rewrote=True), "Correctness review")

    def test_veria_skipped_or_at_head_with_any_outcome_completes(self):
        for value in ("skipped", *(f"{H} {outcome}" for outcome in self.VERIA_OUTCOMES)):
            with self.subTest(value=value):
                self.assert_next(facts(done_entries(veria=value)), "Final status")

    def test_veria_missing_or_stale_resumes_at_veria_review(self):
        for value, state in ((None, "missing"), (O, "stale"), (f"{O} clean", "stale"), (f"{O} skipped", "stale"), (f"{GONE} fixed", "stale"), ("bogus", "stale")):
            with self.subTest(value=value):
                result, _ = self.assert_next(facts(done_entries(veria=value)), "Veria review")
                self.assertIn(state, result["reason"])

    def test_veria_review_comes_after_ci(self):
        self.assert_next(facts(done_entries(ci_started=None, veria=None)), "CI")

    def test_veria_review_comes_before_test_plan(self):
        self.assert_next(facts(entries_before("test-plan", veria=None)), "Veria review")

    def test_checklist_lists_veria_review_between_ci_and_test_plan(self):
        result, _ = decide(facts(done_entries(veria="skipped")))
        steps = result["steps"]
        ci = steps.index(f"✓ CI: {H}")
        self.assertEqual(steps[ci + 1], "✓ Veria review: skipped")
        self.assertTrue(steps[ci + 2].startswith("✓ Test plan"), steps)

    def test_repairs_that_moved_veria_continue_at_test_plan(self):
        moved = done_entries(ci=None, test_plan=f"{O} passed", stamphog=O, report=None)
        self.assert_next(facts(moved), "Test plan")

    def test_repairs_that_left_veria_behind_resume_at_veria_review(self):
        moved = done_entries(ci=None, veria=f"{O} clean", test_plan=f"{O} passed", stamphog=O, report=None)
        self.assert_next(facts(moved), "Veria review")

    def test_after_ci_returns_the_first_later_step_missing_or_stale(self):
        for veria, step in ((None, "Veria review"), (f"{O} fixed", "Veria review"), ("skipped", "Test plan"), (f"{H} clean", "Test plan")):
            with self.subTest(veria=veria):
                result, _ = decide(facts(done_entries(veria=veria, test_plan=None)), after="ci")
                self.assertEqual(result["next"], step)

    def test_after_veria_review_returns_the_first_later_step_missing_or_stale(self):
        result, _ = decide(facts(done_entries(veria=None, test_plan=None)), after="veria-review")
        self.assertEqual(result["next"], "Test plan")

    REVIEW_ENTRIES_AT_OLD = {"reviewhog_requested": "skipped", "review_code": O, "reviews_addressed": O, "final_simplify": O, "correctness_review": O, "correctness_fix_review": O}

    def veria_step(self, committed=True, header=None, ancestor=True, **kwargs):
        """The Veria review step after its address pass. committed puts its fix commit on top of ci-started."""
        header = {"active-stage": "veria-review", "next-action": "address-veria", **(header or {})}
        moved = dict(self.REVIEW_ENTRIES_AT_OLD, ci_started=O) if committed else {}
        entries = entries_before("test-plan", veria=None, **moved)
        return facts(entries, header=header, ancestor=ancestor if committed else False, **kwargs)

    def assert_resume_leaves_the_fixes_unreviewed_and_veria_unrecorded(self, result):
        self.assertTrue(any("next-action" in item for item in result["handback"]), result["handback"])
        self.assertTrue(any("record no veria entry and leave correctness-review" in item for item in result["handback"]), result["handback"])
        self.assertNotIn("wait-for-pr-reviews", result["reason"])

    def test_veria_step_commit_landed_resumes_at_the_bookkeeping(self):
        result, _ = self.assert_next(self.veria_step(), "Veria review", "bookkeeping")
        self.assert_resume_leaves_the_fixes_unreviewed_and_veria_unrecorded(result)

    def test_veria_step_dirty_tree_resumes_at_commit(self):
        for committed in (False, True):
            with self.subTest(committed=committed):
                result, _ = self.assert_next(self.veria_step(committed=committed, dirty=True), "Veria review", "commit")
                self.assert_resume_leaves_the_fixes_unreviewed_and_veria_unrecorded(result)

    def test_veria_step_dirty_tree_on_top_of_commits_hands_back_the_commit_check(self):
        for ancestor in (True, False):
            with self.subTest(ancestor=ancestor):
                result, _ = self.assert_next(self.veria_step(ancestor=ancestor, dirty=True), "Veria review", "commit")
                self.assertTrue(any("ci-started..HEAD" in item for item in result["handback"]), result["handback"])
                self.assertTrue(any("uncommitted" in item for item in result["handback"]), result["handback"])

    def test_veria_step_dirty_tree_at_ci_started_hands_back_no_commit_check(self):
        result, _ = self.assert_next(self.veria_step(committed=False, dirty=True), "Veria review", "commit")
        self.assertFalse(any("ci-started..HEAD" in item for item in result["handback"]), result["handback"])

    def test_the_table_reads_the_entries_a_veria_step_resume_writes(self):
        """The resume moves the review entries before correctness-review to HEAD and records no veria entry."""
        for correctness, step in ((O, "Correctness review"), (H, "CI")):
            with self.subTest(correctness=correctness):
                entries = entries_before("test-plan", veria=None, ci_started=O, correctness_review=correctness, correctness_fix_review=correctness)
                self.assert_next(facts(entries, ancestor=True), step)

    def test_veria_review_runs_once_after_a_resume_and_the_correctness_review_that_follows_it(self):
        for veria, step in ((None, "Veria review"), (f"{H} fixed", "Test plan")):
            with self.subTest(veria=veria):
                result, _ = decide(facts(entries_before("test-plan", veria=veria)), after="ci")
                self.assertEqual(result["next"], step)

    def test_veria_step_resumes_before_a_fresh_review_result_is_validated(self):
        self.assert_next(self.veria_step(review=self.REVIEWED), "Veria review", "bookkeeping")

    def test_skip_ci_does_not_skip_veria_review(self):
        self.assert_next(facts(done_entries(ci=None, veria=None, merge=f"{H} merged")), "Veria review", skip_ci=True, merge_pr=True)

    def test_veria_step_dirty_tree_keeps_quality_passes_done(self):
        result, _ = self.assert_next(self.veria_step(committed=False, dirty=True), "Veria review", "commit")
        self.assertIn("✓ Quality passes: aaaaaaa", result["steps"])

    def test_veria_step_without_a_commit_starts_over_from_the_table(self):
        result, _ = self.assert_next(self.veria_step(committed=False), "Veria review")
        self.assertIn("missing", result["reason"])

    def test_veria_step_bookkeeping_needs_ci_started_strictly_behind_head(self):
        data = self.veria_step(committed=False)
        data["ci_started_is_ancestor"] = True
        self.assert_next(data, "Veria review")

    def test_veria_step_bookkeeping_needs_ci_started_to_be_an_ancestor(self):
        self.assert_next(self.veria_step(ancestor=False), "Review")

    def test_veria_step_substeps_need_active_stage_and_next_action(self):
        for header in ({"next-action": ""}, {"next-action": "watch-ci"}, {"active-stage": "test-plan"}, {"active-stage": "wait-for-ci"}, {"active-stage": ""}):
            with self.subTest(header=header):
                self.assert_next(self.veria_step(header=header), "Review")
                self.assert_next(self.veria_step(committed=False, header=header, dirty=True), "Quality passes")

    def review(self, next_action="validate-review-fixes", **kwargs):
        header = {"active-stage": "review-code", "next-action": next_action, **kwargs.pop("header", {})}
        return facts(entries_before("review-code"), header=header, **kwargs)

    REVIEWED = {"phase": "reviewed", "stale": False, "run_id": RUN, "branch": "feature", "pr_url": "https://github.com/o/r/pull/7", "artifact_valid": True, "current_sha": HEAD, "current_branch": "feature", "current_fingerprint": "f1"}
    EVIDENCE = {"review-run": RUN, "review-validated-sha": HEAD, "review-validated-branch": "feature", "review-validated-fingerprint": "f1"}
    LANDED_HEADER = dict(EVIDENCE, **{"review-validated-sha": PARENT})
    LANDED_REVIEW = dict(REVIEWED, stale=True, input_sha=PARENT, current_sha=HEAD)

    def test_review_matching_evidence_resumes_at_commit(self):
        self.assert_next(self.review("commit-review-fixes", header=self.EVIDENCE, review=dict(self.REVIEWED, stale=True), dirty=True), "Review", "commit-review-fixes")

    def test_review_evidence_mismatch_falls_back(self):
        for key, value in (("review-run", OTHER_RUN), ("review-validated-sha", OLD), ("review-validated-branch", "other"), ("review-validated-fingerprint", "f2")):
            with self.subTest(key=key):
                self.assert_next(self.review("commit-review-fixes", header=dict(self.EVIDENCE, **{key: value}), review=self.REVIEWED), "Review", "validate-review-fixes")

    def test_review_invalid_artifact_does_not_commit(self):
        self.assert_next(self.review("commit-review-fixes", header=self.EVIDENCE, review=dict(self.REVIEWED, artifact_valid=False, stale=True)), "Review", "inspect-failure")

    def test_review_missing_evidence_resumes_at_validation(self):
        self.assert_next(self.review("commit-review-fixes", review=self.REVIEWED, dirty=True), "Review", "validate-review-fixes")

    def test_review_stale_failed_or_interrupted_needs_inspection(self):
        for review in (dict(self.REVIEWED, stale=True), {"phase": "failed"}, {"phase": "interrupted"}):
            with self.subTest(phase=review["phase"]):
                self.assert_next(self.review(review=review), "Review", "inspect-failure")

    def test_review_fix_commit_without_record_resumes_at_bookkeeping(self):
        result, _ = self.assert_next(self.review("commit-review-fixes", header=self.LANDED_HEADER, review=self.LANDED_REVIEW, subject="Address review findings"), "Review", "bookkeeping")
        self.assertIn("exactly the saved review fixes", result["handback"][0])

    def test_review_fix_commit_bookkeeping_needs_its_evidence(self):
        header = self.LANDED_HEADER
        cases = (
            ("dirty tree", {"dirty": True}),
            ("other subject", {"subject": "Some commit"}),
            ("other parent", {"parents": [OLD]}),
            ("other run", {"header": dict(header, **{"review-run": OTHER_RUN})}),
        )
        for name, change in cases:
            with self.subTest(name):
                kwargs = {"header": header, "review": self.LANDED_REVIEW, "subject": "Address review findings", **change}
                self.assert_next(self.review("commit-review-fixes", **kwargs), "Review", "inspect-failure")

    def test_review_launch_that_never_started_starts_over(self):
        self.assert_next(self.review("run-review", header=dict(self.EVIDENCE, **{"review-validated-sha": OLD}), review=dict(self.REVIEWED, stale=True, input_sha=OLD)), "Review")

    def test_review_uncollected_run_after_head_moved_needs_inspection(self):
        header = dict(self.EVIDENCE, **{"review-run": OTHER_RUN})
        self.assert_next(self.review("run-review", header=header, review=dict(self.REVIEWED, stale=True, input_sha=OLD), dirty=True), "Review", "inspect-failure")

    def test_inspect_failure_names_the_diagnostics(self):
        failed = {"phase": "failed", "error": "reviewer exited with status 1", "error_log": "/x/stderr.log"}
        for data, heading in ((self.review(review=failed), "Review"), (self.correctness(correctness=failed), "Correctness review")):
            with self.subTest(heading=heading):
                result, _ = self.assert_next(data, heading, "inspect-failure")
                self.assertIn("reviewer exited with status 1", result["reason"])
                self.assertIn("/x/stderr.log", result["reason"])

    def test_earlier_task_review_does_not_skip_plan(self):
        self.assert_next(facts({}, header={"plan": "pending"}, review=self.REVIEWED), "Plan")
        self.assert_next(facts({}, header={"plan": "pending"}, review=self.REVIEWED, dirty=True), "Plan")
        self.assert_next(facts({"implement": "done"}, header={"plan": "brief", "simplify-scope": "branch"}, review=self.REVIEWED), "Quality passes")

    def test_review_for_another_pr_is_not_validated(self):
        data = facts(entries_before("review-code"), review=dict(self.REVIEWED, pr_url="https://github.com/o/r/pull/5"), dirty=True)
        self.assert_next(data, "Quality passes")

    def test_review_fixes_resume_while_reviewhog_round_is_unrecorded(self):
        data = facts(entries_before("reviewhog-requested"), review=self.REVIEWED, dirty=True)
        self.assert_next(data, "Review", "validate-review-fixes")

    def test_other_branch_result_with_a_dirty_tree_needs_inspection(self):
        other = dict(self.REVIEWED, stale=True, input_sha=HEAD, branch="other")
        self.assert_next(self.review("run-review", review=other, dirty=True), "Review", "inspect-failure")

    def test_earlier_task_review_does_not_skip_open_the_pr(self):
        entries = {"implement": "done", "simplify-commit": H}
        self.assert_next(facts(entries, review=self.REVIEWED), "Open the PR", github=FakeGitHub(number=None))

    def test_review_unstarted_launch_ignores_another_branchs_result(self):
        other = dict(self.REVIEWED, stale=True, input_sha=OLD, branch="other")
        self.assert_next(self.review("run-review", review=other), "Review")
        self.assert_next(self.review("run-review", review=dict(other, input_sha=HEAD)), "Review")
        self.assert_next(self.review("run-review", review=dict(other, branch="feature")), "Review", "inspect-failure")

    def test_review_run_review_failure_still_needs_inspection(self):
        for review in ({"phase": "failed", "input_sha": HEAD}, {"phase": "failed"}, dict(self.REVIEWED, stale=True, input_sha=HEAD)):
            with self.subTest(review=review):
                self.assert_next(self.review("run-review", review=review), "Review", "inspect-failure")

    def test_review_reviewed_result_resumes_without_active_stage(self):
        data = self.review(header={"active-stage": "", "next-action": ""}, review=self.REVIEWED, dirty=True)
        self.assert_next(data, "Review", "validate-review-fixes")

    def test_review_substeps_skip_after_address_reviews_moved_head(self):
        entries = entries_before("reviews-addressed", review_code=O)
        data = facts(entries, header={"active-stage": "review-code", "next-action": "address-reviews"}, review=dict(self.REVIEWED, stale=True))
        self.assert_next(data, "Review")

    def test_review_substeps_skip_when_review_code_is_at_head(self):
        data = facts(entries_before("reviews-addressed"), header={"active-stage": "review-code", "next-action": "validate-review-fixes"}, review=self.REVIEWED)
        self.assert_next(data, "Address reviews")

    def test_plan_done_by_plan_or_implement(self):
        self.assert_next(facts({}, header={"plan": "pending"}), "Plan")
        self.assert_next(facts({"implement": ""}, header={"plan": "pending"}), "Plan")
        self.assert_next(facts({}, header={"plan": "~/plans/x.md"}), "Implement")
        self.assert_next(facts({"implement": "done"}, header={"plan": ""}), "Quality passes")

    def test_quality_passes_stale_on_dirty_tree(self):
        result, _ = self.assert_next(facts(done_entries(review_code=O), dirty=True), "Quality passes")
        self.assertIn("dirty", result["reason"])

    def test_recorded_pr_rows(self):
        recorded = entries_before("reviewhog-requested")
        for state, step in (("OPEN", "Request ReviewHog"), ("CLOSED", "stop"), ("MERGED", "stop")):
            with self.subTest(state=state):
                github = real_github(dict(OPEN_PR, state=state), {"pending": []}, pr=None)
                result, _ = self.assert_next(facts(recorded), step, github=github)
                self.assertEqual(github.commands[0][:4], ["gh", "pr", "view", "7"])
                if step == "stop":
                    self.assertIn(state.lower(), result["reason"])
        with self.subTest(state="gh fails"):
            github = real_github(pr=None)
            github.run = lambda command, what: go_position.GitHub.run(github, ["false"], what)
            with self.assertRaises(go_position.InputError):
                decide(facts(recorded), github=github)
        unreadable = [(state, 7, text) for state in ("OPEN", "CLOSED", "MERGED") for text in ("8", "None")]
        unreadable += [("OPEN", None, text) for text in ("7", "8", "None")]
        for state, number, text in unreadable:
            with self.subTest(state=state, number=number, recorded=text):
                with self.assertRaises(go_position.InputError):
                    decide(facts(entries_before("reviewhog-requested", pr=text)), github=FakeGitHub(state=state, number=number))

    def test_reviewhog_rows(self):
        self.assert_next(facts(entries_before("review-code", reviewhog_requested="skipped")), "Review")
        self.assert_next(facts(entries_before("review-code", reviewhog_requested=O)), "Request ReviewHog")
        result, github = self.assert_next(facts(entries_before("review-code", reviewhog_requested=O)), "Review", github=FakeGitHub(in_flight=True))
        self.assertIn("reviewhog_in_flight", github.calls)
        self.assert_next(facts(entries_before("reviewhog-requested")), "Review", github=FakeGitHub(in_flight=True))

    def test_reviewhog_at_head_does_not_read_pending_reviews(self):
        _, github = decide(facts(entries_before("review-code")))
        self.assertNotIn("reviewhog_in_flight", github.calls)

    def test_github_failure_raises(self):
        with self.assertRaises(go_position.InputError):
            decide(facts(entries_before("review-code", reviewhog_requested=O)), github=FakeGitHub(error="boom"))

    def test_rows_compared_against_head(self):
        for key, heading in (("review-code", "Review"), ("reviews-addressed", "Address reviews"), ("final-simplify", "Final simplify"), ("correctness-review", "Correctness review"), ("correctness-fix-review", "Correctness fix review"), ("ci-started", "CI"), ("report", "Report")):
            for value, state in ((O, "stale"), (GONE, "stale"), (None, "missing")):
                with self.subTest(key=key, value=value):
                    result, _ = self.assert_next(facts(entries_before(ORDER[ORDER.index(key) + 1], **{key.replace("-", "_"): value})), heading)
                    self.assertIn(state, result["reason"])

    def test_short_shas_of_any_length_match_head(self):
        self.assert_next(facts(entries_before("reviews-addressed", review_code="aaaaaaaaa")), "Address reviews")
        self.assert_next(facts(entries_before("reviews-addressed", review_code="bogus")), "Review")

    def test_test_plan_needs_a_defined_outcome(self):
        for value in (H, f"{H} pending"):
            with self.subTest(value=value):
                self.assert_next(facts(done_entries(test_plan=value)), "Test plan")

    def test_checklist_does_not_mark_an_unread_enqueue_done(self):
        result, github = self.assert_next(facts(done_entries(ci=O, merge=f"{H} enqueued")), "Wait for CI", merge_pr=True)
        self.assertNotIn("merged_or_queued", github.calls)
        self.assertIn("· Merge (unchecked: enqueued, and the queue was not read)", result["steps"])

    def test_malformed_graphql_reply_raises_input_error(self):
        for reply in ({"data": {"repository": {"pullRequest": None}}}, {"data": {"repository": ["unavailable"]}}, ["unavailable"]):
            with self.subTest(reply=reply), self.assertRaises(go_position.InputError):
                decide(facts(done_entries(merge=f"{H} enqueued")), github=real_github(reply), merge_pr=True)

    def test_empty_entries_count_as_missing(self):
        self.assert_next(facts({"implement": ""}), "Implement")
        self.assert_next(facts({"implement": "done", "simplify-commit": ""}), "Quality passes")

    def test_skip_reviewhog_reads_no_pending_reviews(self):
        result, github = self.assert_next(facts(entries_before("review-code", reviewhog_requested=None), header={"skip-reviewhog": "true"}), "Request ReviewHog", github=FakeGitHub(in_flight=True))
        self.assertNotIn("reviewhog_in_flight", github.calls)

    def test_wait_for_ci_rows(self):
        self.assert_next(facts(done_entries(ci=O)), "Wait for CI")
        self.assert_next(facts(done_entries(ci=O, merge=f"{H} merged")), "Final status", skip_ci=True, merge_pr=True)
        self.assert_next(facts(done_entries(ci=O)), "Wait for CI", skip_ci=True)

    def test_older_state_file_without_ci_started(self):
        parsed = go_position.parse_state(f"branch: feature\n\n- ci: {H}\n")
        self.assertEqual(parsed["entries"]["ci-started"], H)
        data = facts(done_entries())
        data["state"]["migrated"] = True
        result, _ = self.assert_next(data, "Final status")
        self.assertIn(f"record - ci-started: {H}", result["actions"][0])

    def test_checklist_shows_the_decided_row(self):
        result, _ = self.assert_next(facts(entries_before("review-code", reviewhog_requested=O)), "Review", github=FakeGitHub(in_flight=True))
        self.assertIn("✓ Request ReviewHog: bbbbbbb (a ReviewHog round is in flight)", result["steps"])

    def test_final_status_from_the_table_also_refreshes_stamphog(self):
        result, _ = self.assert_next(facts(done_entries(ci=None, stamphog=f"{H} ci-pending", merge=f"{H} merged")), "Final status", skip_ci=True, merge_pr=True)
        self.assertIn("no later step", result["reason"])
        self.assertIn("stamphog[bot]", result["actions"][0])

    def test_merge_queue_error_raises(self):
        github = real_github(graphql("OPEN", False), {"error": "Could not fetch PR #7"})
        with self.assertRaises(go_position.InputError):
            decide(facts(done_entries(merge=f"{H} enqueued")), github=github, merge_pr=True)

    def test_merge_queue_states(self):
        open_pr = graphql("OPEN", False)
        cases = (
            (graphql("MERGED", False), None, "Final status"),
            (graphql("OPEN", True), None, "Final status"),
            (open_pr, {"state": "landed"}, "Final status"),
            (open_pr, {"state": "testing"}, "Final status"),
            (open_pr, {"state": "blocked", "blocked_reason": "waiting"}, "Final status"),
            (open_pr, {"state": "blocked", "blocked_reason": "failed"}, "Merge"),
            (open_pr, {"state": "not_enqueued"}, "Merge"),
        )
        for reply, queue, step in cases:
            with self.subTest(reply=reply, queue=queue):
                github = real_github(reply, queue)
                self.assert_next(facts(done_entries(merge=f"{H} enqueued")), step, merge_pr=True, github=github)
                graphql_command = github.commands[0]
                self.assertEqual(graphql_command[graphql_command.index("number=7") - 1], "-F")
                if queue is not None:
                    self.assertEqual(github.commands[1][-2:], ["7", "o/r"])

    def test_reviewhog_in_flight_matches_only_reviewhog(self):
        for reviewer, step in (("copilot", "Request ReviewHog"), ("reviewhog", "Review")):
            with self.subTest(reviewer=reviewer):
                github = real_github({"pending": [{"reviewer": reviewer}]})
                self.assert_next(facts(entries_before("review-code", reviewhog_requested=O)), step, github=github)
                self.assertEqual(github.commands[0][-2:], ["o/r", "7"])

    def test_unrecorded_pr_is_not_looked_up_by_branch(self):
        github = real_github(pr=None)
        result, _ = self.assert_next(facts(entries_before("pr")), "Open the PR", github=github)
        self.assertEqual(github.commands, [])
        self.assertEqual(result["actions"], [])

    def test_empty_github_output_raises(self):
        github = real_github(None)
        github.run = lambda command, what: go_position.GitHub.run(github, ["true"], what)
        with self.assertRaises(go_position.InputError):
            decide(facts(entries_before("review-code", reviewhog_requested=O)), github=github)

    def test_malformed_queue_reply_raises_input_error(self):
        with self.assertRaises(go_position.InputError):
            decide(facts(done_entries(merge=f"{H} enqueued")), github=real_github(graphql("OPEN", False), ["unavailable"]), merge_pr=True)

    def test_partway_step_keeps_quality_passes_done(self):
        result, _ = self.assert_next(self.final_simplify(dirty=True), "Final simplify", "commit")
        self.assertIn("✓ Quality passes: aaaaaaa", result["steps"])

    def test_merge_state_is_read_once(self):
        _, github = decide(facts(done_entries(merge=f"{H} enqueued")), merge_pr=True)
        self.assertEqual(github.calls.count("merged_or_queued"), 1)

    def test_merge_rows(self):
        cases = (
            (None, {}, "Merge"),
            (f"{H} merged", {}, "Final status"),
            (f"{H} refused", {}, "Merge"),
            (f"{O} merged", {}, "Merge"),
            (f"{H} enqueued", {"queued": True}, "Final status"),
            (f"{H} enqueued", {"queued": False}, "Merge"),
        )
        for value, github, step in cases:
            with self.subTest(value=value, **github):
                self.assert_next(facts(done_entries(merge=value)), step, merge_pr=True, github=FakeGitHub(**github))

    def test_merge_row_done_without_merge_pr(self):
        self.assert_next(facts(), "Final status")

    def test_after_returns_the_first_later_step_missing_or_stale(self):
        data = facts(done_entries(stamphog=O, report=None, test_plan=f"{H} not-run"))
        result, _ = decide(data, after="test-plan")
        self.assertEqual(result["next"], "Request stamphog")
        result, _ = decide(data, after="wait-for-ci")
        self.assertEqual(result["next"], "Final status")
        result, _ = decide(data, after="wait-for-ci", merge_pr=True)
        self.assertEqual(result["next"], "Merge")


GH_SHIM = """\
import json, os, sys
with open(os.environ["GH_CALLS"], "a") as handle:
    handle.write(json.dumps(sys.argv[1:]) + "\\n")
mode = os.environ.get("GH_MODE", "ok")
if mode == "fail" and sys.argv[1:3] != ["pr", "view"]:
    sys.exit(1)
if sys.argv[1:3] == ["pr", "view"]:
    print(json.dumps({"number": 7, "state": "OPEN", "url": "https://github.com/o/r/pull/7"}))
"""


class EndToEndTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="go-position-tests-")
        root = Path(cls.temp.name).resolve()
        cls.repo = root / "repo"
        cls.repo.mkdir()
        shims = root / "bin"
        shims.mkdir()
        gh = shims / "gh"
        gh.write_text(f"#!{sys.executable}\n" + GH_SHIM)
        gh.chmod(0o755)
        cls.calls = root / "calls.jsonl"
        cls.env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        cls.env.update({"PATH": f"{shims}:/usr/bin:/bin", "GH_CALLS": str(cls.calls), "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull})
        cls.git("init", "-q", "-b", "main")
        cls.git("config", "user.name", "Fixture")
        cls.git("config", "user.email", "fixture@example.com")
        cls.git("config", "commit.gpgsign", "false")
        (cls.repo / ".git/info/exclude").write_text(".notes/\n")
        cls.git("checkout", "-qb", "feature")
        cls.old = cls.commit("one")
        cls.head = cls.commit("two")
        (cls.repo / ".notes").mkdir()

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def setUp(self):
        for path in (self.repo / ".notes/go-state.md", self.calls):
            path.unlink(missing_ok=True)

    @classmethod
    def git(cls, *args):
        return subprocess.run(["git", "-C", str(cls.repo), *args], env=cls.env, check=True, capture_output=True, text=True).stdout.strip()

    @classmethod
    def commit(cls, text):
        (cls.repo / "app.txt").write_text(text)
        cls.git("add", "app.txt")
        cls.git("commit", "-qm", text)
        return cls.git("rev-parse", "HEAD")

    def write_state(self, entries, branch="feature", header=()):
        lines = ["# /go state", f"branch: {branch}", "plan: brief", *header, ""]
        lines += [f"- {key}: {value}" for key, value in entries.items()]
        lines += ["", "## Correctness findings", f"- review-code: {self.head[:7]}"]
        (self.repo / ".notes/go-state.md").write_text("\n".join(lines) + "\n")

    def run_script(self, *args, mode="ok"):
        result = subprocess.run([sys.executable, str(SCRIPT), *args], cwd=self.repo, env=dict(self.env, GH_MODE=mode), capture_output=True, text=True)
        return result.returncode, json.loads(result.stdout)

    def gh_calls(self):
        return self.calls.read_text().splitlines() if self.calls.exists() else []

    def test_missing_state_file_hands_back(self):
        code, result = self.run_script()
        self.assertEqual((code, result["next"]), (0, None))

    def test_other_branch_state_file_hands_back(self):
        self.write_state({"implement": "done"}, branch="other")
        code, result = self.run_script()
        self.assertEqual((code, result["next"]), (0, None))

    def test_completed_run_reads_no_github(self):
        short = self.head[:9]
        self.write_state({"implement": "done", "simplify-commit": short, "pr": "7", "ci-started": self.head[:7], "veria": "skipped", "ci": short, "test-plan": f"{short} skipped", "stamphog": "skipped", "report": self.head[:12]})
        code, result = self.run_script()
        self.assertEqual((code, result["next"]), (0, "Final status"), result)
        self.assertEqual(self.gh_calls(), [])

    def test_section_bullet_does_not_count_as_an_entry(self):
        self.write_state({"implement": "done", "simplify-commit": self.head[:7], "pr": "7", "reviewhog-requested": "skipped"})
        code, result = self.run_script()
        self.assertEqual((code, result["next"]), (0, "Review"), result)
        self.assertIn("missing", result["reason"])

    def test_rebased_away_sha_is_stale(self):
        self.write_state({"implement": "done", "simplify-commit": self.head[:7], "pr": "7", "reviewhog-requested": "skipped", "review-code": "1234567"})
        code, result = self.run_script()
        self.assertEqual((code, result["next"]), (0, "Review"), result)
        self.assertIn("no longer resolves", result["reason"])

    def test_pending_reviews_failure_exits_1(self):
        self.write_state({"implement": "done", "simplify-commit": self.head[:7], "pr": "7", "reviewhog-requested": self.old[:7]})
        code, result = self.run_script(mode="fail")
        self.assertEqual(code, 1)
        self.assertIn("pending reviews", result["error"])

    def done(self):
        short = self.head[:7]
        return {"implement": "done", "simplify-commit": short, "pr": "7", "reviewhog-requested": "skipped", "review-code": short, "reviews-addressed": short, "final-simplify": short, "correctness-review": short, "correctness-fix-review": short, "ci-started": short, "veria": f"{short} clean", "test-plan": f"{short} skipped", "stamphog": "skipped", "report": short}

    def test_after_reads_merge_pr_from_the_header(self):
        self.write_state(dict(self.done(), ci=self.head[:7]), header=["merge-pr: true"])
        code, result = self.run_script("--after", "wait-for-ci")
        self.assertEqual((code, result["next"]), (0, "Merge"), result)

    def test_after_reads_skip_ci_from_the_header(self):
        self.write_state(self.done(), header=["merge-pr: true", "skip-ci: true"])
        code, result = self.run_script("--after", "test-plan")
        self.assertEqual((code, result["next"]), (0, "Merge"), result)

    def test_skip_ci_without_merge_pr_is_ignored(self):
        self.write_state(self.done(), header=["skip-ci: true"])
        code, result = self.run_script("--after", "test-plan")
        self.assertEqual((code, result["next"]), (0, "Wait for CI"), result)

    def test_correctness_stage_reads_the_correctness_runner(self):
        self.write_state({"implement": "done", "simplify-commit": self.head[:7], "pr": "7"}, header=["active-stage: correctness-review"])
        runner_state = self.repo / ".notes/go-correctness-review-state.json"
        runner_state.write_text(json.dumps({"phase": "failed", "run_id": "0b6e4c2a-5d1f-4e8b-9a3c-7f2d1e6b8a40", "error": "seeded"}))
        self.addCleanup(runner_state.unlink, missing_ok=True)
        code, result = self.run_script()
        self.assertEqual((code, result["next"], result["substep"]), (0, "Correctness review", "inspect-failure"), result)
        self.assertIn("seeded", result["reason"])

    def test_ci_repair_ancestry_is_read_from_git(self):
        self.write_state({"implement": "done", "simplify-commit": self.head[:7], "pr": "7", "ci-started": self.old[:7]})
        state = (self.repo / ".notes/go-state.md").read_text().replace("plan: brief", "plan: brief\nactive-stage: wait-for-ci\nnext-action: watch-ci")
        (self.repo / ".notes/go-state.md").write_text(state)
        code, result = self.run_script()
        self.assertEqual((code, result["substep"]), (0, "repairs-bookkeeping"), result)

    def test_veria_step_ancestry_is_read_from_git(self):
        old = self.old[:7]
        entries = {"implement": "done", "simplify-commit": self.head[:7], "pr": "7", "reviewhog-requested": "skipped", "review-code": old, "reviews-addressed": old, "final-simplify": old, "correctness-review": old, "correctness-fix-review": old, "ci-started": old}
        self.write_state(entries, header=["active-stage: veria-review", "next-action: address-veria"])
        code, result = self.run_script()
        self.assertEqual((code, result["next"], result["substep"]), (0, "Veria review", "bookkeeping"), result)

    def test_sync_branch_rewrite_is_read_from_git(self):
        self.git("checkout", "-qb", "rewritten", self.old)
        self.addCleanup(self.git, "branch", "-qD", "rewritten")
        self.addCleanup(self.git, "checkout", "-qf", "feature")
        self.commit("two again")
        entries = {"implement": "done", "simplify-commit": self.head[:7], "pr": "7", "reviewhog-requested": "skipped"}
        for sync_from, expected in ((f"{self.head} origin/main", ("Sync branch", "finish-or-undo")), (f"{self.old} origin/main", ("Review", None)), ("f" * 40, ("Review", None)), ("junk", ("Review", None))):
            with self.subTest(sync_from=sync_from):
                self.write_state(entries, branch="rewritten", header=["active-stage: sync-branch", f"sync-from: {sync_from}"])
                code, result = self.run_script()
                self.assertEqual((code, result["next"], result["substep"]), (0, *expected), result)

    def test_rebase_in_progress_exits_1(self):
        marker = self.repo / ".git/rebase-merge"
        marker.mkdir()
        self.addCleanup(marker.rmdir)
        self.git("checkout", "-q", "--detach")
        self.addCleanup(self.git, "checkout", "-q", "feature")
        for stage in ("sync-branch", "review-code"):
            with self.subTest(stage=stage):
                self.write_state({"implement": "done"}, header=[f"active-stage: {stage}"])
                code, result = self.run_script()
                self.assertEqual(code, 1)
                self.assertIn("git rebase --abort", result["error"])

    def test_after_veria_review_is_accepted(self):
        self.write_state({key: value for key, value in self.done().items() if key != "test-plan"})
        code, result = self.run_script("--after", "veria-review")
        self.assertEqual((code, result["next"]), (0, "Test plan"), result)

    def test_unreadable_veria_step_ancestry_exits_1(self):
        self.break_ancestry("veria-review", "address-veria")
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.repo)
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = go_position.main([])
        self.assertEqual(code, 1)
        self.assertIn("ancestor", json.loads(output.getvalue())["error"])

    def test_veria_stage_without_address_veria_does_not_read_ancestry(self):
        self.break_ancestry("veria-review", "watch-ci")
        self.assertFalse(go_position.gather(self.repo)["ci_started_is_ancestor"])

    def test_no_active_stage_does_not_read_ancestry(self):
        self.break_ancestry(None, None)
        self.assertFalse(go_position.gather(self.repo)["ci_started_is_ancestor"])

    def test_after_does_not_read_veria_step_ancestry(self):
        self.break_ancestry("veria-review", "address-veria")
        self.assertFalse(go_position.gather(self.repo, after="ci")["ci_started_is_ancestor"])

    def test_unreadable_ci_started_ancestry_exits_1(self):
        self.break_ancestry()
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.repo)
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = go_position.main([])
        self.assertEqual(code, 1)
        self.assertIn("ancestor", json.loads(output.getvalue())["error"])

    def test_signed_log_output_does_not_change_head(self):
        real_git = go_position.git

        def signing_git(root, *args):
            # git log prints a signature line ahead of the format under log.showSignature unless told not to.
            output = real_git(root, *args)
            if args[0] == "log" and "--no-show-signature" not in args:
                return b"No signature\n" + output
            return output

        go_position.git = signing_git
        self.addCleanup(setattr, go_position, "git", real_git)
        self.write_state({"implement": "done"})
        self.assertEqual(go_position.gather(self.repo)["head"], self.head)

    def test_after_does_not_read_ancestry(self):
        self.break_ancestry()
        self.assertFalse(go_position.gather(self.repo, after="wait-for-ci")["ci_started_is_ancestor"])

    def break_ancestry(self, stage="wait-for-ci", action="watch-ci"):
        missing = "f" * 40
        header = [f"{name}: {value}" for name, value in (("active-stage", stage), ("next-action", action)) if value is not None]
        state = "\n".join(["# /go state", "branch: feature", "plan: brief", *header, "", "- implement: done", f"- ci-started: {self.old[:7]}", ""])
        (self.repo / ".notes/go-state.md").write_text(state)
        real_git = go_position.subprocess.run

        def fake_run(command, *args, **kwargs):
            if "--is-ancestor" in command:
                return real_git(["git", "-C", str(self.repo), "merge-base", "--is-ancestor", missing, "HEAD"], *args, **kwargs)
            return real_git(command, *args, **kwargs)

        go_position.subprocess.run = fake_run
        self.addCleanup(setattr, go_position.subprocess, "run", real_git)


if __name__ == "__main__":
    unittest.main()
