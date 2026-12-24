"""Tests for bin/finish-paused-prs. Every sb call goes to a fake."""

import contextlib
import datetime as dt
import importlib.machinery
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "finish-paused-prs"
LOADER = importlib.machinery.SourceFileLoader("finish_paused_prs", str(SCRIPT))
SPEC = importlib.util.spec_from_loader("finish_paused_prs", LOADER)
script = importlib.util.module_from_spec(SPEC)
LOADER.exec_module(script)

NIGHT = dt.datetime(2026, 12, 23, 20, 0)
PAUSED = NIGHT - dt.timedelta(days=2)
RELEASED = NIGHT - dt.timedelta(hours=3)


def ms(time):
    return int(time.timestamp() * 1000)


def note(text="finish", by="you", time=RELEASED, **extra):
    return {"id": "n1", "text": text, "by": by, "t": ms(time), **extra}


class FakeSwitchboard:
    def __init__(self):
        self.sessions = []
        self.usage = [self.account()]
        self.resumed = []
        self.fail = {}
        self.timeouts = {}
        self.state_after_resume = "working"

    @staticmethod
    def account(folder="/accounts/max", percent=10, checked=NIGHT, kind="weekly_all"):
        return {
            "name": Path(folder).name,
            "folder": folder,
            "checked": ms(checked),
            "limits": [{"kind": kind, "percent": percent}, {"kind": "weekly_scoped", "percent": 99}],
        }

    def add(self, session_id, notes=None, **extra):
        session = {
            "id": session_id,
            "name": session_id,
            "agent": "claude",
            "account": "/accounts/max",
            "state": "waiting",
            "markedDone": False,
            "permissionMode": "auto",
            "openPrompt": False,
            "cards": [],
            "notes": [note()] if notes is None else notes,
            "pause": {"by": "you", "since": ms(PAUSED)},
            "pr": {"state": "OPEN", "repo": "o/r", "number": 1},
            **extra,
        }
        self.sessions.append(session)
        return session

    def run(self, command, timeout=None, **_):
        name, *args = command[1:]
        self.timeouts[name] = timeout
        if name in self.fail:
            failure = self.fail[name]
            if isinstance(failure, Exception):
                raise failure
            return subprocess.CompletedProcess(command, 1, "", failure)
        output = ""
        if name == "ls":
            output = json.dumps(self.sessions)
        elif name == "usage":
            output = json.dumps(self.usage)
        else:
            session = next(s for s in self.sessions if s["id"] == args[0])
            if name == "resume":
                session["pause"] = None
                session["state"] = self.state_after_resume
                self.resumed.append((args[0], args[args.index("--message") + 1]))
            elif name == "note":
                session["notes"] = [n for n in session["notes"] if n["id"] != args[args.index("--rm") + 1]]
        return subprocess.CompletedProcess(command, 0, output, "")


