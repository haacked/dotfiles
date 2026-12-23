"""Tests for bin/posthog-dev-cleanup. Every docker and mutagen call goes to a fake."""

import contextlib
import datetime as dt
import importlib.machinery
import importlib.util
import io
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "posthog-dev-cleanup"
LOADER = importlib.machinery.SourceFileLoader("posthog_dev_cleanup", str(SCRIPT))
SPEC = importlib.util.spec_from_loader("posthog_dev_cleanup", LOADER)
cleanup = importlib.util.module_from_spec(SPEC)
# The dataclass decorator looks its module up here.
sys.modules["posthog_dev_cleanup"] = cleanup
LOADER.exec_module(cleanup)

DAY = 24 * 60 * 60
OLD = 4 * DAY
RECENT = 2 * DAY
EVENING = dt.datetime(2026, 12, 22, 19, 30)
WORKDAY = dt.datetime(2026, 12, 22, 9, 0)


class FakeMachine:
    """Answers the commands that the script runs. A hook sees each command first and can change the state."""

    def __init__(self):
        self.postgres = {}
        self.clickhouse = {}
        self.syncs = []
        self.log_start_age = 10 * DAY
        self.log_end_age = 1
        self.running = {cleanup.POSTGRES_CONTAINER: "true", cleanup.CLICKHOUSE_CONTAINER: "true"}
        self.errors = {}
        self.removed = []
        self.calls = []
        self.hook = lambda command: None

    def add_postgres(self, name, created_age=OLD, connections=0, sequences=5, unreadable=0, used_age=OLD):
        self.postgres[name] = {
            "catalog": {"name": name, "created_age": created_age, "connections": connections},
            "probe": {
                "sequences": sequences,
                "unreadable": unreadable,
                "used_age": used_age if sequences else None,
            },
        }

    def add_clickhouse(self, name, used_age=OLD, changed_age=OLD):
        self.clickhouse[name] = {"name": name, "used_age": used_age, "changed_age": changed_age}

    def add_sync(self, identifier, path, protocol="local"):
        self.syncs.append({"identifier": identifier, "alpha": {"protocol": protocol, "path": str(path)}})

    def run(self, args, input="", env=None, **_):
        command = " ".join(args) + "\n" + input
        self.calls.append(command)
        self.hook(command)
        for pattern, error in self.errors.items():
            if re.search(pattern, command):
                if isinstance(error, Exception):
                    raise error
                return subprocess.CompletedProcess(args, 1, "", error)
        return subprocess.CompletedProcess(args, 0, self.answer(args, input, env), "")

    def answer(self, args, sql, env):
        if args[0] == str(cleanup.MUTAGEN):
            assert env["MUTAGEN_DISABLE_AUTOSTART"] == "1"
            if args[1:3] == ["sync", "list"]:
                return json.dumps(self.syncs or None)
            assert args[1:3] == ["sync", "terminate"], args
            self.removed.append(args[3])
            self.syncs = [sync for sync in self.syncs if sync["identifier"] != args[3]]
            return ""
        if args[:2] == ["docker", "inspect"]:
            return self.running[args[-1]] + "\n"
        assert args[:3] == ["docker", "exec", "-i"], args
        if args[3] == cleanup.POSTGRES_CONTAINER:
            return self.answer_postgres(args[args.index("-d") + 1], sql)
        return self.answer_clickhouse(sql)

    def answer_postgres(self, database, sql):
        if sql == "CHECKPOINT":
            return ""
        if sql == cleanup.POSTGRES_CATALOG_SQL:
            return "\n".join(json.dumps(facts["catalog"]) for facts in self.postgres.values())
        if sql == cleanup.POSTGRES_SEQUENCES_SQL:
            return json.dumps(self.postgres[database]["probe"])
        name = re.fullmatch(r'DROP DATABASE IF EXISTS "(\w+)"', sql)[1]
        assert database == "postgres"
        self.removed.append(name)
        self.postgres.pop(name, None)
        return ""

    def answer_clickhouse(self, sql):
        if sql == "SYSTEM FLUSH LOGS query_log":
            return ""
        if sql == cleanup.CLICKHOUSE_SQL:
            log = {"log_start_age": self.log_start_age, "log_end_age": self.log_end_age}
            return "\n".join(json.dumps({**row, **log}) for row in self.clickhouse.values())
        name = re.fullmatch(r"DROP DATABASE IF EXISTS `(\w+)` SYNC", sql)[1]
        self.removed.append(name)
        self.clickhouse.pop(name, None)
        return ""


