import datetime as dt
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "claude-interventions"
LOADER = importlib.machinery.SourceFileLoader("claude_interventions", str(SCRIPT))
SPEC = importlib.util.spec_from_loader("claude_interventions", LOADER)
report = importlib.util.module_from_spec(SPEC)
LOADER.exec_module(report)

BROADCAST = "Everyone, please read the new release notes before you go on with your task."


class YesNoQuestionTest(unittest.TestCase):
    def test_yes_no_questions(self):
        for reply in (
            "Done. Want me to push it?",
            "All tests pass.\n\n**Should I open a PR?**",
            "I found two bugs. And should I fix both?",
        ):
            with self.subTest(reply):
                self.assertTrue(report.ends_in_yes_no_question(reply))

    def test_other_endings(self):
        for reply in (
            "",
            "Done.",
            "Which option do you want?",
            "Should I push it, or wait?",
            "Should I push it? I would wait for CI first.",
        ):
            with self.subTest(reply):
                self.assertFalse(report.ends_in_yes_no_question(reply))


class ChangeTest(unittest.TestCase):
    def test_change(self):
        for now, before, style, expected in (
            (2, 1, "{:,}", "+100%"),
            (0, 2, "{:,}", "-100%"),
            (2, 0, "{:,}", "n/a"),
            (0, 0, "{:,}", "n/a"),
            (None, 2, "{:,}", "n/a"),
            (2, None, "{:,}", "n/a"),
            (3.0, 2.0, "{:.1f}", "+50%"),
            (3.0, 0.0, "{:.1f}", "n/a"),
            (0.5, 0.0, report.SHARE, "+50.0 pts"),
            (0.0, 0.5, report.SHARE, "-50.0 pts"),
            (0.0, 0.0, report.SHARE, "+0.0 pts"),
            (None, 0.0, report.SHARE, "n/a"),
            (0.5, None, report.SHARE, "n/a"),
        ):
            with self.subTest(now=now, before=before, style=style):
                self.assertEqual(report.change(now, before, style), expected)