class FinishPausedPRsTest(unittest.TestCase):
    def setUp(self):
        self.board = FakeSwitchboard()
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.state_dir = Path(folder.name) / "state"
        patcher = mock.patch.object(script.subprocess, "run", side_effect=self.board.run)
        patcher.start()
        self.addCleanup(patcher.stop)

    def run_script(self, *args, now=NIGHT):
        self.err = io.StringIO()
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(self.err):
            self.status = script.main(list(args), now=now, state_dir=self.state_dir)
        return out.getvalue()

    def resumed(self):
        return [session_id for session_id, _ in self.board.resumed]

    def test_resumes_a_released_session_without_letting_go_merge(self):
        other = note("check the docs", id="n0")
        session = self.board.add("a", [other, note()])
        output = self.run_script()
        self.assertEqual(self.board.resumed, [("a", "/go --unattended")])
        self.assertEqual(self.board.timeouts["resume"], script.RESUME_TIMEOUT)
        self.assertEqual(session["notes"], [other])
        self.assertEqual(self.status, 0)
        self.assertEqual(output.splitlines()[-1], "Started 1, skipped 0")

    def test_ignores_a_session_without_a_release_from_the_user(self):
        cases = {
            "no note": [],
            "another note": [note("finish the docs")],
            "written by claude": [note(by="claude")],
            "a to-do": [note(kind="todo")],
            "older than the pause": [note(time=PAUSED - dt.timedelta(minutes=1))],
        }
        for name, notes in cases.items():
            self.board.add(name, notes)
        self.board.add("not paused", pause=None)
        self.assertEqual(self.run_script(), "Started 0, skipped 0\n")
        self.assertEqual(self.resumed(), [])

    def test_accepts_the_note_in_any_case_with_spaces(self):
        self.board.add("a", [note(" Finish ", kind="note")])
        self.run_script()
        self.assertEqual(self.resumed(), ["a"])

    def test_skips_a_released_session_that_go_cannot_finish(self):
        cases = {
            "codex": {"agent": "codex"},
            "remote": {"host": "devbox"},
            "done": {"markedDone": True},
            "manual mode": {"permissionMode": "default"},
            "unknown mode": {"permissionMode": None},
            "open prompt": {"openPrompt": True},
            "open card": {"cards": [{}]},
            "held message": {"heldMessages": 1},
            "no pr": {"pr": None},
            "merged": {"pr": {"state": "MERGED", "repo": "o/r", "number": 2}},
            "no account": {"account": None},
            "unlisted account": {"account": "/accounts/other"},
        }
        for name, extra in cases.items():
            self.board.add(name, **extra)
        output = self.run_script()
        self.assertEqual(self.resumed(), [])
        for name in cases:
            self.assertIn(f"Skipped {name}", output)

    def test_skips_an_account_whose_weekly_usage_is_high_or_unknown(self):
        account = FakeSwitchboard.account
        no_check = account()
        del no_check["checked"]
        before_reset, after_reset = account(percent=80), account(percent=80)
        before_reset["limits"][0]["resetsAt"] = ms(NIGHT + dt.timedelta(hours=1))
        after_reset["limits"][0]["resetsAt"] = ms(NIGHT - dt.timedelta(hours=1))
        cases = {
            "at the limit": (account(percent=80), []),
            "at the limit before the reset": (before_reset, []),
            "at the limit in a reading from before the reset": (after_reset, ["a"]),
            "below the limit": (account(percent=79), ["a"]),
            "old reading": (account(checked=NIGHT - dt.timedelta(hours=3)), []),
            "no reading time": (no_check, []),
            "no weekly limit": (account(kind="session"), []),
        }
        for name, (row, expected) in cases.items():
            with self.subTest(name):
                self.assertEqual(self.picks([row]), expected)

    def test_skips_an_account_until_its_five_hour_limit_resets(self):
        hour = dt.timedelta(hours=1)
        cases = [
            ({"percent": 100, "resetsAt": ms(NIGHT + hour)}, []),
            ({"percent": 100}, []),
            ({"percent": 100, "resetsAt": ms(NIGHT - hour)}, ["a"]),
            ({"percent": 99, "resetsAt": ms(NIGHT + hour)}, ["a"]),
        ]
        for limit, expected in cases:
            with self.subTest(limit):
                row = FakeSwitchboard.account()
                row["limits"].insert(0, {"kind": "session", **limit})
                self.assertEqual(self.picks([row]), expected)

    def test_each_limit_flag_replaces_its_default(self):
        cases = [
            (["--max-running", "1"], ["a"]),
            (["--max-running", "3"], ["a", "b", "c"]),
            (["--max-per-night", "1"], ["a"]),
            (["--max-weekly-percent", "10"], []),
            (["--hours", "9-17"], []),
        ]
        for args, expected in cases:
            with self.subTest(args):
                self.setUp()
                for name in "abc":
                    self.board.add(name)
                self.run_script(*args)
                self.assertEqual(self.resumed(), expected)

    def picks(self, usage):
        board = FakeSwitchboard()
        options = script.parse_args([])
        return [s["id"] for s in script.plan([board.add("a")], usage, {}, NIGHT, options)[0]]

    def test_starts_the_oldest_release_first_up_to_the_running_limit(self):
        for name, hours in (("newest", 1), ("oldest", 9), ("middle", 5)):
            self.board.add(name, [note(time=NIGHT - dt.timedelta(hours=hours))])
        output = self.run_script()
        self.assertEqual(self.resumed(), ["oldest", "middle"])
        self.assertIn("Skipped newest (o/r#1): 2 sessions that this script started are running", output)

    def test_a_later_run_counts_the_sessions_that_still_run(self):
        for name in "abc":
            self.board.add(name)
        self.run_script()
        self.board.sessions[0]["state"] = "waiting"
        self.run_script(now=NIGHT + dt.timedelta(hours=1))
        self.assertEqual(self.resumed(), ["a", "b"])
        self.board.sessions[0]["state"] = "ready_to_merge"
        self.run_script(now=NIGHT + dt.timedelta(hours=2))
        self.assertEqual(self.resumed(), ["a", "b", "c"])

    def test_one_run_keeps_the_limit_while_the_old_state_shows(self):
        for state in ("needs_you", "stale", "ready_to_merge", "ready_for_review"):
            with self.subTest(state):
                self.setUp()
                self.board.state_after_resume = state
                for name in "abc":
                    self.board.add(name)
                self.run_script()
                self.assertEqual(self.resumed(), ["a", "b"])

    def test_a_resume_that_timed_out_takes_a_slot(self):
        for name in "abc":
            self.board.add(name)
        self.board.fail["resume"] = subprocess.TimeoutExpired("sb", 330)
        output = self.run_script()
        self.assertEqual(self.err.getvalue().count("Could not resume"), 2)
        self.assertIn("Skipped c (o/r#1): 2 sessions that this script started are running", output)

    def test_a_failed_resume_takes_a_slot_only_when_the_session_may_have_started(self):
        refused, timed_out = "the folder is gone", subprocess.TimeoutExpired("sb", script.RESUME_TIMEOUT)
        ended = {"pause": None, "live": False}
        live = {"pause": None, "live": True}
        cases = [
            ("refused, still paused", refused, {}, ["c"]),
            ("refused, pause ended, needs you", refused, {**ended, "state": "needs_you"}, ["c"]),
            ("refused, pause ended, checks run", refused, {**ended, "state": "waiting"}, ["c"]),
            ("refused, pause ended, a wait", refused, {**ended, "state": "ready_for_review", "waits": [{}]}, ["c"]),
            ("refused, already working", refused, {**live, "state": "working"}, []),
            ("refused, already live, old state shows", refused, {**live, "state": "needs_you"}, []),
            ("timed out, still paused", timed_out, {}, []),
            ("timed out, old state shows", timed_out, {**ended, "state": "needs_you"}, []),
            ("timed out, and it works", timed_out, {**live, "state": "working"}, []),
        ]
        for name, failure, after, expected in cases:
            with self.subTest(name):
                self.setUp()
                for session_id in "abc":
                    self.board.add(session_id)

                def run(command, **kwargs):
                    if command[1] == "resume" and command[2] in "ab":
                        next(s for s in self.board.sessions if s["id"] == command[2]).update(after)
                        if isinstance(failure, Exception):
                            raise failure
                        return subprocess.CompletedProcess(command, 1, "", failure)
                    return self.board.run(command, **kwargs)

                with mock.patch.object(script.subprocess, "run", side_effect=run):
                    self.run_script()
                self.assertEqual(self.err.getvalue().count("Could not resume"), 2)
                self.assertEqual(self.resumed(), expected)

    def test_a_refused_attempt_takes_no_slot_in_a_later_run(self):
        hour_ago = NIGHT - dt.timedelta(hours=1)
        for live in (False, True):
            session = {"id": "a", "state": "waiting", "live": live}
            with self.subTest(live=live):
                self.assertFalse(script.takes_slot(session, {("a", hour_ago): True}, NIGHT))
                self.assertTrue(script.takes_slot(session, {("a", hour_ago): False}, NIGHT))

    def test_a_refused_attempt_counts_once_toward_the_nightly_limit(self):
        for name in "abcde":
            self.board.add(name)
        self.board.fail["resume"] = "the folder is gone"
        self.run_script()
        self.assertEqual(self.err.getvalue().count("Could not resume"), 4)

    def test_the_script_stops_waiting_before_sb_gives_up(self):
        sb_resume_timeout = 300
        self.assertLess(script.RESUME_TIMEOUT, sb_resume_timeout)

    def test_which_sessions_take_a_slot(self):
        hour, day = dt.timedelta(hours=1), dt.timedelta(hours=25)
        cases = [
            ({"state": "working"}, hour, True),
            ({"state": "working"}, day, True),
            ({"state": "waiting"}, hour, True),
            ({"state": "waiting"}, day, False),
            ({"state": "a new state"}, hour, True),
            ({"state": "needs_you"}, hour, False),
            ({"state": "needs_you", "backgroundJobs": 1}, hour, True),
            ({"state": "needs_you", "backgroundJobs": 1}, day, False),
            ({"state": "ready_to_merge", "subagents": 1}, hour, True),
            ({"state": "ready_for_review", "waits": []}, hour, False),
            ({"state": "ready_for_review", "waits": [{}]}, hour, True),
            ({"state": "ready_for_review", "backgroundJobs": 1}, hour, True),
            ({"state": "can_continue"}, hour, False),
            ({"state": "can_continue", "subagents": 1}, hour, True),
            ({"state": "working", "pause": {"since": 0}}, hour, False),
            ({"state": "working", "markedDone": True}, hour, False),
        ]
        for extra, age, expected in cases:
            with self.subTest(extra=extra, age=age):
                session = {"id": "a", **extra}
                self.assertEqual(script.takes_slot(session, {("a", NIGHT - age): False}, NIGHT), expected)
                self.assertFalse(script.takes_slot(session, {}, NIGHT))

    def test_the_latest_attempt_decides_whether_a_session_takes_a_slot(self):
        for state, latest in (("waiting", dt.timedelta(hours=1)), ("needs_you", dt.timedelta())):
            with self.subTest(state):
                attempts = {("a", NIGHT - dt.timedelta(hours=25)): False, ("a", NIGHT - latest): False}
                self.assertTrue(script.takes_slot({"id": "a", "state": state}, attempts, NIGHT))

    def test_the_nightly_limit_spans_midnight_and_resets_the_next_evening(self):
        for name in "abcdef":
            self.board.add(name)
        times = [NIGHT, NIGHT + dt.timedelta(hours=3), dt.datetime(2026, 12, 24, 4, 59)]
        for time in times:
            self.board.usage = [FakeSwitchboard.account(checked=time)]
            self.run_script(now=time)
            for session in self.board.sessions:
                if not session["pause"]:
                    session["state"] = "ready_to_merge"
        self.assertEqual(self.resumed(), list("abcd"))
        evening = dt.datetime(2026, 12, 24, 18, 0)
        self.board.usage = [FakeSwitchboard.account(checked=evening)]
        self.run_script(now=evening)
        self.assertEqual(self.resumed(), list("abcdef"))

    def test_does_nothing_outside_the_hours(self):
        self.board.add("a")
        for hour, runs in ((17, False), (5, False), (18, True), (4, True)):
            with self.subTest(hour):
                self.assertEqual(script.in_hours(NIGHT.replace(hour=hour), (18, 5)), runs)
        self.assertFalse(script.in_hours(NIGHT.replace(hour=5), (1, 5)))
        self.assertTrue(script.in_hours(NIGHT.replace(hour=1), (1, 5)))
        self.run_script(now=NIGHT.replace(hour=12))
        self.assertEqual(self.resumed(), [])

    def test_rejects_hours_that_name_no_window(self):
        for text in ("18", "18-18", "18-24", "a-b", "1-2-3"):
            with self.subTest(text), self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                script.parse_args(["--hours", text])

    def test_dry_run_changes_nothing_at_any_hour(self):
        session = self.board.add("a")
        output = self.run_script("--dry-run")
        self.assertIn("Would resume a (o/r#1)", output)
        self.assertEqual(self.resumed(), [])
        self.assertEqual(len(session["notes"]), 1)
        self.assertFalse((self.state_dir / "attempts.jsonl").exists())
        self.board.usage = [FakeSwitchboard.account(checked=NIGHT.replace(hour=12))]
        self.assertIn("Would resume a", self.run_script("--dry-run", now=NIGHT.replace(hour=12)))

    def test_a_failed_resume_is_tried_once_a_night_and_does_not_block_the_next(self):
        self.board.add("a")
        self.board.fail["resume"] = "the folder is gone"
        self.run_script()
        self.assertEqual(self.status, 1)
        self.assertIn("the folder is gone", self.err.getvalue())
        self.board.fail.clear()
        self.board.add("b")
        output = self.run_script(now=NIGHT + dt.timedelta(hours=1))
        self.assertEqual(self.resumed(), ["b"])
        self.assertIn("Skipped a (o/r#1): it was already tried tonight", output)

    def test_a_resume_that_times_out_is_not_repeated(self):
        self.board.add("a")
        self.board.fail["resume"] = subprocess.TimeoutExpired("sb", 330)
        self.run_script()
        self.assertEqual(self.status, 1)
        self.board.fail.clear()
        self.run_script()
        self.assertEqual(self.resumed(), [])

    def test_leaves_a_session_that_the_user_resumed_during_the_run(self):
        self.board.add("a")
        second = self.board.add("b")
        resume = self.board.run

        def run(command, **kwargs):
            if command[1] == "resume":
                second["pause"] = None
            return resume(command, **kwargs)

        with mock.patch.object(script.subprocess, "run", side_effect=run):
            self.run_script()
        self.assertEqual(self.resumed(), ["a"])

    def test_a_note_that_stays_does_not_release_the_next_pause(self):
        session = self.board.add("a")
        self.board.fail["note"] = "sbd is busy"
        self.run_script()
        self.assertEqual(self.status, 0)
        self.assertEqual(len(session["notes"]), 1)
        later = NIGHT + dt.timedelta(days=1)
        session["pause"] = {"by": "you", "since": ms(NIGHT + dt.timedelta(hours=8))}
        self.board.usage = [FakeSwitchboard.account(checked=later)]
        self.run_script(now=later)
        self.assertEqual(self.resumed(), ["a"])

    def test_stops_when_it_cannot_read_what_it_needs(self):
        self.board.add("a")
        for name, failure in (("ls", "no sbd"), ("usage", "no sbd"), ("ls", OSError("no sb"))):
            with self.subTest(name=name, failure=failure):
                self.board.fail = {name: failure}
                self.run_script()
                self.assertEqual(self.status, 1)
        self.board.fail = {}
        (self.state_dir / "attempts.jsonl").write_text('{"session": "a"\n')
        self.run_script()
        self.assertEqual(self.status, 1)
        self.assertEqual(self.resumed(), [])

    def test_only_one_run_acts_at_a_time(self):
        self.board.add("a")
        self.state_dir.mkdir(parents=True)
        with (self.state_dir / "lock").open("w") as lock:
            script.fcntl.flock(lock, script.fcntl.LOCK_EX)
            self.assertIn("Another run", self.run_script())
        self.assertEqual(self.resumed(), [])


if __name__ == "__main__":
    unittest.main()
