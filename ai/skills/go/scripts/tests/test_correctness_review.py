import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest


RUNNER = Path(__file__).resolve().parents[1] / "correctness-review.py"
PR_URL = "https://github.com/org/repo/pull/123"
FIXED_BY = ("--fixed-by", "claude-opus-5-5")
FINDING = {
    "file": "app.txt",
    "line": 1,
    "severity": "high",
    "title": "Wrong value",
    "breaks": "The value is wrong.",
    "input": "Any read of app.txt returns the wrong value.",
}
SHIM = r"""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

name = Path(sys.argv[0]).name
args = sys.argv[1:]
mode = os.environ.get("REVIEW_TEST_MODE", "success")
with open(os.environ["REVIEW_TEST_CALLS"], "a") as calls:
    calls.write(json.dumps({"tool": name, "args": args}) + "\n")
probe = os.environ.get("REVIEW_TEST_PROBE_LOCK")
if probe and name in ("codex", "claude") and "status" not in args[:2]:
    target = os.stat(probe)
    inherited = False
    for descriptor in range(3, 256):
        try:
            found = os.fstat(descriptor)
        except OSError:
            continue
        if (found.st_dev, found.st_ino) == (target.st_dev, target.st_ino):
            inherited = True
    Path(probe + ".result").write_text("inherited" if inherited else "missing")
if name == "gh":
    if mode == "gh_failure":
        print("could not resolve to a PullRequest", file=sys.stderr)
        sys.exit(1)
    print(json.dumps({"title": os.environ["REVIEW_TEST_PR_TITLE"], "body": os.environ["REVIEW_TEST_PR_BODY"]}))
    sys.exit(0)
if name == "claude":
    if args[:2] == ["auth", "status"]:
        print(json.dumps({"loggedIn": mode not in ("signed_out", "claude_signed_out")}))
        sys.exit(0)
    prompt = sys.stdin.read()
    with open(os.environ["REVIEW_TEST_PROMPTS"], "a") as prompts:
        prompts.write(json.dumps({"prompt": prompt, "args": args}) + "\n")
    if mode == "edit":
        (Path.cwd() / "app.txt").write_text("review edit\n")
    if mode == "failure":
        sys.exit(7)
    print(json.dumps({
        "type": "result",
        "subtype": "error_during_execution" if mode == "turn_failed" else "success",
        "is_error": mode == "turn_failed",
        "structured_output": json.loads(os.environ["REVIEW_TEST_RESULT"]),
    }))
    sys.exit(0)
if name != "codex":
    sys.exit(9)
if args[:2] == ["login", "status"]:
    if mode == "signed_out":
        print("Not logged in")
        sys.exit(1)
    print("Logged in using ChatGPT")
    sys.exit(0)
root = Path.cwd()
prompt = sys.stdin.read()
with open(os.environ["REVIEW_TEST_PROMPTS"], "a") as prompts:
    prompts.write(json.dumps({"prompt": prompt, "args": args}) + "\n")
if mode == "edit":
    (root / "app.txt").write_text("review edit\n")
if mode == "descendants":
    child_code = (
        "import fcntl, os, pathlib, signal, time; "
        "signal.signal(signal.SIGTERM, signal.SIG_IGN); "
        "ready = pathlib.Path(os.environ['REVIEW_TEST_DESCENDANT']); "
        "live = ready.with_suffix('.alive').open('w'); "
        "fcntl.flock(live, fcntl.LOCK_EX); "
        "temporary = ready.with_suffix('.tmp'); "
        "temporary.write_text(str(os.getpid())); temporary.replace(ready); "
        "time.sleep(30)"
    )
    subprocess.Popen([sys.executable, "-c", child_code], stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL)
    deadline = time.monotonic() + 3
    while not Path(os.environ["REVIEW_TEST_DESCENDANT"]).exists():
        if time.monotonic() >= deadline:
            sys.exit(8)
        time.sleep(0.01)
    time.sleep(30)
if mode == "failure":
    print("fixture codex failure", file=sys.stderr)
    sys.exit(7)
events = [{"type": "thread.started"}, {"type": "turn.started"}]
if mode == "turn_failed":
    events.append({"type": "turn.failed"})
elif mode != "incomplete":
    events.append({"type": "turn.completed"})
for event in events:
    print(json.dumps(event))
result = json.loads(os.environ["REVIEW_TEST_RESULT"])
result_path = Path(args[args.index("--output-last-message") + 1])
result_path.write_text("{invalid JSON" if mode == "malformed" else json.dumps(result))
"""