class CleanupTest(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.home = Path(home.name)
        self.worktrees = self.home / "dev/worktrees"
        self.worktrees.mkdir(parents=True)
        mutagen = self.home / "mutagen"
        mutagen.touch()
        for name, value in {"WORKTREES": self.worktrees, "MUTAGEN": mutagen}.items():
            patch = mock.patch.object(cleanup, name, value)
            patch.start()
            self.addCleanup(patch.stop)
        self.machine = FakeMachine()
        patch = mock.patch.object(cleanup.subprocess, "run", self.machine.run)
        patch.start()
        self.addCleanup(patch.stop)

    def clean(self, dry_run=False, scheduled=False, now=lambda: EVENING):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.status = cleanup.Cleanup(dry_run, scheduled, True, now).run()
        self.output = output.getvalue()
        return self.machine.removed

    def assert_kept(self, reason, **kwargs):
        self.assertEqual(self.clean(**kwargs), [])
        self.assertIn(reason, self.output)

    def test_postgres_drops_companions_before_their_base(self):
        self.machine.add_postgres("test_posthogabc_gw0")
        self.machine.add_postgres("test_posthogabc_gw0_persons")
        self.machine.add_postgres("test_posthogabc_stamphog_gw0", sequences=0)
        removed = self.clean()
        self.assertCountEqual(
            removed, ["test_posthogabc_gw0", "test_posthogabc_gw0_persons", "test_posthogabc_stamphog_gw0"]
        )
        self.assertEqual(removed[-1], "test_posthogabc_gw0")
        self.assertEqual(self.status, 0)

    def test_postgres_keeps_shared_databases(self):
        shared = ["test_posthog", "test_posthog_persons"]
        shared += [f"test_posthog_gw{n}{suffix}" for n in range(4) for suffix in ("", "_persons", "_stamphog")]
        for kind in ("stamphog", "visual_review", "ui_customization"):
            shared += [
                f"test_posthog_{kind}",
                f"test_posthog_{kind}_gw0",
                f"test_posthog_{kind}_gw7",
                f"test_posthog_{kind}2",
            ]
        shared += ["test_posthog_gw0_newproduct", "test_posthog_warehouse_sources_queue_gw5"]
        for name in shared:
            self.machine.add_postgres(name)
        self.assertEqual(self.clean(), [])

    def test_postgres_shared_companion_does_not_keep_an_unshared_base(self):
        self.machine.add_postgres("test_posthog_gw4")
        self.machine.add_postgres("test_posthog_stamphog_gw4")
        self.assertEqual(self.clean(), ["test_posthog_gw4"])

    def test_postgres_keeps_names_pytest_does_not_make(self):
        others = ["test_dagster", "test_behavioral_cohorts", "test_cyclotron_node", "test_persons", "posthog"]
        for name in [*others, 'test_posthog"x', "test_posthogABC"]:
            self.machine.add_postgres(name)
        self.assertEqual(self.clean(), [])

    def test_postgres_keeps_a_database_that_fails_one_condition(self):
        for reason, facts in {
            "was created in the last 3 days": {"created_age": RECENT},
            "the creation time of test_posthogabc is unknown": {"created_age": None},
            "has open connections": {"connections": 1},
            "was used in the last 3 days": {"used_age": RECENT},
            "the last use of test_posthogabc is unknown": {"unreadable": 1},
            "has no sequences to show its last use": {"sequences": 0},
        }.items():
            with self.subTest(reason):
                self.machine.add_postgres("test_posthogabc", **facts)
                self.assert_kept(reason)

    def test_postgres_keeps_the_group_when_a_companion_fails_one_condition(self):
        self.machine.add_postgres("test_posthogabc")
        for facts in ({"created_age": RECENT}, {"connections": 1}, {"used_age": RECENT}, {"unreadable": 1}):
            with self.subTest(facts):
                self.machine.add_postgres("test_posthogabc_persons", **facts)
                self.assertEqual(self.clean(), [])

    def test_postgres_keeps_a_companion_whose_base_is_in_use_or_missing(self):
        self.machine.add_postgres("test_posthogabc_persons")
        self.assert_kept("its base database test_posthogabc does not exist")
        self.machine.add_postgres("test_posthogabc", used_age=RECENT)
        self.assert_kept("test_posthogabc was used in the last 3 days")

    def test_postgres_rechecks_before_each_drop(self):
        self.machine.add_postgres("test_posthogabc")
        self.machine.add_postgres("test_posthogabc_persons")

        def use_base_after_first_drop(command):
            if self.machine.removed:
                self.machine.add_postgres("test_posthogabc", connections=1)

        self.machine.hook = use_base_after_first_drop
        self.assertEqual(self.clean(), ["test_posthogabc_persons"])

    def test_postgres_rechecks_between_the_scan_and_the_drop(self):
        self.machine.add_postgres("test_posthogabc")

        def use_at_checkpoint(command):
            if command.endswith("CHECKPOINT"):
                self.machine.add_postgres("test_posthogabc", used_age=1)

        self.machine.hook = use_at_checkpoint
        self.assert_kept("was used in the last 3 days")

    def test_postgres_connection_during_the_drop_is_not_a_failure(self):
        self.machine.add_postgres("test_posthogabc")
        self.machine.errors["DROP DATABASE"] = 'database "test_posthogabc" is being accessed by other users'
        self.assert_kept("a connection opened before the drop")
        self.assertEqual(self.status, 0)
        self.assertFalse([call for call in self.machine.calls if "FORCE" in call])

    def test_postgres_probe_failure_keeps_only_that_database(self):
        self.machine.add_postgres("test_posthogabc")
        self.machine.add_postgres("test_posthogdef")
        self.machine.errors["-d test_posthogabc"] = "too many clients"
        self.assertEqual(self.clean(), ["test_posthogdef"])
        self.assertEqual(self.status, 1)

    def test_postgres_database_dropped_by_another_session_is_not_a_failure(self):
        self.machine.add_postgres("test_posthogabc")
        self.machine.errors["-d test_posthogabc"] = 'FATAL:  database "test_posthogabc" does not exist'
        self.assert_kept("could not read it")
        self.assertEqual(self.status, 0)

    def test_postgres_database_dropped_by_another_session_before_the_recheck_is_not_a_failure(self):
        self.machine.add_postgres("test_posthogabc")

        def drop_at_checkpoint(command):
            if command.endswith("CHECKPOINT"):
                self.machine.errors["-d test_posthogabc"] = 'database "test_posthogabc" does not exist'

        self.machine.hook = drop_at_checkpoint
        self.assert_kept("another process dropped a database")
        self.assertEqual(self.status, 0)

    def test_clickhouse_drops_unused_databases(self):
        self.machine.add_clickhouse("posthog_test_gw99")
        self.machine.add_clickhouse("posthog_test_abc", used_age=None)
        self.assertEqual(self.clean(), ["posthog_test_gw99", "posthog_test_abc"])

    def test_clickhouse_keeps_names_that_are_not_suffixed_test_databases(self):
        for name in ("posthog_test", "posthog", "posthog_test_A", "posthog_tests", "posthog_test_a-b"):
            self.machine.add_clickhouse(name)
        self.assertEqual(self.clean(), [])

    def test_clickhouse_keeps_a_database_that_fails_one_condition(self):
        for reason, facts in {
            "queried in the last 3 days": {"used_age": RECENT},
            "its tables changed in the last 3 days": {"changed_age": RECENT},
            "it has no tables to show when it last changed": {"changed_age": None, "used_age": None},
        }.items():
            with self.subTest(reason):
                self.machine.add_clickhouse("posthog_test_abc", **facts)
                self.assert_kept(reason)

    def test_clickhouse_keeps_everything_when_the_log_cannot_show_an_absence(self):
        self.machine.add_clickhouse("posthog_test_abc", used_age=None)
        for start, end, reason in (
            (RECENT, 1, "does not cover the last 3 days"),
            (None, None, "does not cover the last 3 days"),
            (10 * DAY, 2 * 60 * 60, "has stopped recording"),
        ):
            with self.subTest(reason, start=start):
                self.machine.log_start_age, self.machine.log_end_age = start, end
                self.assert_kept(reason)

    def test_clickhouse_rechecks_before_each_drop(self):
        self.machine.add_clickhouse("posthog_test_abc")
        self.machine.add_clickhouse("posthog_test_def")

        def use_after_first_drop(command):
            if self.machine.removed:
                self.machine.add_clickhouse("posthog_test_def", used_age=1)

        self.machine.hook = use_after_first_drop
        self.assertEqual(self.clean(), ["posthog_test_abc"])

    def test_clickhouse_drop_failure_is_reported_and_the_next_drop_runs(self):
        self.machine.add_clickhouse("posthog_test_abc")
        self.machine.add_clickhouse("posthog_test_def")
        self.machine.errors["DROP DATABASE.*abc"] = "timeout"
        self.assertEqual(self.clean(), ["posthog_test_def"])
        self.assertEqual(self.status, 1)

    def test_mutagen_terminates_a_sync_whose_worktree_is_gone(self):
        self.machine.add_sync("sync_gone", self.worktrees / "posthog/gone")
        self.assertEqual(self.clean(), ["sync_gone"])

    def test_mutagen_keeps_a_sync_that_fails_one_condition(self):
        present = self.worktrees / "present"
        present.mkdir()
        dangling = self.worktrees / "dangling"
        dangling.symlink_to(self.home / "missing")
        a_file = self.worktrees / "file"
        a_file.touch()
        for reason, path, protocol in (
            ("exists", present, "local"),
            ("exists", dangling, "local"),
            ("could not check", a_file / "below", "local"),
            ("is not under", self.home / "elsewhere", "local"),
            ("is not under", self.home / "dev/worktrees-old/gone", "local"),
            ("is not under", f"{self.worktrees}/../gone", "local"),
            ("not a local folder", self.worktrees / "gone", "ssh"),
        ):
            with self.subTest(reason, path=path):
                self.machine.syncs = []
                self.machine.add_sync("sync_kept", path, protocol)
                self.assert_kept(reason)

    def test_mutagen_keeps_a_missing_subfolder_of_a_worktree_that_exists(self):
        worktree = self.worktrees / "posthog/live"
        worktree.mkdir(parents=True)
        (worktree / ".git").touch()
        self.machine.add_sync("sync_kept", worktree / "frontend/dist")
        self.assert_kept(f"{worktree}/.git exists")

    def test_mutagen_keeps_every_sync_when_the_worktree_root_is_missing(self):
        self.worktrees.rmdir()
        self.machine.add_sync("sync_kept", self.worktrees / "gone")
        self.assert_kept("does not exist")

    def test_mutagen_rechecks_before_terminating(self):
        path = self.worktrees / "back"
        self.machine.add_sync("sync_kept", path)
        lists = []

        def recreate_on_second_list(command):
            if "sync list" in command:
                lists.append(command)
                if len(lists) == 2:
                    path.mkdir()

        self.machine.hook = recreate_on_second_list
        self.assert_kept(f"{path} exists")

    def add_one_of_each(self):
        self.machine.add_sync("sync_gone", self.worktrees / "gone")
        self.machine.add_postgres("test_posthogabc")
        self.machine.add_clickhouse("posthog_test_abc")

    def test_dry_run_changes_nothing(self):
        self.add_one_of_each()
        self.assertEqual(self.clean(dry_run=True), [])
        for name in ("sync_gone", "test_posthogabc", "posthog_test_abc"):
            self.assertIn(f"would remove {name}", self.output)
        self.assertFalse([c for c in self.machine.calls if re.search("DROP|terminate|CHECKPOINT", c)])

    def test_unavailable_tools_are_skipped_without_failing(self):
        self.add_one_of_each()
        for pattern, error in (
            ("docker", FileNotFoundError("docker")),
            ("docker inspect", "Cannot connect to the Docker daemon"),
            ("docker inspect", subprocess.TimeoutExpired("docker", 30)),
        ):
            with self.subTest(error=error):
                self.machine.errors = {pattern: error, "sync list": "Error: unable to connect to daemon"}
                self.assertEqual(self.clean(), [])
                self.assertEqual(self.status, 0)

    def test_a_stopped_container_does_not_stop_the_other_cleanups(self):
        self.add_one_of_each()
        self.machine.running[cleanup.POSTGRES_CONTAINER] = "false"
        self.assertEqual(self.clean(), ["sync_gone", "posthog_test_abc"])
        self.assertEqual(self.status, 0)
        self.assertFalse([c for c in self.machine.calls if re.search(r"docker (start|run|compose)|daemon start", c)])

    def test_a_failed_query_fails_the_run_and_the_other_cleanups_run(self):
        self.add_one_of_each()
        self.machine.errors["pg_database"] = "server starting up"
        self.assertEqual(self.clean(), ["sync_gone", "posthog_test_abc"])
        self.assertEqual(self.status, 1)

    def test_scheduled_run_does_nothing_in_work_hours(self):
        self.add_one_of_each()
        for hour, minute in ((7, 31), (8, 0), (17, 59)):
            now = WORKDAY.replace(hour=hour, minute=minute)
            self.assertEqual(self.clean(scheduled=True, now=lambda: now), [])
            self.assertEqual(self.machine.calls, [])
        self.assertEqual(self.status, 0)

    def test_scheduled_run_works_just_outside_work_hours(self):
        for hour in (7, 18):
            with self.subTest(hour=hour):
                self.machine.removed = []
                self.machine.add_postgres("test_posthogabc")
                self.assertEqual(
                    self.clean(scheduled=True, now=lambda: WORKDAY.replace(hour=hour)), ["test_posthogabc"]
                )

    def test_scheduled_run_stops_removing_when_work_hours_start(self):
        self.add_one_of_each()
        now = lambda: WORKDAY if self.machine.removed else EVENING
        self.assertEqual(self.clean(scheduled=True, now=now), ["sync_gone"])
        self.assertIn("too close to work hours", self.output)

    def test_scheduled_run_reads_the_clock_after_the_recheck(self):
        self.machine.add_postgres("test_posthogabc")
        times = [EVENING]

        def sleep_until_morning(command):
            if command.endswith("CHECKPOINT"):
                times.append(WORKDAY)

        self.machine.hook = sleep_until_morning
        self.assert_kept("too close to work hours", scheduled=True, now=lambda: times[-1])

    def test_unexpected_output_fails_the_run_and_the_other_cleanups_run(self):
        self.add_one_of_each()
        self.machine.syncs = [{"unexpected": 1}]
        self.assertEqual(self.clean(), ["test_posthogabc", "posthog_test_abc"])
        self.assertEqual(self.status, 1)

    def test_manual_run_works_in_work_hours(self):
        self.machine.add_postgres("test_posthogabc")
        self.assertEqual(self.clean(now=lambda: WORKDAY), ["test_posthogabc"])


if __name__ == "__main__":
    unittest.main()