class ReportTest(unittest.TestCase):
    """Runs the script on an invented home directory with a stub gh."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name)
        self.ids = 0
        self.stub_gh("echo 2")

    def stub_gh(self, body):
        gh = self.home / "bin" / "gh"
        gh.parent.mkdir(exist_ok=True)
        gh.write_text(f"#!/bin/sh\n{body}\n")
        gh.chmod(0o755)

    def entry(self, session, day, kind, content, **fields):
        self.ids += 1
        return {
            "type": kind,
            "uuid": f"id-{self.ids}",
            "sessionId": session,
            "timestamp": f"2026-03-{day:02}T12:00:{self.ids % 60:02}.000Z",
            "entrypoint": "cli",
            "message": {"content": content},
            **fields,
        }

    def typed(self, session, day, text, **fields):
        return self.entry(session, day, "user", text, **{"origin": {"kind": "human"}, **fields})

    def reply(self, session, day, text):
        return self.entry(session, day, "assistant", [{"type": "text", "text": text}])

    def question(self, session, day):
        tool = f"tool-{self.ids}"
        return [
            self.entry(session, day, "assistant", [{"type": "tool_use", "id": tool, "name": "AskUserQuestion", "input": {}}]),
            self.entry(session, day, "user", [{"type": "tool_result", "tool_use_id": tool, "content": "A"}]),
        ]

    def write(self, name, entries, account=".claude", project="-example-repo"):
        path = self.home / account / "projects" / project / f"{name}.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("".join(json.dumps(e, separators=(",", ":")) + "\n" for e in entries))

    def log(self, *rows):
        path = self.home / ".local/state/permission-prompts/prompts.jsonl"
        path.parent.mkdir(parents=True)
        path.write_text("".join(json.dumps(row) + "\n" for row in rows) + "{broken\n")

    def run_report(self):
        env = {k: v for k, v in os.environ.items() if k != "PERMISSION_PROMPT_LOG"}
        env.update(HOME=str(self.home), PATH=f"{self.home}/bin:{env['PATH']}", TZ="UTC")
        result = subprocess.run(
            [str(SCRIPT), "--since", "2026-03-10", "--until", "2026-03-17"], env=env, capture_output=True, text=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def row(self, output, name):
        line = next(line for line in output.splitlines() if line.strip().startswith(name))
        return line.strip()[len(name) :].split()

    def test_counts_follow_ups_by_kind_against_the_week_before(self):
        self.write(
            "a",
            [
                self.typed("a", 11, "Build the parser"),
                self.reply("a", 11, "Built. Want me to push it?"),
                self.typed("a", 11, "Yes."),
                self.reply("a", 11, "Pushed."),
                self.typed("a", 12, "tl;dr"),
                *self.question("a", 12),
            ],
        )
        self.write("b", [self.typed("b", 4, "Fix the bug"), self.typed("b", 4, "Also add a test")])
        output = self.run_report()
        self.assertEqual(self.row(output, "Typed follow-ups"), ["2", "1", "+100%"])
        self.assertEqual(self.row(output, "per merged PR"), ["1.0", "0.5", "+100%"])
        self.assertEqual(self.row(output, "After a yes/no question")[:2], ["1", "0"])
        self.assertEqual(self.row(output, "Plain yes replies")[:2], ["1", "0"])
        self.assertEqual(self.row(output, "TL;DR requests")[:2], ["1", "0"])
        self.assertEqual(self.row(output, "Question prompts")[:2], ["1", "0"])
        self.assertIn("cloud agent", output)

    def test_leaves_out_messages_nobody_typed(self):
        def session(name, *entries):
            return [self.typed(name, 10, "Start"), *entries]

        command = "<command-name>/go</command-name>"
        self.write("a", session("a", self.typed("a", 11, command), self.typed("a", 11, "Switchboard: check passed"), self.typed("a", 11, "Reply with the single word ok.")))
        self.write("b", session("b", self.typed("b", 11, "From a script", entrypoint="sdk-cli")))
        self.write("c", session("c", self.typed("c", 11, "Subagent prompt", isSidechain=True)))
        self.write("d", session("d", self.typed("d", 11, "Scratch review")), project="-example-docket-scratch-1")
        for name in ("e", "f", "g"):
            self.write(name, session(name, self.typed(name, 11, BROADCAST)))
        self.assertEqual(self.row(self.run_report(), "Typed follow-ups")[0], "0")

    def test_counts_an_answer_through_switchboard_as_a_question_only(self):
        answer = 'Answer to your question "Which color?": Blue'
        self.write("a", [self.typed("a", 11, "Start"), *self.question("a", 11), self.typed("a", 11, answer)])
        output = self.run_report()
        self.assertEqual(self.row(output, "Typed follow-ups")[0], "0")
        self.assertEqual(self.row(output, "Question prompts")[0], "1")

    def test_a_message_from_another_session_only_counts_as_an_opening_prompt(self):
        def peer(text):
            return self.entry("a", 11, "user", text, origin={"kind": "peer"})

        self.write("a", [peer("Build the parser"), self.typed("a", 11, "Go on"), peer("The other task is done")])
        self.assertEqual(self.row(self.run_report(), "Typed follow-ups")[0], "1")

    def test_counts_messages_typed_while_claude_works(self):
        def queued(text, origin):
            attachment = {"type": "queued_command", "prompt": text, "origin": {"kind": origin}}
            return self.entry("a", 11, "attachment", None, attachment=attachment)

        self.write(
            "a",
            [self.typed("a", 11, "Start"), queued("Also fix the docs", "human"), queued("Done", "task-notification")],
        )
        self.assertEqual(self.row(self.run_report(), "Typed follow-ups")[0], "1")

    def test_counts_repeats_that_are_short_or_reach_two_sessions(self):
        for names, text in (("ab", BROADCAST), ("cde", "Yes.")):
            for name in names:
                self.write(name, [self.typed(name, 11, "Start"), self.typed(name, 11, text)])
        self.assertEqual(self.row(self.run_report(), "Typed follow-ups")[0], "5")

    def test_a_question_belongs_to_the_first_message_typed_after_it(self):
        def tool():
            return self.entry("a", 11, "assistant", [{"type": "tool_use", "id": "t", "name": "Bash", "input": {}}])

        def queued(text, origin="human"):
            attachment = {"type": "queued_command", "prompt": text, "origin": {"kind": origin}}
            return self.entry("a", 11, "attachment", None, attachment=attachment)

        def typed(text, **fields):
            return self.typed("a", 11, text, **fields)

        def asked():
            return self.reply("a", 11, "Built. Want me to push it?")

        command = "<command-name>/go</command-name>"
        cases = {
            "one answer": (lambda: [asked(), typed("Yes.")], 1),
            "a second message": (lambda: [asked(), typed("Yes."), typed("And the docs")], 1),
            "a second message after a tool call": (lambda: [asked(), typed("Yes."), tool(), queued("And the docs")], 1),
            "a queued answer": (lambda: [asked(), tool(), queued("Yes."), typed("And the docs")], 1),
            "a slash command answers": (lambda: [asked(), typed(command), typed("And the docs")], 0),
            "an automated message does not answer": (lambda: [asked(), typed("Switchboard: passed"), typed("Yes.")], 1),
            "a blank message does not answer": (lambda: [asked(), typed(""), typed("Yes.")], 1),
            "a broadcast does not answer": (lambda: [asked(), typed(BROADCAST), typed("Yes.")], 1),
            "a queued message from another session does not answer": (
                lambda: [asked(), queued("Done", "peer"), typed("Yes.")],
                1,
            ),
            "another session does not answer": (lambda: [asked(), typed("Done", origin={"kind": "peer"}), typed("Yes.")], 1),
            "a new question": (lambda: [asked(), typed("Yes."), asked(), typed("No.")], 2),
            "a new statement": (lambda: [asked(), self.reply("a", 11, "Pushed."), typed("Thanks")], 0),
        }
        for other in ("b", "c"):
            self.write(other, [self.typed(other, 10, "Start"), self.typed(other, 11, BROADCAST)])
        for name, (entries, expected) in cases.items():
            with self.subTest(name):
                self.write("a", [self.typed("a", 10, "Start"), *entries()])
                self.assertEqual(self.row(self.run_report(), "After a yes/no question")[0], str(expected))

    def test_counts_messages_typed_from_a_phone(self):
        remote = {"entrypoint": "remote-control"}
        self.write("a", [self.typed("a", 11, "Start", **remote), self.typed("a", 11, "Go on", **remote)])
        self.assertEqual(self.row(self.run_report(), "Typed follow-ups")[0], "1")

    def test_counts_messages_that_only_start_alike(self):
        for name in ("a", "b", "c"):
            text = f"I posted it here, so please watch for a reply: https://example.com/{name}"
            self.write(name, [self.typed(name, 11, "Start"), self.typed(name, 11, text)])
        self.assertEqual(self.row(self.run_report(), "Typed follow-ups")[0], "3")

    def test_counts_a_transcript_copied_to_another_account_once(self):
        entries = [self.typed("a", 11, "Start"), self.typed("a", 11, "Go on")]
        self.write("a", entries)
        self.write("a", entries, account=".claude-other")
        self.assertEqual(self.row(self.run_report(), "Typed follow-ups")[0], "1")

    def test_first_message_of_the_period_is_a_follow_up_in_an_older_session(self):
        self.write("a", [self.typed("a", 1, "Start"), self.typed("a", 11, "Go on")])
        self.assertEqual(self.row(self.run_report(), "Typed follow-ups")[0], "1")

    def test_asks_github_for_the_prs_of_each_period(self):
        self.stub_gh(
            """case "$*" in