def load_runner():
    spec = importlib.util.spec_from_file_location("correctness_review", RUNNER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def review(*confirmed):
    """A fix-log review whose findings are confirmed with (severity, mechanism, origin)."""
    return {
        "findings": [
            {"n": n, "severity": severity, "title": "t", "verdict": "confirmed", "mechanism": mechanism, "origin": origin}
            for n, (severity, mechanism, origin) in enumerate(confirmed, 1)
        ]
    }


class ConvergingTests(unittest.TestCase):
    runner = load_runner()

    def converging(self, *reviews):
        return self.runner.converging(list(reviews))

    def test_a_count_that_falls_every_review_converges(self):
        result = self.converging(
            review(("medium", "a", "new"), ("medium", "b", "new")),
            review(("medium", "a", "incomplete")),
        )
        self.assertTrue(result["converging"], result)

    def test_a_milder_top_severity_at_the_same_count_converges(self):
        result = self.converging(review(("high", "a", "new")), review(("low", "b", "new")))
        self.assertTrue(result["converging"], result)

    def test_a_count_that_holds_at_the_same_severity_does_not_converge(self):
        result = self.converging(review(("medium", "a", "new")), review(("medium", "b", "new")))
        self.assertFalse(result["converging"])
        self.assertIn("review 2 confirms 1 findings at medium after 1 at medium", result["reasons"][0])

    def test_a_milder_severity_with_a_rising_count_does_not_converge(self):
        result = self.converging(
            review(("high", "a", "new")),
            review(("low", "b", "new"), ("low", "c", "new")),
        )
        self.assertFalse(result["converging"])

    def test_a_mechanism_that_our_fixes_break_in_two_reviews_does_not_converge(self):
        result = self.converging(
            review(("high", "a", "new"), ("high", "a", "new"), ("high", "b", "new")),
            review(("medium", "a", "regression"), ("medium", "b", "pre-existing")),
            review(("low", "a", "bad-test")),
        )
        self.assertFalse(result["converging"])
        self.assertEqual(result["reasons"], ["mechanism 'a' has findings that this pass's fixes caused in reviews 2, 3"])

    def test_one_review_shows_no_trend_and_does_not_converge(self):
        for severity in ("low", "medium"):
            with self.subTest(severity):
                result = self.converging(review((severity, "a", "new")))
                self.assertFalse(result["converging"], result)
                self.assertIn("no trend", result["reasons"][0])

    def test_a_high_finding_still_confirmed_does_not_converge(self):
        result = self.converging(
            review(("critical", "a", "new"), ("high", "b", "new")),
            review(("high", "b", "pre-existing")),
        )
        self.assertFalse(result["converging"])
        self.assertIn("still confirms critical or high findings: 1", result["reasons"][0])


class CorrectnessReviewTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="go-review-tests-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.repo = self.root / "checkout with spaces"
        self.repo.mkdir()
        self.home = self.root / "home"
        self.home.mkdir()
        self.descendant_file = self.root / "descendant.pid"
        self.addCleanup(self.cleanup_descendant)
        self.shims = self.root / "bin"
        self.shims.mkdir()
        self.calls_file = self.root / "calls.jsonl"
        self.prompts_file = self.root / "prompts.jsonl"
        self.state_path = self.repo / ".notes/go-correctness-review-state.json"
        self.fix_log_path = self.repo / ".notes/go-correctness-review-fix-log.json"
        self.env = {
            key: value
            for key, value in os.environ.items()
            if not key.startswith(("GIT_", "REVIEW_TEST_", "CODEX_"))
        }
        self.env.update(
            {
                "HOME": str(self.home),
                "PATH": f"{self.shims}:/usr/bin:/bin",
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_SYSTEM": os.devnull,
                "REVIEW_TEST_CALLS": str(self.calls_file),
                "REVIEW_TEST_PROMPTS": str(self.prompts_file),
                "REVIEW_TEST_DESCENDANT": str(self.descendant_file),
                "EARLY_CHECKPOINT_TRIAL_DIR": str(self.root / "trial"),
                "REVIEW_TEST_PR_TITLE": "Fix the value",
                "REVIEW_TEST_PR_BODY": "Makes app.txt hold the right value.",
                "REVIEW_TEST_RESULT": json.dumps(
                    {
                        "status": "completed",
                        "summary": "One bug.",
                        "findings": [FINDING],
                    }
                ),
            }
        )
        for tool in ("codex", "claude", "gh"):
            self.add_shim(tool)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.com")
        self.git("config", "commit.gpgsign", "false")
        (self.repo / ".git/info/exclude").write_text(".notes/\n")
        (self.repo / "app.txt").write_text("original\n")
        self.git("add", "app.txt")
        self.git("commit", "-qm", "Initial fixture")
        self.base = self.git("rev-parse", "HEAD")
        self.git("checkout", "-qb", "feature")
        self.commit("changed\n", "Change the value")

    def add_shim(self, tool):
        path = self.shims / tool
        path.write_text(f"#!{sys.executable}\n" + textwrap.dedent(SHIM))
        path.chmod(0o755)

    def git(self, *args):
        return subprocess.run(
            ["git", "-C", str(self.repo), *args],
            env=self.env,
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()

    def commit(self, contents, message):
        (self.repo / "app.txt").write_text(contents)
        self.git("commit", "-qam", message)

    def invoke(self, *args, mode="success", timeout=10):
        env = dict(self.env, REVIEW_TEST_MODE=mode)
        return subprocess.run(
            [sys.executable, str(RUNNER), *args],
            cwd=self.repo,
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )

    def run_review(self, *extra, base=None, **kwargs):
        return self.invoke(
            "run", "--pr-url", PR_URL, "--base", base or self.base, *extra, **kwargs
        )

    def calls(self, tool=None):
        if not self.calls_file.exists():
            return []
        calls = [json.loads(line) for line in self.calls_file.read_text().splitlines()]
        return [call for call in calls if tool is None or call["tool"] == tool]

    def reviews(self):
        if not self.prompts_file.exists():
            return []
        return [json.loads(line) for line in self.prompts_file.read_text().splitlines()]

    def state(self):
        return json.loads(self.state_path.read_text())

    def output(self, result):
        self.assertTrue(result.stdout.strip(), result.stderr)
        return json.loads(result.stdout)

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stderr or result.stdout)
        state = self.output(result)
        self.assertEqual(state["phase"], "reviewed")
        self.assertEqual(state["next_action"], "verify-findings")
        return state

    def assert_failed(self, result, message):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        state = self.state()
        self.assertEqual(state["phase"], "failed")
        self.assertEqual(state["next_action"], "inspect-review-failure")
        self.assertIn(message, state["error"])
        return state

    def assert_refused(self, result, message):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stderr)
        self.assertEqual(self.reviews(), [])
        self.assertFalse(self.state_path.exists())

    def descendant_alive(self):
        live = self.descendant_file.with_suffix(".alive")
        if not live.exists():
            return False
        with live.open("r") as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return True
        return False

    def cleanup_descendant(self):
        if self.descendant_alive():
            try:
                os.kill(int(self.descendant_file.read_text()), signal.SIGKILL)
            except ProcessLookupError:
                pass

    def test_codex_runs_read_only_on_astra_without_skills_or_subagents(self):
        self.assert_success(self.run_review())

        [review] = self.reviews()
        args = review["args"]
        self.assertEqual(args[:2], ["exec", "--json"])
        self.assertIn("--ephemeral", args)
        self.assertEqual(args[args.index("--model") + 1], "gpt-6.2-astra")
        self.assertEqual(args[args.index("--sandbox") + 1], "read-only")
        disabled = [args[i + 1] for i, arg in enumerate(args) if arg == "--disable"]
        self.assertEqual(sorted(disabled), ["multi_agent", "plugins", "skill_search"])
        configs = [args[i + 1] for i, arg in enumerate(args) if arg == "-c"]
        self.assertIn("skills.include_instructions=false", configs)
        self.assertIn('model_reasoning_effort="max"', configs)
        self.assertEqual(args[args.index("-C") + 1], str(self.repo))

    def test_prompt_names_the_range_and_the_pull_request_intent(self):
        head = self.git("rev-parse", "HEAD")
        plan = self.root / "plan.md"
        plan.write_text("# Plan\n\nKeep the value lowercase.\n")

        self.assert_success(self.run_review("--intent", str(plan)))

        prompt = self.reviews()[0]["prompt"]
        self.assertIn(f"git diff {self.base}..{head}", prompt)
        self.assertIn("Fix the value", prompt)
        self.assertIn("Makes app.txt hold the right value.", prompt)
        self.assertIn("<plan>\n# Plan\n\nKeep the value lowercase.\n\n</plan>", prompt)
        self.assertNotIn("{{", prompt)
        self.assertIn("Do not load or follow an installed skill", prompt)

    def test_placeholders_in_the_pull_request_text_stay_as_written(self):
        self.env["REVIEW_TEST_PR_BODY"] = "Body names {{BASE}} and {{UNKNOWN}}."

        self.assert_success(self.run_review())

        self.assertIn(
            "Body names {{BASE}} and {{UNKNOWN}}.", self.reviews()[0]["prompt"]
        )

    def test_findings_are_saved_with_the_reviewed_range(self):
        state = self.assert_success(self.run_review())

        attempt = self.repo / ".notes/go-correctness-reviews" / state["run_id"]
        self.assertEqual(state["findings_file"], str(attempt / "findings.json"))
        self.assertEqual(state["findings_count"], 1)
        self.assertEqual(state["base_sha"], self.base)
        self.assertEqual(state["input_sha"], self.git("rev-parse", "HEAD"))
        self.assertEqual(state["model"], "gpt-6.2-astra")
        saved = json.loads((attempt / "findings.json").read_text())
        self.assertEqual(saved["findings"], [FINDING])
        self.assertEqual(json.loads((attempt / "state.json").read_text()), self.state())

    def test_a_review_with_no_findings_succeeds(self):
        self.env["REVIEW_TEST_RESULT"] = json.dumps(
            {"status": "completed", "summary": "Correct.", "findings": []}
        )

        state = self.assert_success(self.run_review())

        self.assertEqual(state["findings_count"], 0)

    def test_missing_codex_stops_without_falling_back(self):
        (self.shims / "codex").unlink()

        self.assert_failed(self.run_review(), "codex CLI is not installed")

        self.assertEqual(self.calls("gh"), [])

    def test_signed_out_codex_stops_without_falling_back(self):
        state = self.assert_failed(self.run_review(mode="signed_out"), "not signed in")

        self.assertIn("codex login", state["error"])
        self.assertEqual(self.reviews(), [])

    def test_unreadable_pull_request_fails_before_launch(self):
        self.assert_failed(self.run_review(mode="gh_failure"), "Cannot read")

        self.assertEqual(self.reviews(), [])

    def test_review_that_edits_the_checkout_fails(self):
        self.assert_failed(self.run_review(mode="edit"), "changed the checkout")

        self.assertEqual((self.repo / "app.txt").read_text(), "review edit\n")

    def test_unsuccessful_or_malformed_results_fail(self):
        blocked = {"status": "blocked", "summary": "No range.", "findings": []}
        bad_finding = dict(FINDING, line="1")
        bad_severity = dict(FINDING, severity="nit")
        for name, mode, result, message in (
            ("nonzero exit", "failure", None, "exited with status 7"),
            ("failed turn", "turn_failed", None, "unsuccessful"),
            ("no completed turn", "incomplete", None, "did not report"),
            ("invalid JSON", "malformed", None, "Expecting"),
            ("blocked", "success", blocked, "Review blocked: No range."),
            (
                "string line",
                "success",
                {**blocked, "status": "completed", "findings": [bad_finding]},
                "malformed finding",
            ),
            (
                "unknown severity",
                "success",
                {**blocked, "status": "completed", "findings": [bad_severity]},
                "malformed finding",
            ),
            (
                "missing findings",
                "success",
                {"status": "completed", "summary": "x"},
                "malformed",
            ),
        ):
            with self.subTest(name):
                if result is not None:
                    self.env["REVIEW_TEST_RESULT"] = json.dumps(result)
                self.state_path.unlink(missing_ok=True)

                self.assert_failed(self.run_review(mode=mode), message)

    def test_base_must_be_an_ancestor_commit_other_than_head(self):
        head = self.git("rev-parse", "HEAD")
        self.git("checkout", "-qb", "other", self.base)
        self.commit("other\n", "Other work")
        other = self.git("rev-parse", "HEAD")
        self.git("checkout", "-q", "feature")
        for name, base, message in (
            ("missing", "no-such-ref", "does not name a commit"),
            ("head", head, "nothing to review"),
            ("not an ancestor", other, "not an ancestor"),
        ):
            with self.subTest(name):
                self.assert_refused(self.run_review(base=base), message)

    def test_intent_path_may_start_with_a_tilde(self):
        (self.home / "plan.md").write_text("# Home plan\n")

        self.assert_success(self.run_review("--intent", "~/plan.md"))

        self.assertIn("# Home plan", self.reviews()[0]["prompt"])

    def test_missing_intent_file_is_refused(self):
        self.assert_refused(
            self.run_review("--intent", str(self.root / "missing.md")), "not a file"
        )

    def test_dirty_checkout_is_refused(self):
        (self.repo / "app.txt").write_text("uncommitted\n")

        self.assert_refused(self.run_review(), "clean checkout")

    def test_claude_reviews_read_only_on_fable_without_skills(self):
        state = self.assert_success(self.run_review("--reviewer", "claude"))

        self.assertEqual(state["reviewer"], "claude")
        self.assertEqual(state["model"], "fable")
        self.assertEqual(state["findings_count"], 1)
        self.assertEqual(
            [call["tool"] for call in self.calls() if call["tool"] == "codex"], []
        )
        [review] = self.reviews()
        args = review["args"]
        self.assertEqual(args[:1], ["-p"])
        self.assertEqual(args[args.index("--model") + 1], "fable")
        self.assertEqual(args[args.index("--effort") + 1], "max")
        self.assertEqual(args[args.index("--permission-prompts") + 1], "none")
        for flag in (
            "--restricted",
            "--safe-mode",
            "--strict-mcp-config",
            "--disable-slash-commands",
        ):
            self.assertIn(flag, args)
        self.assertEqual(args[args.index("--tools") + 1], "Read,Grep,Glob")
        self.assertEqual(args[args.index("--allowed-tools") + 1], "Read,Grep,Glob")
        self.assertFalse(any("Bash" in arg for arg in args))
        self.assertEqual(args[args.index("--output-format") + 1], "json")
        schema = json.loads(args[args.index("--json-schema") + 1])
        self.assertEqual(schema["required"], ["status", "summary", "findings"])
        self.assertEqual(args[args.index("--fallback-model") + 1], "opus")
        prompt = review["prompt"]
        self.assertIn("You cannot run commands", prompt)
        self.assertIn("Change the value", prompt)
        self.assertIn("-original\n+changed", prompt)
        self.assertNotIn("{{", prompt)

    def test_claude_prompt_holds_a_plan_from_outside_the_checkout(self):
        plan = self.root / "plan.md"
        plan.write_text("# Plan\n\nKeep the value lowercase.\n")

        self.assert_success(
            self.run_review("--reviewer", "claude", "--intent", str(plan))
        )

        prompt = self.reviews()[0]["prompt"]
        self.assertIn("<plan>\n# Plan\n\nKeep the value lowercase.\n\n</plan>", prompt)

    def test_claude_prompt_leaves_out_a_diff_too_large_to_fit(self):
        # The large file sorts before app.txt, so the kept diff comes after the omitted one.
        (self.repo / "a-big.txt").write_text("x\n" * 200_000)
        self.git("add", "a-big.txt")
        self.git("commit", "-qm", "Add a large file")

        self.assert_success(self.run_review("--reviewer", "claude"))

        prompt = self.reviews()[0]["prompt"]
        self.assertIn("-original\n+changed", prompt)
        self.assertIn("leaves out these files", prompt)
        self.assertIn("a/a-big.txt b/a-big.txt", prompt)
        self.assertLess(len(prompt), 320_000)

    def test_claude_failures_fail_the_review(self):
        for name, mode, message in (
            ("signed out", "signed_out", "claude is not signed in"),
            ("nonzero exit", "failure", "claude exited with status 7"),
            (
                "failed turn",
                "turn_failed",
                "Claude did not report a successful review turn",
            ),
            ("edit", "edit", "changed the checkout"),
        ):
            with self.subTest(name):
                self.git("checkout", "-q", "--", "app.txt")
                self.state_path.unlink(missing_ok=True)

                self.assert_failed(
                    self.run_review("--reviewer", "claude", mode=mode), message
                )

    def test_missing_claude_names_the_claude_cli(self):
        (self.shims / "claude").unlink()

        self.assert_failed(
            self.run_review("--reviewer", "claude"), "claude CLI is not installed"
        )

    def test_a_review_by_one_reviewer_is_not_reused_for_the_other(self):
        first = self.assert_success(self.run_review())

        second = self.assert_success(self.run_review("--reviewer", "claude"))

        self.assertNotEqual(second["run_id"], first["run_id"])
        self.assertEqual(len(self.reviews()), 2)

    def test_effort_reaches_each_reviewer_and_a_new_effort_reviews_again(self):
        first = self.assert_success(self.run_review("--effort", "high"))
        second = self.assert_success(self.run_review("--effort", "high"))
        third = self.assert_success(self.run_review())
        self.assert_success(self.run_review("--reviewer", "claude", "--effort", "high"))

        self.assertEqual(first["effort"], "high")
        self.assertEqual(second["run_id"], first["run_id"])
        self.assertNotEqual(third["run_id"], first["run_id"])
        codex, codex_max, claude = (review["args"] for review in self.reviews())
        self.assertIn('model_reasoning_effort="high"', codex)
        self.assertIn('model_reasoning_effort="max"', codex_max)
        self.assertEqual(claude[claude.index("--effort") + 1], "high")

    def test_missing_reviewer_falls_back_with_a_warning(self):
        (self.shims / "codex").unlink()

        state = self.assert_success(self.run_review("--fallback-reviewer", "claude"))

        self.assertEqual(state["reviewer"], "claude")
        self.assertEqual(state["requested_reviewer"], "codex")
        self.assertEqual(state["model"], "fable")
        self.assertTrue(
            state["warning"].startswith("WARNING: The codex CLI is not installed")
        )
        self.assertIn("The review falls back to claude.", state["warning"])
        again = self.assert_success(self.run_review("--fallback-reviewer", "claude"))
        self.assertEqual(again["run_id"], state["run_id"])

    def test_signed_out_reviewer_falls_back(self):
        state = self.assert_success(
            self.run_review(
                "--reviewer",
                "claude",
                "--fallback-reviewer",
                "codex",
                mode="claude_signed_out",
            )
        )

        self.assertEqual(state["reviewer"], "codex")
        self.assertIn("claude is not signed in", state["warning"])

    def test_available_reviewer_ignores_the_fallback(self):
        state = self.assert_success(self.run_review("--fallback-reviewer", "claude"))

        self.assertEqual(state["reviewer"], "codex")
        self.assertNotIn("warning", state)

    def test_review_fails_when_the_fallback_is_missing_too(self):
        (self.shims / "codex").unlink()
        (self.shims / "claude").unlink()

        state = self.assert_failed(
            self.run_review("--fallback-reviewer", "claude"),
            "codex CLI is not installed",
        )

        self.assertIn(
            "The fallback also failed: The claude CLI is not installed", state["error"]
        )

    def test_review_avoids_the_model_the_session_runs_on(self):
        for reviewer, session, expected in (
            ("claude", "claude-fable-5-2", "opus"),
            ("claude", "claude-opus-5-5", "fable"),
            ("codex", "gpt-6.2-astra", "gpt-5.6-sol"),
            ("codex", "claude-fable-5-2", "gpt-6.2-astra"),
        ):
            with self.subTest(reviewer=reviewer, session=session):
                self.state_path.unlink(missing_ok=True)

                state = self.assert_success(
                    self.run_review("--reviewer", reviewer, "--session-model", session)
                )

                self.assertEqual(state["model"], expected)
                args = self.reviews()[-1]["args"]
                self.assertEqual(args[args.index("--model") + 1], expected)
        for review in self.reviews()[:2]:
            args = review["args"]
            self.assertEqual(args[args.index("--fallback-model") + 1], "sonnet")

    def test_detached_head_is_refused_unless_allowed(self):
        self.git("checkout", "-q", "--detach")

        self.assert_refused(self.run_review(), "detached HEAD")

        state = self.assert_success(self.run_review("--allow-detached"))

        self.assertEqual(state["branch"], "")
        self.assertFalse(self.output(self.invoke("status"))["stale"])
        refused = self.run_review()
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("detached HEAD", refused.stderr)

    def test_cached_review_is_reused_only_for_the_same_request(self):
        first = self.assert_success(self.run_review("--session-model", "gpt-5.6-sol"))
        self.assertEqual(first["model"], "gpt-6.2-astra")
        again = self.assert_success(self.run_review("--session-model", "gpt-5.6-sol"))
        self.assertEqual(again["run_id"], first["run_id"])

        for extra in (
            ("--session-model", "gpt-6.2-astra"),
            ("--session-model", "gpt-5.6-sol", "--fallback-reviewer", "claude"),
        ):
            with self.subTest(extra=extra):
                cached = self.assert_success(
                    self.run_review("--session-model", "gpt-5.6-sol")
                )
                state = self.assert_success(self.run_review(*extra))
                self.assertNotEqual(state["run_id"], cached["run_id"])

    def test_claude_prompt_ignores_git_color_and_log_encoding(self):
        self.git("config", "color.diff", "always")
        self.git("config", "color.ui", "always")
        self.git("config", "i18n.logOutputEncoding", "SHIFT_JIS")
        self.commit("lowercase\n", "Fix the value → lowercase")

        self.assert_success(self.run_review("--reviewer", "claude"))

        prompt = self.reviews()[0]["prompt"]
        self.assertNotIn("\x1b", prompt)
        self.assertIn("-original\n+lowercase", prompt)
        self.assertIn("Fix the value → lowercase", prompt)

    def test_namespace_keeps_its_review_apart_from_the_default(self):
        first = self.assert_success(self.run_review())

        other = self.assert_success(
            self.run_review("--namespace", "address-pr-reviews")
        )

        self.assertNotEqual(other["run_id"], first["run_id"])
        self.assertEqual(self.state()["run_id"], first["run_id"])
        notes = self.repo / ".notes"
        self.assertEqual(
            json.loads(
                (notes / "address-pr-reviews-correctness-review-state.json").read_text()
            )["run_id"],
            other["run_id"],
        )
        self.assertEqual(
            other["findings_file"],
            str(
                notes
                / "address-pr-reviews-correctness-reviews"
                / other["run_id"]
                / "findings.json"
            ),
        )
        status = self.output(self.invoke("status", "--namespace", "address-pr-reviews"))
        self.assertEqual(status["run_id"], other["run_id"])
        self.assertTrue(status["artifact_valid"])
        self.assertEqual(self.output(self.invoke("status"))["run_id"], first["run_id"])

    def test_namespace_that_could_leave_the_notes_directory_is_refused(self):
        for namespace in ("../escape", "Upper", "a/b", ""):
            with self.subTest(namespace):
                result = self.run_review("--namespace", namespace)

                self.assertNotEqual(result.returncode, 0)
                self.assertIn("--namespace", result.stderr)
                self.assertEqual(self.reviews(), [])

    def test_same_range_reuses_the_review(self):
        first = self.assert_success(self.run_review())

        second = self.assert_success(self.run_review())

        self.assertEqual(second["run_id"], first["run_id"])
        self.assertEqual(len(self.reviews()), 1)

    def test_new_base_or_head_starts_a_new_review(self):
        first = self.assert_success(self.run_review())
        self.commit("fixed\n", "Fix the value")
        fix_base = self.git("rev-parse", "HEAD~1")

        second = self.assert_success(self.run_review(base=fix_base))
        third = self.assert_success(self.run_review())

        self.assertEqual(second["base_sha"], fix_base)
        self.assertEqual(len({first["run_id"], second["run_id"], third["run_id"]}), 3)

    def test_status_keeps_a_review_with_parent_fixes_fresh(self):
        reviewed = self.assert_success(self.run_review())
        (self.repo / "app.txt").write_text("fixed\n")

        state = self.output(self.invoke("status"))

        self.assertEqual(state["run_id"], reviewed["run_id"])
        self.assertFalse(state["stale"])
        self.assertTrue(state["artifact_valid"])

    def test_status_marks_a_review_stale_after_a_new_commit_or_changed_findings(self):
        reviewed = self.assert_success(self.run_review())
        Path(reviewed["findings_file"]).write_text("{}\n")

        state = self.output(self.invoke("status"))

        self.assertFalse(state["artifact_valid"])
        self.assertTrue(state["stale"])

        self.commit("fixed\n", "Fix the value")

        self.assertTrue(self.output(self.invoke("status"))["stale"])

    def test_status_reports_pending_and_interrupted(self):
        self.assertEqual(self.output(self.invoke("status"))["phase"], "pending")
        self.state_path.parent.mkdir()
        self.state_path.write_text(
            json.dumps({"phase": "running", "child_pid": 999999})
        )

        self.assertEqual(self.output(self.invoke("status"))["phase"], "interrupted")

    def test_timeout_stops_descendants(self):
        result = self.run_review("--timeout", "1", mode="descendants", timeout=20)

        self.assert_failed(result, "timed out")
        deadline = time.monotonic() + 2
        while self.descendant_alive() and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertFalse(self.descendant_alive())

    def test_lock_prevents_overlapping_reviews(self):
        lock_path = self.repo / ".notes/go-correctness-review.lock"
        lock_path.parent.mkdir()
        with lock_path.open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)

            self.assert_refused(self.run_review(), "already running")

    def make_legacy(self, state):
        """Moves a finished review to the legacy names under .notes."""
        notes = self.repo / ".notes"
        current, legacy = "go-correctness-review", "go-codex-review"
        (notes / f"{current}s").rename(notes / f"{legacy}s")
        (notes / f"{current}.lock").rename(notes / f"{legacy}.lock")
        attempt = notes / f"{legacy}s" / state["run_id"]

        def moved(value):
            for key in ("findings_file", "error_log"):
                value[key] = value[key].replace(f"/{current}s/", f"/{legacy}s/")
            return value

        (notes / f"{legacy}-state.json").write_text(json.dumps(moved(self.state())))
        self.state_path.unlink()
        (attempt / "state.json").write_text(
            json.dumps(moved(json.loads((attempt / "state.json").read_text())))
        )
        return notes / f"{legacy}-state.json"

    def test_a_review_under_the_legacy_names_stays_fresh_and_is_reused(self):
        reviewed = self.assert_success(self.run_review())
        self.make_legacy(reviewed)

        state = self.output(self.invoke("status"))
        again = self.assert_success(self.run_review())

        self.assertEqual(state["phase"], "reviewed")
        self.assertFalse(state["stale"])
        self.assertTrue(state["artifact_valid"])
        self.assertIn("/go-codex-reviews/", state["findings_file"])
        self.assertEqual(again["run_id"], reviewed["run_id"])
        self.assertEqual(len(self.reviews()), 1)
        self.assertFalse(self.state_path.exists())

    def test_a_new_review_after_a_legacy_one_writes_the_new_names(self):
        reviewed = self.assert_success(self.run_review())
        legacy_state = self.make_legacy(reviewed)
        self.commit("fixed\n", "Fix the value")

        state = self.assert_success(self.run_review())

        self.assertNotEqual(state["run_id"], reviewed["run_id"])
        self.assertIn("/go-correctness-reviews/", state["findings_file"])
        self.assertEqual(self.state()["run_id"], state["run_id"])
        self.assertEqual(
            json.loads(legacy_state.read_text())["run_id"], reviewed["run_id"]
        )
        status = self.output(self.invoke("status"))
        self.assertEqual(status["run_id"], state["run_id"])
        self.assertFalse(status["stale"])

    def test_a_running_legacy_review_blocks_a_new_one(self):
        notes = self.repo / ".notes"
        notes.mkdir()
        legacy_state = notes / "go-codex-review-state.json"
        legacy_state.write_text(json.dumps({"phase": "running", "child_pid": 999999}))
        legacy_lock = notes / "go-codex-review.lock"
        with legacy_lock.open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)

            self.assertEqual(self.output(self.invoke("status"))["phase"], "running")
            self.assert_refused(self.run_review(), "already running")

        legacy_state.write_text(
            json.dumps({"phase": "running", "child_pid": os.getpid()})
        )
        self.assert_refused(self.run_review(), "still running")

    def test_a_held_legacy_lock_blocks_a_new_review_before_any_state_exists(self):
        notes = self.repo / ".notes"
        notes.mkdir()
        with (notes / "go-codex-review.lock").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)

            self.assert_refused(self.run_review(), "already running")

    def test_the_reviewer_inherits_the_legacy_lock(self):
        probe = self.repo / ".notes/go-codex-review.lock"
        self.env["REVIEW_TEST_PROBE_LOCK"] = str(probe)

        self.assert_success(self.run_review())

        self.assertEqual(Path(str(probe) + ".result").read_text(), "inherited")

    def test_a_live_legacy_child_blocks_a_new_review_beside_a_current_state(self):
        notes = self.repo / ".notes"
        notes.mkdir()
        self.state_path.write_text(json.dumps({"phase": "failed"}))
        (notes / "go-codex-review-state.json").write_text(
            json.dumps({"phase": "running", "child_pid": os.getpid()})
        )

        result = self.run_review()

        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("still running", result.stderr)
        self.assertEqual(self.reviews(), [])

    def test_a_legacy_state_older_than_the_current_one_never_blocks(self):
        reviewed = self.assert_success(self.run_review())
        legacy_state = self.repo / ".notes/go-codex-review-state.json"
        legacy_state.write_text(
            json.dumps({"phase": "running", "child_pid": os.getpid()})
        )
        stamp = self.state_path.stat().st_mtime - 60
        os.utime(legacy_state, (stamp, stamp))

        again = self.assert_success(self.run_review())

        self.assertEqual(again["run_id"], reviewed["run_id"])
        legacy_state.write_text("{}")
        os.utime(legacy_state, (stamp, stamp))
        self.assertEqual(
            self.assert_success(self.run_review())["run_id"], reviewed["run_id"]
        )

    def test_status_skips_an_attempt_file_that_names_another_run(self):
        legacy = self.assert_success(self.run_review())
        self.make_legacy(legacy)
        misplaced = self.repo / ".notes/go-correctness-reviews" / legacy["run_id"]
        misplaced.mkdir(parents=True)
        (misplaced / "state.json").write_text(
            json.dumps({"run_id": "00000000-0000-4000-8000-000000000000"})
        )

        found = self.output(self.invoke("status", "--run", legacy["run_id"]))

        self.assertEqual(found["run_id"], legacy["run_id"])
        self.assertEqual(found["input_sha"], legacy["input_sha"])

    def test_status_finds_an_attempt_by_run_id_under_either_name(self):
        legacy = self.assert_success(self.run_review())
        self.make_legacy(legacy)
        self.commit("fixed\n", "Fix the value")
        current = self.assert_success(self.run_review("--reviewer", "claude"))

        for state in (legacy, current):
            with self.subTest(state["run_id"]):
                found = self.output(self.invoke("status", "--run", state["run_id"]))

                self.assertEqual(found["run_id"], state["run_id"])
                self.assertEqual(found["input_sha"], state["input_sha"])
                self.assertEqual(found["reviewer"], state["reviewer"])
        for run_id, message in (
            ("00000000-0000-4000-8000-000000000000", "No review attempt"),
            ("../escape", "not a review run id"),
            ("", "not a review run id"),
        ):
            with self.subTest(run_id):
                result = self.invoke("status", "--run", run_id)

                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def verdict(self, run_id, finding=1, verdict="confirmed", **fields):
        fields = {"reason": "The input breaks it.", **fields}
        if verdict == "confirmed":
            fields = {"mechanism": "value", "origin": "new", **fields}
        args = ["verdict", "--run", run_id, "--finding", str(finding), "--verdict", verdict]
        for name, value in fields.items():
            option = "--" + name.replace("_", "-")
            if value is True:
                args.append(option)
            elif value is False:
                args.append("--no-" + option[2:])
            else:
                args += [option, value]
        result = self.invoke(*args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.output(result)

    def fixed_review(self, **kwargs):
        """Reviews the branch, confirms its finding, then commits a fix for it."""
        first = self.assert_success(self.run_review(**kwargs))
        self.verdict(first["run_id"])
        self.commit("fixed\n", "Fix the value")
        return first

    def fixed_findings(self, prompt):
        start = prompt.index("<fixed-findings>")
        return prompt[start : prompt.index("</fixed-findings>", start)]

    def assert_refused_in_place(self, result, message, saved, reviews):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stderr)
        self.assertEqual(len(self.reviews()), reviews)
        self.assertEqual(self.state_path.read_bytes(), saved)

    def test_fixes_run_puts_the_earlier_findings_in_the_prompt(self):
        first = self.fixed_review()

        for reviewer in ("codex", "claude"):
            with self.subTest(reviewer=reviewer):
                state = self.assert_success(
                    self.run_review(
                        *FIXED_BY,
                        "--reviewer",
                        reviewer,
                        "--fixes-run",
                        first["run_id"],
                        base=first["input_sha"],
                    )
                )

                self.assertEqual(state["fixes_run"], first["run_id"])
                prompt = self.reviews()[-1]["prompt"]
                fixed = self.fixed_findings(prompt)
                self.assertIn(FINDING["title"], fixed)
                self.assertIn(FINDING["input"], fixed)
                self.assertIn("a test that fails without the fix", prompt)
                self.assertNotIn("{{", prompt)
                self.verdict(state["run_id"])
        self.assertNotIn("<fixed-findings>", self.reviews()[0]["prompt"])

    def test_a_placeholder_in_an_earlier_finding_stays_as_written(self):
        self.env["REVIEW_TEST_RESULT"] = json.dumps(
            {
                "status": "completed",
                "summary": "One bug.",
                "findings": [dict(FINDING, input="Run {{HEAD}} with {{BASE}}.")],
            }
        )
        first = self.fixed_review()

        self.assert_success(
            self.run_review(*FIXED_BY, "--fixes-run", first["run_id"], base=first["input_sha"])
        )

        self.assertIn(
            "Run {{HEAD}} with {{BASE}}.",
            self.fixed_findings(self.reviews()[-1]["prompt"]),
        )

    def test_fixes_run_must_name_a_finished_review_with_unchanged_findings(self):
        first = self.fixed_review()
        failed = self.assert_failed(
            self.run_review(base=first["input_sha"], mode="failure"),
            "exited with status 7",
        )
        saved = self.state_path.read_bytes()
        reviews = len(self.reviews())
        Path(first["findings_file"]).write_text('{"findings": []}\n')

        for run_id, message in (
            ("00000000-0000-4000-8000-000000000000", "does not hold"),
            ("../escape", "does not hold"),
            (failed["run_id"], "does not hold"),
            (first["run_id"], "findings changed"),
        ):
            with self.subTest(run_id):
                self.assert_refused_in_place(
                    self.run_review(
                        *FIXED_BY, "--fixes-run", run_id, base=first["input_sha"]
                    ),
                    message,
                    saved,
                    reviews,
                )

    def test_fixes_run_from_another_pull_request_is_refused(self):
        first = self.fixed_review()
        saved = self.state_path.read_bytes()

        self.assert_refused_in_place(
            self.invoke(
                "run",
                "--pr-url",
                "https://github.com/org/repo/pull/124",
                "--base",
                first["input_sha"],
                "--fixes-run",
                first["run_id"],
                *FIXED_BY,
            ),
            "another pull request",
            saved,
            1,
        )

    def test_fixes_run_matches_the_pull_request_in_any_case(self):
        first = self.fixed_review()

        self.assert_success(
            self.invoke(
                "run",
                "--pr-url",
                PR_URL.replace("org/repo", "Org/Repo"),
                "--base",
                first["input_sha"],
                "--fixes-run",
                first["run_id"],
                *FIXED_BY,
            )
        )

    def test_fixes_run_carries_a_finding_with_a_lone_surrogate(self):
        finding = dict(FINDING, input="The byte \udcff breaks the read.")
        self.env["REVIEW_TEST_RESULT"] = json.dumps(
            {"status": "completed", "summary": "One.", "findings": [finding]}
        )
        first = self.fixed_review()

        self.assert_success(
            self.run_review(*FIXED_BY, "--fixes-run", first["run_id"], base=first["input_sha"])
        )

        self.assertIn("\\udcff", self.fixed_findings(self.reviews()[-1]["prompt"]))

    def test_a_finished_fix_review_is_refused_once_the_fixed_findings_change(self):
        first = self.fixed_review()
        command = (*FIXED_BY, "--fixes-run", first["run_id"])
        self.assert_success(self.run_review(*command, base=first["input_sha"]))
        Path(first["findings_file"]).write_text('{"findings": []}\n')
        saved = self.state_path.read_bytes()

        self.assert_refused_in_place(
            self.run_review(*command, base=first["input_sha"]),
            "findings changed",
            saved,
            2,
        )

    def test_a_finished_review_is_reused_only_for_the_same_fixes_run(self):
        first = self.fixed_review()
        base = first["input_sha"]

        fix = self.assert_success(
            self.run_review(*FIXED_BY, "--fixes-run", first["run_id"], base=base)
        )
        again = self.assert_success(self.continue_review())
        plain = self.assert_success(self.run_review(base=base))
        saved = self.state_path.read_bytes()

        self.assertEqual(fix["fixes_run"], first["run_id"])
        self.assertEqual(again["run_id"], fix["run_id"])
        self.assertNotIn("fixes_run", plain)
        self.assertNotEqual(plain["run_id"], fix["run_id"])
        self.assertEqual(len(self.reviews()), 3)
        self.assert_refused_in_place(
            self.run_review(*FIXED_BY, "--fixes-run", first["run_id"], base=base),
            "does not hold",
            saved,
            3,
        )

    def test_a_review_under_the_legacy_names_works_as_fixes_run(self):
        first = self.fixed_review()
        self.make_legacy(first)

        self.assert_success(
            self.run_review(*FIXED_BY, "--fixes-run", first["run_id"], base=first["input_sha"])
        )

        self.assertIn(
            FINDING["title"], self.fixed_findings(self.reviews()[-1]["prompt"])
        )
        legacy_findings = (
            self.repo / ".notes/go-codex-reviews" / first["run_id"] / "findings.json"
        )
        legacy_findings.write_text('{"findings": []}\n')
        saved = self.state_path.read_bytes()
        self.assert_refused_in_place(
            self.run_review(
                *FIXED_BY,
                "--reviewer",
                "claude",
                "--fixes-run",
                first["run_id"],
                base=first["input_sha"],
            ),
            "findings changed",
            saved,
            2,
        )

    def findings(self, *findings):
        self.env["REVIEW_TEST_RESULT"] = json.dumps(
            {"status": "completed", "summary": "Reviewed.", "findings": list(findings)}
        )

    def continue_review(self, *extra, **kwargs):
        return self.invoke("run", "--pr-url", PR_URL, *FIXED_BY, *extra, **kwargs)

    def checkpoint(self, decision="continue", reason="Converging.", *mechanisms, decided_by="runner"):
        args = ["checkpoint", "--decision", decision, "--reason", reason, "--decided-by", decided_by]
        for mechanism in mechanisms:
            args += ["--mechanism", mechanism]
        return self.invoke(*args)

    def loop(self):
        result = self.invoke("status")
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.output(result)["loop"]

    def chain(self, *reviews):
        """Runs one review per entry of reviews, each a list of (severity, mechanism, origin) confirmed findings, with a fix commit between them."""
        runs = []
        for number, confirmed in enumerate(reviews):
            self.findings(
                *(dict(FINDING, severity=severity, title=f"Finding {number}.{n}") for n, (severity, _, _) in enumerate(confirmed))
            )
            state = self.assert_success(
                self.run_review() if number == 0 else self.continue_review()
            )
            for n, (_, mechanism, origin) in enumerate(confirmed, 1):
                self.verdict(state["run_id"], n, mechanism=mechanism, origin=origin)
            runs.append(state)
            if number < len(reviews) - 1:
                self.commit(f"fix {number}\n", f"Fix round {number}")
        return runs

    def test_a_review_without_base_continues_the_pass_from_the_fix_log(self):
        first = self.fixed_review()

        state = self.assert_success(self.continue_review())

        self.assertEqual(state["base_sha"], first["input_sha"])
        self.assertEqual(state["fixes_run"], first["run_id"])
        self.assertEqual(state["fixed_by"], FIXED_BY[1])
        loop = self.loop()
        self.assertEqual(loop["review"], 2)
        self.assertEqual(loop["start_sha"], self.base)
        self.assertEqual(loop["cap"], 5)
        self.assertEqual(loop["next_action"], "verify-findings")

    def test_status_names_the_next_base_once_a_fix_commit_lands(self):
        first = self.assert_success(self.run_review())
        self.assertEqual(self.loop()["next_action"], "verify-findings")
        self.verdict(first["run_id"])
        loop = self.loop()
        self.assertEqual((loop["next_action"], loop["fix_commits"]), ("fix", 0))

        self.commit("fixed\n", "Fix the value")

        loop = self.loop()
        self.assertEqual(loop["next_action"], "review")
        self.assertEqual(loop["next_base"], first["input_sha"])
        self.assertEqual(loop["fixes_run"], first["run_id"])
        self.assertEqual(loop["fix_commits"], 1)

    def test_a_review_that_confirms_nothing_ends_the_pass(self):
        first = self.assert_success(self.run_review())
        self.verdict(first["run_id"], verdict="dismissed", reason="A guard catches it.")
        self.commit("other\n", "Unrelated")
        saved = self.state_path.read_bytes()

        self.assertEqual(self.loop()["next_action"], "stop")
        self.assert_refused_in_place(self.continue_review(), "confirms no finding", saved, 1)

    def test_continuing_refuses_findings_without_a_verdict(self):
        first = self.assert_success(self.run_review())
        self.commit("fixed\n", "Fix the value")
        saved = self.state_path.read_bytes()

        self.assert_refused_in_place(
            self.continue_review(), "without a verdict: 1", saved, 1
        )
        self.verdict(first["run_id"])
        self.assert_success(self.continue_review())

    def test_continuing_refuses_a_base_other_than_the_head_the_last_review_read(self):
        first = self.fixed_review()
        saved = self.state_path.read_bytes()

        self.assert_refused_in_place(
            self.continue_review("--fixes-run", first["run_id"], "--base", self.base),
            "the head that review",
            saved,
            1,
        )
        self.assert_refused_in_place(
            self.continue_review("--base", self.base), "starts a new one", saved, 1
        )

    def test_continuing_needs_fixed_by_and_a_fix_log(self):
        self.assert_refused(self.continue_review(), "needs --base")
        self.fixed_review()
        saved = self.state_path.read_bytes()

        self.assert_refused_in_place(
            self.invoke("run", "--pr-url", PR_URL), "needs --fixed-by", saved, 1
        )

    def test_the_next_review_reads_every_earlier_review_with_its_verdicts_and_rules(self):
        self.findings(FINDING, dict(FINDING, title="Not a bug", input="An empty read."))
        first = self.assert_success(self.run_review())
        self.verdict(first["run_id"], 1, rule="Every read returns the stored value.")
        self.verdict(first["run_id"], 2, verdict="dismissed", reason="The caller never reads empty.")
        self.commit("fixed\n", "Fix the value")
        self.findings(dict(FINDING, title="Second round"))
        second = self.assert_success(self.continue_review())
        self.verdict(second["run_id"], verdict="deferred", reason="Older than this pass.")
        self.findings()

        self.commit("fixed again\n", "Fix again")
        self.verdict(second["run_id"], mechanism="value", origin="incomplete", reason="Still wrong.")
        self.assert_success(self.continue_review())

        prompt = self.reviews()[-1]["prompt"]
        earlier = json.loads(self.fixed_findings(prompt).removeprefix("<fixed-findings>"))
        self.assertEqual([review["review"] for review in earlier], [1, 2])
        self.assertEqual(earlier[0]["findings"][1]["verdict"], "dismissed")
        self.assertEqual(earlier[0]["findings"][1]["reason"], "The caller never reads empty.")
        self.assertEqual(earlier[1]["findings"][0]["origin"], "incomplete")
        self.assertIn("Do not report it again unless you can show that the reason is wrong", prompt)
        self.assertIn("<decisions>\n- Every read returns the stored value.\n</decisions>", prompt)

    def test_a_confirmed_verdict_needs_a_mechanism_and_an_origin(self):
        first = self.assert_success(self.run_review())

        for missing in ("--mechanism", "--origin"):
            with self.subTest(missing):
                args = ["verdict", "--run", first["run_id"], "--finding", "1", "--verdict", "confirmed",
                        "--reason", "Breaks.", "--mechanism", "value", "--origin", "new"]
                index = args.index(missing)
                del args[index : index + 2]
                result = self.invoke(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("needs --mechanism and --origin", result.stderr)
        for finding, message in (("0", "is not a finding"), ("2", "is not a finding")):
            result = self.invoke("verdict", "--run", first["run_id"], "--finding", finding,
                                 "--verdict", "dismissed", "--reason", "No.")
            self.assertIn(message, result.stderr)

    def test_the_third_review_that_confirms_a_finding_needs_the_checkpoint(self):
        runs = self.chain(
            [("high", "parser", "new"), ("high", "cache", "new")],
            [("medium", "parser", "incomplete")],
            [("low", "parser", "pre-existing")],
        )
        self.commit("fix 2\n", "Fix round 2")
        saved = self.state_path.read_bytes()

        loop = self.loop()
        self.assertEqual(loop["next_action"], "checkpoint")
        self.assertIn("review 3 confirms a finding after 2 fix commits", loop["reason"])
        self.assertTrue(loop["converging"]["converging"], loop["converging"])
        self.assert_refused_in_place(self.continue_review(), "checkpoint has not run", saved, 3)

        result = self.checkpoint("continue", "Converging.")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.output(result)["checkpoint"]["review"], 3)
        self.assertEqual(self.loop()["next_action"], "review")
        self.assert_success(self.continue_review())
        again = self.checkpoint("continue", "Again.")
        self.assertIn("already ran", again.stderr)
        self.assertEqual(runs[2]["fixes_run"], runs[1]["run_id"])

    def test_a_second_regression_in_one_mechanism_needs_the_checkpoint_at_review_two(self):
        self.chain(
            [("medium", "wildcard", "regression")],
            [("medium", "wildcard", "regression")],
        )

        loop = self.loop()
        self.assertEqual(loop["next_action"], "checkpoint")
        self.assertIn("mechanism 'wildcard' has a regression in review 2", loop["reason"])
        self.assertFalse(loop["converging"]["converging"])

    def test_a_regression_in_another_mechanism_needs_no_checkpoint(self):
        self.chain(
            [("medium", "wildcard", "regression")],
            [("low", "ordering", "regression")],
        )

        self.assertEqual(self.loop()["next_action"], "fix")

    def test_a_fix_that_reverses_an_earlier_fix_needs_the_checkpoint(self):
        first = self.assert_success(self.run_review())
        self.verdict(first["run_id"], mechanism="policy", origin="new", reverses_fix=True)

        loop = self.loop()
        self.assertEqual(loop["next_action"], "checkpoint")
        self.assertIn("reverses an earlier fix", loop["reason"])

    def test_no_checkpoint_is_due_before_the_third_review_without_a_trigger(self):
        self.chain([("high", "parser", "new")])

        result = self.checkpoint("continue", "Early.")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No checkpoint is due", result.stderr)

    def first_review(self, *verdicts, base=None):
        """Runs a first review with one finding per entry of verdicts, and records each verdict.

        Without verdicts, it confirms as many findings as the early checkpoint needs.
        """
        verdicts = verdicts or ["confirmed"] * 7
        self.findings(*(dict(FINDING, title=f"Finding {n}") for n in range(len(verdicts))))
        state = self.assert_success(self.run_review(base=base))
        for n, verdict in enumerate(verdicts, 1):
            self.verdict(state["run_id"], n, verdict=verdict)
        return state

    def trial_records(self):
        return [json.loads(path.read_text()) for path in sorted((self.root / "trial").glob("*.json"))]

    def use_trial(self, *numbers):
        """Writes the record of an earlier use of the trial for each pull request number."""
        (self.root / "trial").mkdir(exist_ok=True)
        for number in numbers:
            record = {"pr_url": f"https://github.com/org/repo/pull/{number}"}
            (self.root / f"trial/used-{len(self.trial_records())}.json").write_text(json.dumps(record))

    def test_a_first_review_that_confirms_seven_findings_needs_the_early_checkpoint(self):
        rows = [
            (["confirmed"] * 6, "fix"),
            (["confirmed"] * 7, "checkpoint"),
            (["confirmed"] * 8, "checkpoint"),
            (["confirmed"] * 6 + ["dismissed", "deferred", "dismissed"], "fix"),
            (["confirmed"] * 7 + ["dismissed", "deferred"], "checkpoint"),
        ]
        for number, (verdicts, action) in enumerate(rows):
            with self.subTest(verdicts=verdicts):
                self.commit(f"row {number}\n", f"Row {number}")
                self.first_review(*verdicts, base="HEAD^")

                self.assertEqual(len(self.trial_records()), int(action == "checkpoint"))
                loop = self.loop()
                self.assertEqual(loop["next_action"], action, loop["reason"])
                self.assertFalse(loop["converging"]["converging"])
                if action == "checkpoint":
                    self.assertIn(f"review 1 confirms {verdicts.count('confirmed')} findings", loop["reason"])

    def test_a_later_review_that_confirms_seven_findings_needs_no_early_checkpoint(self):
        self.chain([("low", "parser", "new")], [("low", "cache", "new")] * 7)

        self.assertEqual(self.loop()["next_action"], "fix")

    def test_the_early_checkpoint_must_run_before_the_next_review(self):
        self.first_review()
        self.commit("fixed\n", "Fix the value")
        saved = self.state_path.read_bytes()

        self.assertEqual(self.loop()["next_action"], "checkpoint")
        self.assert_refused_in_place(self.continue_review(), "checkpoint has not run", saved, 1)

        self.assertEqual(self.checkpoint("continue", "One rule.").returncode, 0)
        self.assertEqual(self.loop()["next_action"], "review")
        self.assert_success(self.continue_review())

    def test_an_early_checkpoint_leaves_the_pass_its_later_checkpoint(self):
        for decision, mechanisms in (("continue", ()), ("redesign", ("value",)), ("remove", ("value",))):
            with self.subTest(decision):
                self.commit(f"{decision}\n", "Change the value")
                self.first_review(base="HEAD^")
                self.assertEqual(self.checkpoint(decision, "One rule.", *mechanisms).returncode, 0)
                self.assertEqual(self.loop()["next_action"], "fix")
                self.assertIn("No checkpoint is due", self.checkpoint("continue", "Again.").stderr)
                self.findings(FINDING)
                for number, action in ((2, "fix"), (3, "checkpoint")):
                    self.commit(f"{decision} fix {number}\n", "Fix the value")
                    state = self.assert_success(self.continue_review())
                    self.verdict(state["run_id"], origin="incomplete")
                    self.assertEqual(self.loop()["next_action"], action)

                self.assertEqual(self.checkpoint("redesign", "One table.", "value").returncode, 0)

                loop = self.loop()
                self.assertEqual((loop["early_checkpoint"]["review"], loop["early_checkpoint"]["decision"]), (1, decision))
                self.assertEqual((loop["checkpoint"]["review"], loop["checkpoint"]["decision"]), (3, "redesign"))
                self.assertIn(loop["checkpoint"], [record["checkpoint"] for record in self.trial_records()])
                self.commit(f"{decision} redesign\n", "Redesign")
                state = self.assert_success(self.continue_review())
                prompt = self.reviews()[-1]["prompt"]
                self.assertLess(prompt.index('"reason": "One rule."'), prompt.index('"reason": "One table."'))
                self.assertIn("or the part of the pull request's change that the mechanism comes from", prompt)
                self.verdict(state["run_id"], origin="incomplete")
                self.assertEqual(self.loop()["next_action"], "stop")

        self.assertEqual(
            sorted(record["early_checkpoint"]["decision"] for record in self.trial_records()),
            ["continue", "redesign", "remove"],
        )

    def test_an_early_checkpoint_that_stops_the_pass_refuses_the_next_review(self):
        self.first_review()
        self.assertEqual(self.checkpoint("stop", "The user stops.", decided_by="user").returncode, 0)
        self.commit("fixed\n", "Fix the value")
        saved = self.state_path.read_bytes()

        self.assertIn("the checkpoint after review 1 stopped the pass", self.loop()["reason"])
        self.assert_refused_in_place(self.continue_review(), "pass has stopped", saved, 1)

    def test_another_trigger_at_the_first_review_runs_the_ordinary_checkpoint(self):
        state = self.first_review()
        self.verdict(state["run_id"], 1, reverses_fix=True)
        self.assertEqual(self.trial_records(), [])

        self.assertEqual(self.checkpoint("continue", "One rule.").returncode, 0)
        self.verdict(state["run_id"], 1, reverses_fix=False)

        loop = self.loop()
        self.assertEqual(loop["next_action"], "fix")
        self.assertEqual(loop["checkpoint"]["review"], 1)
        self.assertIsNone(loop["early_checkpoint"])
        self.assertEqual(self.trial_records(), [])

    def test_another_namespace_gets_no_early_checkpoint(self):
        namespace = ("--namespace", "address-pr-reviews")
        self.findings(*[FINDING] * 7)
        state = self.assert_success(self.run_review(*namespace))
        for n in range(1, 8):
            self.verdict(state["run_id"], n, namespace="address-pr-reviews")

        self.assertEqual(self.output(self.invoke("status", *namespace))["loop"]["next_action"], "fix")

    def test_a_pass_from_before_the_trial_gets_no_early_checkpoint(self):
        run_id = self.first_review(*["confirmed"] * 6, "dismissed")["run_id"]
        log = json.loads(self.fix_log_path.read_text())
        del log["early_checkpoint"], log["early_checkpoint_trial"], log["early_checkpoint_due"]
        self.fix_log_path.write_text(json.dumps(log))
        self.verdict(run_id, 7)

        self.assertEqual(self.loop()["next_action"], "fix")

    def empty_trial(self):
        for path in (self.root / "trial").glob("*.json"):
            path.unlink()

    def test_the_trial_ends_after_five_pull_requests(self):
        rows = [
            ((1, 2, 3, 4), "checkpoint"),
            ((1, 2, 3, 4, 5), "fix"),
            ((1, 1, 2, 3, 4), "checkpoint"),
            ((1, 2, 3, 4, 123), "checkpoint"),
        ]
        run_id = self.first_review()["run_id"]
        for used, action in rows:
            with self.subTest(used=used):
                self.verdict(run_id, 7, verdict="dismissed")
                self.empty_trial()
                self.use_trial(*used)
                self.verdict(run_id, 7)

                self.assertEqual(self.loop()["next_action"], action)

    def test_an_unreadable_trial_record_counts_as_a_use(self):
        run_id = self.first_review()["run_id"]
        for contents in ("{", "[]", "{}", '{"pr_url": null}'):
            with self.subTest(contents):
                self.verdict(run_id, 7, verdict="dismissed")
                self.empty_trial()
                self.use_trial(1, 2, 3, 4)
                (self.root / "trial/broken.json").write_text(contents)
                self.verdict(run_id, 7)

                self.assertEqual(self.loop()["next_action"], "fix")

    def test_an_early_checkpoint_that_is_due_stays_due_when_other_pull_requests_use_up_the_trial(self):
        self.use_trial(1, 2, 3, 4)
        state = self.first_review()
        self.use_trial(5, 6)
        self.verdict(state["run_id"], 1, test="tests/test_value.py::test_value")

        self.assertEqual(self.loop()["next_action"], "checkpoint")
        self.assertEqual(self.checkpoint("stop", "The user stops.", decided_by="user").returncode, 0)
        self.assertEqual(self.loop()["next_action"], "stop")

    def test_a_later_verdict_does_not_change_whether_the_early_checkpoint_is_due(self):
        trial = self.root / "trial"

        def full():
            self.empty_trial()
            self.use_trial(1, 2, 3, 4, 5)

        def reopened():
            trial.chmod(0o700)
            self.empty_trial()

        def unwritable():
            trial.mkdir(exist_ok=True)
            self.empty_trial()
            trial.chmod(0o500)

        rows = {
            "due, then full": (reopened, full, "checkpoint"),
            "due, then unwritable": (reopened, lambda: trial.chmod(0o500), "checkpoint"),
            "full, then open": (full, reopened, "fix"),
            "unwritable, then writable": (unwritable, reopened, "fix"),
        }
        run_id = self.first_review()["run_id"]
        self.addCleanup(trial.chmod, 0o700)
        for name, (before, after, action) in rows.items():
            with self.subTest(name):
                trial.chmod(0o700)
                self.verdict(run_id, 7, verdict="dismissed")
                before()
                self.verdict(run_id, 7)
                self.assertEqual(self.loop()["next_action"], action)
                after()

                self.verdict(run_id, 1, test="tests/test_value.py::test_value")

                self.assertEqual(self.loop()["next_action"], action)

    def test_a_due_checkpoint_releases_the_trial_when_its_record_cannot_be_removed(self):
        run_id = self.first_review()["run_id"]
        (self.root / "trial").chmod(0o500)
        self.addCleanup((self.root / "trial").chmod, 0o700)

        self.verdict(run_id, 1, verdict="dismissed")

        self.assertEqual(self.loop()["next_action"], "fix")

    def test_a_decided_early_checkpoint_keeps_its_record_when_a_verdict_changes(self):
        run_id = self.first_review()["run_id"]
        self.assertEqual(self.checkpoint("continue", "One rule.").returncode, 0)

        self.verdict(run_id, 1, verdict="dismissed")

        (record,) = self.trial_records()
        self.assertEqual(record["early_checkpoint"]["decision"], "continue")
        self.assertEqual(record["reviews"][0]["confirmed"], 6)

    def test_a_pass_past_its_first_review_does_not_use_the_trial(self):
        self.use_trial(1, 2, 3, 4, 5)
        self.first_review()
        self.empty_trial()
        self.findings(FINDING)
        self.commit("fixed\n", "Fix the value")
        state = self.assert_success(self.continue_review())

        self.verdict(state["run_id"], origin="incomplete")

        self.assertEqual(self.trial_records(), [])

    def test_a_due_checkpoint_uses_the_trial_until_the_review_confirms_fewer_findings(self):
        state = self.first_review()
        (record,) = self.trial_records()
        self.assertEqual((record["pr_url"], record["early_checkpoint"]), (PR_URL, None))

        self.verdict(state["run_id"], 1, verdict="dismissed")

        self.assertEqual(self.trial_records(), [])
        self.assertEqual(self.loop()["next_action"], "fix")

    def test_a_use_that_the_trial_cannot_record_gets_no_early_checkpoint(self):
        trial = self.root / "trial"
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()

        def read_only():
            trial.mkdir()
            trial.chmod(0o500)
            self.addCleanup(trial.chmod, 0o700)

        rows = {
            "a file": lambda: trial.write_text("a file, not a folder"),
            "a symlink": lambda: trial.symlink_to(elsewhere),
            "a read-only folder": read_only,
        }
        run_id = self.first_review()["run_id"]
        for name, make in rows.items():
            with self.subTest(name):
                self.verdict(run_id, 7, verdict="dismissed")
                if trial.is_symlink() or trial.is_file():
                    trial.unlink()
                elif trial.exists():
                    trial.rmdir()
                make()

                result = self.invoke(
                    "verdict", "--run", run_id, "--finding", "7", "--verdict", "confirmed",
                    "--reason", "It breaks.", "--mechanism", "value", "--origin", "new",
                )

                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("WARNING: cannot record this use of the early checkpoint trial", result.stderr)
                self.assertEqual(self.loop()["next_action"], "fix")

    def test_a_trial_use_is_recorded_outside_the_worktree_and_follows_the_pass(self):
        del self.env["EARLY_CHECKPOINT_TRIAL_DIR"]
        (self.root / "trial").symlink_to(self.home / ".local/state/early-checkpoint-trial")
        first = self.first_review(*["confirmed"] * 7, "dismissed")

        self.assertEqual(self.checkpoint("redesign", "One rule.", "value", decided_by="fable").returncode, 0)
        self.findings(FINDING)
        self.commit("redesign\n", "Redesign")
        second = self.assert_success(self.continue_review())
        self.assertEqual(
            [(r["confirmed"], r["unverified"]) for r in self.trial_records()[0]["reviews"]], [(7, 0), (0, 1)]
        )
        self.verdict(second["run_id"], origin="incomplete")

        shutil.rmtree(self.repo)
        (record,) = self.trial_records()
        self.assertEqual(record["pr_url"], PR_URL)
        self.assertEqual(record["early_checkpoint"]["decision"], "redesign")
        self.assertEqual(record["early_checkpoint"]["decided_by"], "fable")
        self.assertIsNone(record["checkpoint"])
        self.assertEqual(
            [(r["run_id"], r["findings"], r["confirmed"], r["unverified"]) for r in record["reviews"]],
            [(first["run_id"], 8, 7, 0), (second["run_id"], 1, 1, 0)],
        )

    def test_a_trial_record_that_cannot_be_written_keeps_the_decision_and_warns(self):
        self.first_review()
        (self.root / "trial").chmod(0o500)
        self.addCleanup((self.root / "trial").chmod, 0o700)

        result = self.checkpoint("continue", "One rule.")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("WARNING: cannot record this use of the early checkpoint trial", result.stderr)
        self.assertEqual(self.loop()["early_checkpoint"]["decision"], "continue")

    def test_a_confirmed_finding_after_the_cap_stops_the_pass(self):
        first = self.assert_success(self.run_review("--max-fix-rounds", "1"))
        self.verdict(first["run_id"])
        self.commit("fixed\n", "Fix the value")
        second = self.assert_success(self.continue_review())
        self.verdict(second["run_id"], origin="incomplete")
        self.commit("user fix\n", "User fix")
        saved = self.state_path.read_bytes()

        loop = self.loop()
        self.assertEqual(loop["next_action"], "stop")
        self.assertIn("the cap is 1", loop["reason"])
        self.assert_refused_in_place(self.continue_review(), "pass has stopped", saved, 2)

    def test_a_review_of_a_user_fix_at_the_cap_replaces_the_capped_review(self):
        first = self.assert_success(self.run_review("--max-fix-rounds", "1"))
        self.verdict(first["run_id"])
        self.commit("fixed\n", "Fix the value")
        second = self.assert_success(self.continue_review())
        self.verdict(second["run_id"], origin="incomplete")
        self.commit("user fix\n", "User fix")

        third = self.assert_success(
            self.continue_review("--fixes-run", first["run_id"], "--base", first["input_sha"])
        )

        log = json.loads(self.fix_log_path.read_text())
        self.assertEqual([r["run_id"] for r in log["rounds"]], [first["run_id"], third["run_id"]])

    def redesigned(self, *mechanisms):
        """Runs three reviews that confirm a regression in one mechanism, then commits a redesign of the named mechanisms."""
        self.chain(
            [("high", "wildcard", "new")],
            [("high", "wildcard", "regression")],
            [("high", "wildcard", "regression")],
        )
        result = self.checkpoint("redesign", "Compare in Unicode space.", *mechanisms, decided_by="fable")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.commit("redesign\n", "Redesign")

    def test_a_finding_in_a_redesigned_mechanism_after_the_checkpoint_stops_the_pass(self):
        self.redesigned("wildcard")
        self.findings(FINDING, dict(FINDING, title="Elsewhere"))
        fourth = self.assert_success(self.continue_review())
        self.verdict(fourth["run_id"], 1, mechanism="ordering", origin="new")
        self.verdict(fourth["run_id"], 2, verdict="dismissed", reason="No.")
        self.assertEqual(self.loop()["next_action"], "fix")

        self.verdict(fourth["run_id"], 1, mechanism="wildcard", origin="regression")

        loop = self.loop()
        self.assertEqual(loop["next_action"], "stop")
        self.assertIn("after the checkpoint's redesign", loop["reason"])

    def test_the_fixer_warning_names_a_session_that_wrote_its_own_fixes(self):
        first = self.fixed_review()

        state = self.assert_success(
            self.continue_review("--session-model", "claude-opus-5-5")
        )

        self.assertIn("WARNING: claude-opus-5-5 verified the findings and wrote the fixes", state["fixer_warning"])
        self.assertEqual(self.loop()["warnings"], [state["fixer_warning"]])
        self.assertNotIn("fixer_warning", first)
        for session in ("claude-fable-5-2", "gpt-6.2-astra"):
            with self.subTest(session):
                self.verdict(state["run_id"])
                result = self.invoke("run", "--pr-url", PR_URL, "--fixed-by", session, "--session-model", session)
                state = self.assert_success(result)
                self.assertNotIn("fixer_warning", state)

    def test_a_checkpoint_that_stops_the_pass_refuses_the_next_review(self):
        self.chain(
            [("high", "parser", "new")],
            [("medium", "parser", "incomplete")],
            [("low", "parser", "pre-existing")],
        )
        result = self.checkpoint("stop", "Not converging.", decided_by="user")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.commit("fix 2\n", "Fix round 2")
        saved = self.state_path.read_bytes()

        loop = self.loop()
        self.assertEqual(loop["next_action"], "stop")
        self.assertIn("stopped the pass", loop["reason"])
        self.assert_refused_in_place(self.continue_review(), "pass has stopped", saved, 3)

    def test_a_redesign_without_a_mechanism_stops_on_a_finding_in_any_mechanism(self):
        self.redesigned()
        fourth = self.assert_success(self.continue_review())

        self.verdict(fourth["run_id"], mechanism="ordering", origin="new")

        self.assertEqual(self.loop()["next_action"], "stop")

    def test_a_review_replaces_the_last_review_only_when_no_record_is_lost(self):
        """Each row is the state of review 3, whether HEAD moved past it, and a request that names review 2 as the parent."""
        rows = [
            (True, None, True, "explicit", "replaced"),
            (True, None, False, "explicit", "reused"),
            (True, None, False, "implicit", "reused"),
            (True, None, False, "another session", "replaced"),
            (False, None, True, "explicit", "without a verdict: 1"),
            (False, None, False, "explicit", "reused"),
            (False, None, False, "implicit", "reused"),
            (False, None, False, "another session", "without a verdict: 1"),
        ]
        for decision in ("continue", "redesign", "remove", "stop"):
            discard = f"discard the checkpoint that recorded {decision}"
            rows += [
                (True, decision, True, "explicit", discard),
                (True, decision, False, "explicit", "reused"),
                (True, decision, False, "implicit", "reused"),
                (True, decision, False, "another session", discard),
            ]
        for verdicts, decision, moved, request, expected in rows:
            with self.subTest(verdicts=verdicts, checkpoint=decision, moved=moved, request=request, expected=expected):
                runs = self.chain([("high", "parser", "new")], [("high", "parser", "incomplete")])
                self.commit("fix 1\n", "Fix round 1")
                self.findings(FINDING)
                runs.append(self.assert_success(self.continue_review()))
                if verdicts:
                    self.verdict(runs[2]["run_id"], mechanism="parser", origin="incomplete")
                arguments = {
                    "explicit": ("--fixes-run", runs[1]["run_id"], "--base", runs[1]["input_sha"]),
                    "implicit": (),
                    "another session": ("--session-model", "gpt-5.6-sol"),
                }[request]
                if decision:
                    self.assertEqual(self.checkpoint(decision, "Decided.", decided_by="user").returncode, 0)
                if moved:
                    self.commit(f"user fix {decision} {verdicts}\n", "User fix")
                saved = self.state_path.read_bytes()
                log = self.fix_log_path.read_bytes()
                reviews = len(self.reviews())

                result = self.continue_review(*arguments)

                if expected == "reused":
                    self.assertEqual(self.assert_success(result)["run_id"], runs[2]["run_id"])
                    self.assertEqual(len(self.reviews()), reviews)
                    self.assertEqual(self.fix_log_path.read_bytes(), log)
                elif expected == "replaced":
                    third = self.assert_success(result)
                    self.assertNotEqual(third["run_id"], runs[2]["run_id"])
                    self.assertEqual(len(self.reviews()), reviews + 1)
                    rounds = json.loads(self.fix_log_path.read_text())["rounds"]
                    self.assertEqual([r["run_id"] for r in rounds], [runs[0]["run_id"], runs[1]["run_id"], third["run_id"]])
                else:
                    self.assert_refused_in_place(result, expected, saved, reviews)
                    self.assertEqual(self.fix_log_path.read_bytes(), log)

    def test_a_review_replaces_a_review_that_follows_the_checkpoint(self):
        runs = self.chain(
            [("high", "parser", "new")],
            [("high", "parser", "incomplete")],
            [("medium", "parser", "incomplete")],
        )
        self.assertEqual(self.checkpoint("continue", "Converging.").returncode, 0)
        self.commit("fix 2\n", "Fix round 2")
        fourth = self.assert_success(self.continue_review())
        self.verdict(fourth["run_id"], origin="incomplete")
        self.commit("user fix\n", "User fix")

        self.assert_success(
            self.continue_review("--fixes-run", runs[2]["run_id"], "--base", runs[2]["input_sha"])
        )

        log = json.loads(self.fix_log_path.read_text())
        self.assertEqual(log["checkpoint"]["decision"], "continue")
        self.assertEqual(len(log["rounds"]), 4)

    def test_the_checkout_must_still_hold_the_reviewed_commit(self):
        cases = {
            "the reviewed head": ((), "fix"),
            "a commit on the reviewed head": (("commit", "-q", "--allow-empty", "-m", "Fix"), "review"),
            "a soft reset that keeps the reviewed changes staged": (("reset", "-q", "--soft", "HEAD^"), "fix"),
            "a soft reset and an unstaged edit": (("reset", "-q", "--soft", "HEAD^"), "fix", "unstaged"),
            "a soft reset and another staged edit": (("reset", "-q", "--soft", "HEAD^"), "stop", "staged"),
            "a soft reset and a staged edit to a tracked note": (("reset", "-q", "--soft", "HEAD^"), "fix", "note"),
            "a rebase that drops the reviewed commit": (("reset", "-q", "--hard", "HEAD^"), "stop"),
            "a dropped commit and an unstaged edit to another file": (("reset", "-q", "--hard", "HEAD^"), "stop", "unstaged"),
            "a dropped commit and a staged edit to another file": (("reset", "-q", "--hard", "HEAD^"), "stop", "staged"),
            "an amended reviewed commit": (("commit", "-q", "--amend", "-m", "Reword"), "stop"),
        }
        (self.repo / "other.txt").write_text("other\n")
        (self.repo / ".notes").mkdir(exist_ok=True)
        (self.repo / ".notes/local.md").write_text("note\n")
        self.git("add", "-f", "other.txt", ".notes/local.md")
        self.git("commit", "-qm", "Add another file")
        for name, (command, action, *edit) in cases.items():
            with self.subTest(name):
                self.commit(f"{name}\n", "Change the value")
                first = self.assert_success(self.run_review(base="HEAD^"))
                self.verdict(first["run_id"])
                if command:
                    self.git(*command)
                if edit == ["note"]:
                    (self.repo / ".notes/local.md").write_text(f"{name}\n")
                    self.git("add", "-f", ".notes/local.md")
                elif edit:
                    (self.repo / "other.txt").write_text(f"{name}\n")
                if edit == ["staged"]:
                    self.git("add", "other.txt")

                loop = self.loop()

                self.assertEqual(loop["next_action"], action, loop["reason"])
                if action == "stop":
                    self.assertIn("no longer holds", loop["reason"])
                    self.assertEqual(loop["fix_commits"], 0)
                    self.commit(f"fix on {name}\n", "Fix the value")
                    self.assertEqual(self.loop()["next_action"], "stop")
                self.git("reset", "-q", "--hard")

    def test_a_second_verdict_that_adds_a_test_keeps_the_other_fields(self):
        first = self.assert_success(self.run_review())
        self.verdict(first["run_id"], rule="Every read returns the stored value.", reverses_fix=True)

        result = self.invoke("verdict", "--run", first["run_id"], "--finding", "1", "--verdict", "confirmed",
                             "--reason", "The input breaks it.", "--test", "tests/test_value.py::test_reads_the_stored_value")
        self.assertEqual(result.returncode, 0, result.stderr)
        finding = self.output(result)

        self.assertEqual((finding["mechanism"], finding["origin"]), ("value", "new"))
        self.assertEqual(finding["rule"], "Every read returns the stored value.")
        self.assertTrue(finding["reverses_fix"])
        self.assertEqual(finding["test"], "tests/test_value.py::test_reads_the_stored_value")
        self.assertFalse(self.verdict(first["run_id"], reverses_fix=False)["reverses_fix"])
        self.assertEqual(self.loop()["next_action"], "fix")
        changed = self.verdict(first["run_id"], verdict="dismissed", reason="A guard catches it.")
        self.assertIsNone(changed["rule"])
        self.assertFalse(changed["reverses_fix"])

    def test_a_review_without_a_fix_log_runs_again_instead_of_being_reused(self):
        first = self.assert_success(self.run_review())
        self.fix_log_path.unlink()

        saved = self.state_path.read_bytes()

        self.assert_refused_in_place(self.continue_review(), "no pass is under way", saved, 1)
        again = self.assert_success(self.run_review())

        self.assertNotEqual(again["run_id"], first["run_id"])
        self.verdict(again["run_id"])

    def test_a_review_that_finished_without_a_fix_log_starts_no_pass(self):
        attempts = {}
        for name in ("older", "current"):
            self.commit(f"{name}\n", "Change the value")
            attempts[name] = self.assert_success(self.run_review(base="HEAD^"))
        self.fix_log_path.unlink()
        self.commit("fixed\n", "Fix the value")
        saved = self.state_path.read_bytes()

        for name, arguments in (
            ("older", ("--pr-url", PR_URL)),
            ("older", ("--pr-url", PR_URL, *FIXED_BY)),
            ("current", ("--pr-url", PR_URL, *FIXED_BY)),
            ("current", ("--pr-url", PR_URL[:-1] + "9", *FIXED_BY)),
        ):
            with self.subTest(name, arguments=arguments):
                run = attempts[name]
                refused = self.invoke("run", *arguments, "--fixes-run", run["run_id"], "--base", run["input_sha"])

                self.assert_refused_in_place(refused, "No fix log exists", saved, 2)
                self.assertFalse(self.fix_log_path.exists())
        verdict = self.invoke("verdict", "--run", attempts["current"]["run_id"], "--finding", "1",
                              "--verdict", "dismissed", "--reason", "No.")
        self.assertIn("No fix log exists", verdict.stderr)
        again = self.assert_success(self.run_review())
        self.assertEqual((again["round"], again["fix_commits"]), (1, 0))
        self.verdict(again["run_id"])

    def test_a_continuing_review_avoids_the_model_that_wrote_the_fixes(self):
        self.fixed_review()

        state = self.assert_success(self.invoke(
            "run", "--pr-url", PR_URL, "--reviewer", "claude",
            "--session-model", "claude-opus-5-5", "--fixed-by", "claude-fable-5-2"))
        self.verdict(state["run_id"])
        again = self.assert_success(self.invoke(
            "run", "--pr-url", PR_URL, "--reviewer", "claude",
            "--session-model", "claude-opus-5-5", "--fixed-by", "claude-opus-5-5"))

        self.assertEqual(state["model"], "opus")
        self.assertNotEqual(again["run_id"], state["run_id"])
        self.assertEqual(again["model"], "fable")

    def test_a_verdict_is_refused_while_a_review_runs(self):
        first = self.assert_success(self.run_review())
        with open(self.repo / ".notes/go-correctness-review.lock", "a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = self.invoke("verdict", "--run", first["run_id"], "--finding", "1",
                                 "--verdict", "dismissed", "--reason", "No.")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("A review is running", result.stderr)


    def test_fixes_run_names_only_the_last_review_or_the_one_before_it(self):
        runs = self.chain(
            [("high", "parser", "new")],
            [("medium", "parser", "incomplete")],
            [("low", "parser", "incomplete")],
        )
        self.commit("user fix\n", "User fix")
        saved = self.state_path.read_bytes()

        self.assert_refused_in_place(
            self.continue_review("--fixes-run", runs[0]["run_id"], "--base", runs[0]["input_sha"]),
            "replaces only the last review",
            saved,
            3,
        )
        self.assertEqual(len(json.loads(self.fix_log_path.read_text())["rounds"]), 3)
        self.assert_success(
            self.continue_review("--fixes-run", runs[1]["run_id"], "--base", runs[1]["input_sha"])
        )

    def test_the_prompt_states_the_checkpoint_and_keeps_every_rule(self):
        for decision, mechanisms in (("continue", ()), ("redesign", ("keys",)), ("remove", ("keys",)), ("remove", ())):
            with self.subTest(decision, mechanisms=mechanisms):
                self.findings(FINDING, dict(FINDING, title="Blank"), dict(FINDING, title="Ordering"))
                self.commit(f"{decision} {mechanisms}\n", "Change the value")
                first = self.assert_success(self.run_review(base="HEAD^"))
                self.verdict(first["run_id"], 1, mechanism="keys", rule="Reject a duplicate key.", reverses_fix=True)
                self.verdict(first["run_id"], 2, mechanism="keys", rule="Reject a blank key.")
                self.verdict(first["run_id"], 3, mechanism="ordering", rule="Sort by id.")
                reason = f"Only blank keys change under this {decision}."
                self.assertEqual(self.checkpoint(decision, reason, *mechanisms, decided_by="user").returncode, 0)
                self.commit(f"after {decision} {mechanisms}\n", "Fix the value")

                self.assert_success(self.continue_review())

                prompt = self.reviews()[-1]["prompt"]
                self.assertIn(
                    "<decisions>\n- Reject a duplicate key.\n- Reject a blank key.\n- Sort by id.\n</decisions>", prompt
                )
                start = prompt.index("<checkpoint>") + len("<checkpoint>")
                stated = json.loads(prompt[start : prompt.index("</checkpoint>")])
                self.assertEqual(
                    stated, {"review": 1, "decision": decision, "mechanisms": list(mechanisms), "reason": reason}
                )

    def test_a_redesign_or_a_removal_is_refused_once_a_commit_follows_the_review(self):
        self.chain(
            [("high", "parser", "new")],
            [("high", "parser", "incomplete")],
            [("high", "parser", "incomplete")],
        )
        self.commit("third patch\n", "Third patch")

        for decision in ("redesign", "remove"):
            with self.subTest(decision):
                result = self.checkpoint(decision, "Change the design.", "parser")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("before any fix", result.stderr)
                self.assertIsNone(json.loads(self.fix_log_path.read_text())["checkpoint"])
        self.assertEqual(self.checkpoint("stop", "The user stops.").returncode, 0)

    def test_a_checkpoint_mechanism_must_be_one_the_pass_confirmed(self):
        self.chain(
            [("high", "key lookup", "new")],
            [("high", "key lookup", "regression")],
            [("high", "key lookup", "regression")],
        )

        for mechanisms in (("key lookp",), ("key lookup", "Key Lookup")):
            with self.subTest(mechanisms):
                result = self.checkpoint("redesign", "One lookup.", *mechanisms)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("names no mechanism of a confirmed finding", result.stderr)
        self.assertEqual(self.checkpoint("redesign", "One lookup.", "key lookup").returncode, 0)

    def test_the_cap_is_the_one_the_last_run_named(self):
        first = self.assert_success(self.run_review("--max-fix-rounds", "1"))
        self.assertEqual(self.loop()["cap"], 1)
        for arguments, cap in ((("--max-fix-rounds", "2"), 2), ((), 5), (("--max-fix-rounds", "1"), 1)):
            with self.subTest("a reused first review", arguments=arguments):
                again = self.assert_success(self.run_review(*arguments))
                self.assertEqual((again["run_id"], again["cap"], self.loop()["cap"]), (first["run_id"], cap, cap))

        self.verdict(first["run_id"])
        self.commit("fixed\n", "Fix the value")
        second = self.assert_success(self.continue_review())
        self.assertEqual(second["cap"], 1)
        self.verdict(second["run_id"], origin="incomplete")
        self.assertEqual(self.assert_success(self.continue_review())["cap"], 1)
        self.commit("fixed again\n", "Fix again")
        self.assertIn("pass has stopped", self.continue_review().stderr)

        third = self.assert_success(self.continue_review("--max-fix-rounds", "2"))
        self.assertEqual((third["round"], third["fix_commits"], third["cap"]), (3, 2, 2))
        self.verdict(third["run_id"], origin="incomplete")
        self.commit("fixed a third time\n", "Fix a third time")
        self.assertIn("the cap is 2", self.loop()["reason"])

        refused = self.continue_review("--max-fix-rounds", "5")

        self.assertIn("The checkpoint has not run", refused.stderr)
        self.assertEqual(self.loop()["cap"], 5)
        self.assertEqual(self.checkpoint("continue", "The user raised the cap.").returncode, 0)
        fourth = self.assert_success(self.continue_review())
        self.assertEqual((fourth["round"], fourth["cap"]), (4, 5))

    def test_a_refused_run_sets_the_cap_only_when_it_names_the_pass(self):
        older = self.assert_success(self.run_review())
        self.commit("more\n", "Change the value again")
        runs = self.chain(
            [("high", "parser", "new")],
            [("medium", "parser", "incomplete")],
            [("low", "parser", "incomplete")],
        )
        self.commit("fix 2\n", "Fix round 2")
        last = ("--fixes-run", runs[2]["run_id"])
        rows = (
            ("another pull request", ("--pr-url", PR_URL[:-1] + "9", *FIXED_BY), "another pull request", 5),
            ("no --fixed-by", ("--pr-url", PR_URL, *last), "needs --fixed-by", 5),
            ("a review of an earlier pass", ("--pr-url", PR_URL, *FIXED_BY, "--fixes-run", older["run_id"]), "does not hold", 5),
            ("a review before the last two", ("--pr-url", PR_URL, *FIXED_BY, "--fixes-run", runs[0]["run_id"]), "replaces only the last review", 5),
            ("a base the parent did not read", ("--pr-url", PR_URL, *FIXED_BY, *last, "--base", runs[1]["input_sha"]), "the head that review", 5),
            ("the last review, whose checkpoint is due", ("--pr-url", PR_URL, *FIXED_BY, *last), "The pass has stopped", 1),
        )
        for name, arguments, message, cap in rows:
            with self.subTest(name):
                refused = self.invoke("run", *arguments, "--max-fix-rounds", "1")

                self.assertIn(message, refused.stderr)
                self.assertEqual(self.loop()["cap"], cap)

    def test_a_verdict_changes_only_for_the_last_review_of_the_pass(self):
        runs = self.chain(
            [("high", "parser", "new"), ("high", "parser", "new")],
            [("high", "parser", "incomplete")],
            [("medium", "parser", "incomplete")],
        )
        first, second, third = (run["run_id"] for run in runs)
        changes = (
            ("the last review's verdict", third, {"verdict": "dismissed", "reason": "A guard catches it."}, True),
            ("a test added to the last review's verdict", third, {"mechanism": "parser", "origin": "incomplete", "test": "t.py::test_read"}, True),
            ("a test added to an earlier verdict", first, {"mechanism": "parser", "test": "t.py::test_read"}, False),
            ("an earlier finding dismissed", first, {"verdict": "dismissed", "reason": "A guard catches it."}, False),
            ("the parent's only finding dismissed", second, {"verdict": "dismissed", "reason": "A guard catches it."}, False),
            ("an earlier reason", second, {"mechanism": "parser", "origin": "incomplete", "reason": "Another reason."}, False),
            ("an earlier rule", second, {"mechanism": "parser", "origin": "incomplete", "rule": "Every read returns the stored value."}, False),
            ("an earlier mechanism", second, {"mechanism": "lexer", "origin": "incomplete"}, False),
        )
        for name, run_id, change, allowed in changes:
            with self.subTest(name):
                before = self.fix_log_path.read_bytes()
                arguments = ["verdict", "--run", run_id, "--finding", "1", "--verdict", change.pop("verdict", "confirmed")]
                for field, value in {"reason": "The input breaks it.", **change}.items():
                    arguments += ["--" + field, value]

                result = self.invoke(*arguments)

                if allowed:
                    self.assertEqual(result.returncode, 0, result.stderr)
                else:
                    self.assertIn("the last review of this pass", result.stderr)
                    self.assertEqual(self.fix_log_path.read_bytes(), before)
                    self.assertEqual(self.loop()["next_action"], "checkpoint")
                self.assertFalse(self.output(self.invoke("status"))["stale"])
                self.assertEqual(self.assert_success(self.continue_review())["run_id"], third)
                self.fix_log_path.write_bytes(before)

    def test_a_commit_after_a_review_that_confirms_nothing_is_no_fix_commit(self):
        first = self.assert_success(self.run_review())
        self.verdict(first["run_id"], verdict="dismissed", reason="A guard catches it.")
        self.commit("other\n", "Unrelated")

        loop = self.loop()

        self.assertEqual((loop["next_action"], loop["fix_commits"]), ("stop", 0))

    def test_a_verdict_keeps_the_dimensions_and_the_changed_rows(self):
        first = self.assert_success(self.run_review())
        self.verdict(first["run_id"], dimensions="state: active, paused", changed_rows="paused: False to True")

        finding = self.verdict(first["run_id"], test="tests/test_value.py::test_read")

        self.assertEqual(finding["dimensions"], "state: active, paused")
        self.assertEqual(finding["changed_rows"], "paused: False to True")
        log = json.loads(self.fix_log_path.read_text())
        self.assertEqual(log["rounds"][0]["findings"][0]["changed_rows"], "paused: False to True")

    def test_fix_lines_count_a_file_whose_name_holds_a_line_separator(self):
        self.git("config", "core.quotePath", "false")
        first = self.assert_success(self.run_review())
        self.verdict(first["run_id"])
        names = ["a\u2028b.txt", "a\u2029b.txt", "a\u0085b.txt", "a\x1cb.txt", "a\tb.txt"]
        for name in names:
            (self.repo / name).write_text("one\n")
        self.git("add", "-A")
        self.commit("fixed\n", "Fix the value")

        self.assert_success(self.continue_review())

        log = json.loads(self.fix_log_path.read_text())
        self.assertEqual(log["rounds"][1]["fix_lines_changed"], len(names) + 2)

    def test_a_finished_run_prints_the_round_the_fix_commits_and_the_cap(self):
        first = self.assert_success(self.run_review("--max-fix-rounds", "2"))
        self.assertEqual((first["round"], first["fix_commits"], first["cap"]), (1, 0, 2))
        self.verdict(first["run_id"])
        self.commit("fixed\n", "Fix the value")

        second = self.assert_success(self.continue_review())

        self.assertEqual((second["round"], second["fix_commits"], second["cap"]), (2, 1, 2))

    def test_notes_symlink_is_refused(self):
        target = self.root / "elsewhere"
        target.mkdir()
        (self.repo / ".notes").symlink_to(target, target_is_directory=True)

        result = self.run_review()

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("symlink", result.stderr)
        self.assertEqual(list(target.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