*author:@me*merged:2026-03-10T00:00:00Z..2026-03-16T23:59:59Z*) echo 4 ;;
*author:@me*merged:2026-03-03T00:00:00Z..2026-03-09T23:59:59Z*) echo 2 ;;
*) exit 1 ;;
esac"""
        )
        self.assertEqual(self.row(self.run_report(), "Merged PRs"), ["4", "2", "+100%"])

    def test_unreadable_log_is_not_an_empty_log(self):
        (self.home / ".local/state/permission-prompts/prompts.jsonl").mkdir(parents=True)
        output = self.run_report()
        self.assertEqual(self.row(output, "Permission prompts"), ["n/a", "n/a", "n/a"])
        self.assertIn("could not be read", output)
        self.assertNotIn("No permission prompt is recorded yet", output)

    def test_unknown_numbers_are_not_zero(self):
        self.stub_gh("exit 1")
        output = self.run_report()
        self.assertEqual(self.row(output, "Permission prompts"), ["n/a", "n/a", "n/a"])
        self.assertEqual(self.row(output, "Merged PRs"), ["n/a", "n/a", "n/a"])
        self.assertIn("No permission prompt is recorded yet", output)

    def test_groups_permission_prompts_and_marks_the_time_before_the_log(self):
        def prompt(second, **fields):
            return {"ts": f"2026-03-12T00:00:{second:02}Z", "repo": "example-org/app", "tool": "Bash", **fields}

        self.log(prompt(1, program="git"), prompt(2, program="git"), prompt(3, tool="Write", repo=""))
        output = self.run_report()
        self.assertEqual(self.row(output, "Permission prompts"), ["3", "n/a", "n/a"])
        self.assertEqual(self.row(output, "Bash git"), ["2", "n/a"])
        self.assertEqual(self.row(output, "example-org/app"), ["2", "n/a"])
        self.assertEqual(self.row(output, "(no GitHub repo)"), ["1", "n/a"])
        self.assertIn("log starts at 2026-03-12", output)


    def test_does_not_compare_against_a_partly_logged_period(self):
        row = {"repo": "example-org/app", "tool": "Write"}
        self.log({"ts": "2026-03-05T00:00:00Z", **row}, {"ts": "2026-03-12T00:00:00Z", **row})
        self.assertEqual(self.row(self.run_report(), "Permission prompts"), ["1", "n/a", "n/a"])

    def test_compares_two_logged_periods(self):
        row = {"repo": "example-org/app", "tool": "Write"}
        self.log(*({"ts": f"2026-03-{day}T00:00:00Z", **row} for day in ("01", "05", "11", "12")))
        self.assertEqual(self.row(self.run_report(), "Permission prompts"), ["2", "1", "+100%"])

    def test_a_logged_week_without_prompts_is_zero(self):
        row = {"repo": "example-org/app", "tool": "Write"}
        self.log(*({"ts": f"2026-03-{day}T00:00:00Z", **row} for day in ("01", "05")))
        self.assertEqual(self.row(self.run_report(), "Permission prompts"), ["0", "1", "-100%"])


class PeriodTest(unittest.TestCase):
    def test_defaults_to_seven_days(self):
        args = report.parse_args(["--until", "2026-03-17"])
        self.assertEqual(args.until - args.since, dt.timedelta(days=7))


if __name__ == "__main__":
    unittest.main()
