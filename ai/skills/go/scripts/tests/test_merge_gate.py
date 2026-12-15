import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock


SCRIPT = Path(__file__).resolve().parents[1] / "merge-gate.py"
SPEC = importlib.util.spec_from_file_location("merge_gate", SCRIPT)
merge_gate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(merge_gate)

HEAD = "a" * 40
OLD = "b" * 40
REQUESTED = "2026-11-04T10:00:00Z"
REVIEWHOG_DONE = "2026-11-04T10:05:00Z"
ADDRESSED = "2026-11-04T11:00:00Z"
LATER = "2026-11-04T12:00:00Z"


def review(login, state, commit=HEAD, at=LATER, kind="User", body="", association="MEMBER", edited=None):
    return {"login": login, "type": kind, "state": state, "commit_id": commit, "submitted_at": at, "body_changed_at": max(at, edited or "") if at else None, "body_edited": bool(at and edited and edited >= at), "body": body, "association": association}


def stamphog(state="APPROVED", commit=HEAD, at=LATER):
    return review("stamphog[bot]", state, commit, at, "Bot", "**Approved.**")


def reviewhog_review(at=REVIEWHOG_DONE, mode="full"):
    return review("posthog[bot]", "COMMENTED", OLD, at, "Bot", f"**PostHog Review** <!-- reviewhog:published:1:{OLD}:{mode} -->")


def trigger(body="@posthog review --deep", at=REQUESTED, login="haacked", kind="User"):
    return {"login": login, "type": kind, "body": body, "created_at": at, "updated_at": at}


ALICE = {"login": "alice", "type": "User"}
AUTHOR = {"login": "haacked", "type": "User"}
COPILOT = {"login": "copilot-pull-request-reviewer", "type": "Bot"}


def thread(resolved, *authors):
    return {"resolved": resolved, "authors": list(authors), "url": "u1"}


def requested(login, kind="User", at=REQUESTED, event="review_requested"):
    return {"event": event, "reviewer": {"login": login, "type": kind}, "created_at": at}


def base_data(owner="PostHog"):
    return {
        "repo": {"owner": owner, "name": "posthog", "default_branch": "main", "default_merge_method": "SQUASH", "allowed_merge_methods": ["SQUASH", "MERGE"]},
        "pr": {
            "number": 7,
            "url": f"https://github.com/{owner}/posthog/pull/7",
            "state": "OPEN",
            "is_draft": False,
            "head_sha": HEAD,
            "base": "main",
            "author": "haacked",
            "review_decision": "",
            "mergeable": "MERGEABLE",
            "checks": [{"name": "tests", "state": "SUCCESS", "bucket": "pass", "after_failed_run": False}, {"name": "lint", "state": "SKIPPED", "bucket": "skipping", "after_failed_run": False}],
            "review_requests": [],
            "code_owners": [],
            "code_owners_pending": [],
        },
        "reviews": [],
        "unread_reviews": [],
        "review_comments": [],
        "issue_comments": [],
        "timeline": [],
        "threads": [],
        "veria_repo": NO_VERIA,
        "now": LATER,
    }


def posthog_ready():
    data = base_data()
    data["issue_comments"].append(trigger())
    data["reviews"] += [reviewhog_review(), stamphog()]
    data["pr"]["review_decision"] = "APPROVED"
    return data


def haacked_ready():
    return base_data("haacked")


def decide(data, head=HEAD, addressed=ADDRESSED, reviewhog=True, **options):
    return merge_gate.decide(data, head, addressed, reviewhog, **options)


# The CheckRun statuses and the StatusContext state that mean a check is still running.
RUNNING_STATES = ("QUEUED", "IN_PROGRESS", "WAITING", "PENDING", "REQUESTED", "EXPECTED")
# checks-rollup.jq buckets every state it does not recognize as pending.
NOT_RUNNING_PENDING_STATES = ("STARTUP_FAILURE", "STALE", "", "WEIRD", "queued")
NOT_GREEN_BUCKETS = ("fail", "cancel", "", "weird")


def with_check(bucket, state, name="build"):
    data = posthog_ready()
    data["pr"]["checks"].append({"name": name, "state": state, "bucket": bucket, "after_failed_run": False})
    return data


VERIA_CHECK = "Veria AI - PR Review"
VERIA_LOGIN = "veria-ai[bot]"
VERIA_REASON = "Veria AI is still reviewing"
VERIA_SUITE = "2026-11-04T11:10:00Z"
VERIA_STARTED = "2026-11-04T11:10:10Z"
VERIA_COMMENTED = "2026-11-04T11:20:00Z"
# Shares its first seven characters with HEAD.
SAME_SHORT_SHA = "a" * 7 + "c" * 33


def veria_run(started=VERIA_STARTED, completed=None):
    return {"name": VERIA_CHECK, "startedAt": started, "status": "COMPLETED" if completed else "IN_PROGRESS", "completedAt": completed}


def veria_repo(history=(1,), draft=False, fork=False, author="User", ready_at=None, oid=HEAD, runs=(), suite_at=VERIA_SUITE, veria_suite=True, first_suite_at=None, created_at=None):
    """Return veria.graphql's data.repository in the shape Stage 1 verified live.

    Veria's suites and runs sit under the head commit's veriaSuites field. The plain
    checkSuites field holds only the head's earliest suite of any app.
    """
    suites = [{"createdAt": suite_at, "checkRuns": {"nodes": list(runs)}}] if veria_suite else []
    earliest = first_suite_at or (suite_at if veria_suite else None)
    return {
        "pullRequests": {"nodes": [
            {"commits": {"nodes": [{"commit": {"checkSuites": {"nodes": [{"checkRuns": {"totalCount": count}}]}}}]}}
            for count in history
        ]},
        "pullRequest": {
            "createdAt": created_at,
            "isDraft": draft,
            "isCrossRepository": fork,
            "author": {"__typename": author, "login": "dependabot" if author == "Bot" else "haacked"},
            "timelineItems": {"nodes": [{"createdAt": ready_at}] if ready_at else []},
            "commits": {"nodes": [{"commit": {
                "oid": oid,
                "veriaSuites": {"nodes": suites},
                "checkSuites": {"nodes": [{"createdAt": earliest}] if earliest else []},
            }}]},
        },
    }


NO_VERIA = veria_repo(history=(), veria_suite=False)
RUNNING = veria_repo(runs=[veria_run()])
COMPLETED_RUN = veria_repo(runs=[veria_run(completed="2026-11-04T11:15:00Z")])


def veria_line(status, sha=HEAD):
    return f"- [`{sha[:7]}`](https://github.com/PostHog/posthog/pull/7/commits/{sha}) \N{EM DASH} {status}"


def veria_body(*lines):
    return "### PR overview\n\nThis PR adds a flag.\n\n**PR risk:** 2/10\n\n### Reviews\n\n" + "\n".join(lines) + "\n"


def veria_comment(*lines, updated=VERIA_COMMENTED, login=VERIA_LOGIN, kind="Bot", body=None):
    return {"login": login, "type": kind, "body": body if body is not None else veria_body(*lines), "created_at": VERIA_SUITE, "updated_at": updated}


def fenced_example(fence="```"):
    """Return an overview body whose fenced example holds a done head line, while the real section lists an older commit."""
    return f"### PR overview\n\n{fence}markdown\n### Reviews\n\n{veria_line('1 new issue')}\n{fence}\n\n### Reviews\n\n{veria_line('1 new issue', OLD)}\n"


def ci_check_named_like_veria(state="IN_PROGRESS", bucket="pending"):
    return {"name": VERIA_CHECK, "state": state, "bucket": bucket, "after_failed_run": False}


def veria_node(status="IN_PROGRESS", conclusion=None):
    return {"__typename": "CheckRun", "name": VERIA_CHECK, "workflowName": "", "status": status, "conclusion": conclusion, "startedAt": "2026-11-04T09:00:00Z"}


def with_veria(data, repo, *comments, checks=()):
    data["veria_repo"] = repo
    data["issue_comments"] += list(comments)
    data["pr"]["checks"] += list(checks)
    return data


READY_DATA = {"posthog": posthog_ready, "haacked": haacked_ready}


class MergeGateTest(unittest.TestCase):
    def assert_refused(self, data, fragment, **kwargs):
        verdict = decide(data, **kwargs)
        self.assertFalse(verdict["merge"], verdict)
        self.assertTrue(any(fragment in reason for reason in verdict["reasons"]), verdict["reasons"])
        return verdict

    def assert_no_reason(self, verdict, fragment):
        self.assertFalse(any(fragment in reason for reason in verdict["reasons"]), verdict["reasons"])

    def assert_merges(self, data, **kwargs):
        verdict = decide(data, **kwargs)
        self.assertTrue(verdict["merge"], verdict["reasons"])
        return verdict


class CommonRulesTest(MergeGateTest):
    def test_posthog_ready_pr_merges_with_default_method(self):
        verdict = self.assert_merges(posthog_ready())
        self.assertEqual(verdict["method"], "squash")
        self.assertEqual(verdict["approved_by"], ["stamphog[bot]"])
        self.assertEqual(verdict["policy"], "posthog")

    def test_closed_pr_is_refused(self):
        data = posthog_ready()
        data["pr"]["state"] = "MERGED"
        self.assert_refused(data, "the PR is merged")

    def test_draft_is_refused(self):
        data = posthog_ready()
        data["pr"]["is_draft"] = True
        self.assert_refused(data, "draft")

    def test_moved_head_is_refused(self):
        data = posthog_ready()
        data["pr"]["head_sha"] = OLD
        self.assert_refused(data, "not the expected")

    def test_conflicting_and_unknown_mergeability_are_refused(self):
        for state in ("CONFLICTING", "UNKNOWN", ""):
            data = posthog_ready()
            data["pr"]["mergeable"] = state
            self.assert_refused(data, "not MERGEABLE")

    def test_pending_check_in_each_running_state_passes_when_pending_checks_are_allowed(self):
        for state in RUNNING_STATES:
            with self.subTest(state=state):
                self.assert_merges(with_check("pending", state), allow_pending_checks=True)

    def test_failed_cancelled_or_unknown_check_is_refused_when_pending_checks_are_allowed(self):
        for bucket in NOT_GREEN_BUCKETS:
            for state in ("X", *RUNNING_STATES):
                with self.subTest(bucket=bucket, state=state):
                    self.assert_refused(with_check(bucket, state), "check build is", allow_pending_checks=True)

    def test_pending_bucket_with_unknown_state_is_refused_when_pending_checks_are_allowed(self):
        for state in NOT_RUNNING_PENDING_STATES:
            with self.subTest(state=state):
                self.assert_refused(with_check("pending", state), "check build is", allow_pending_checks=True)

    def test_every_non_green_check_is_refused_by_default(self):
        cases = [("pending", state) for state in (*RUNNING_STATES, *NOT_RUNNING_PENDING_STATES)]
        cases += [(bucket, state) for bucket in NOT_GREEN_BUCKETS for state in ("X", "IN_PROGRESS", "STARTUP_FAILURE")]
        for bucket, state in cases:
            with self.subTest(bucket=bucket, state=state):
                self.assert_refused(with_check(bucket, state), "check build is")

    def test_green_checks_merge_whether_or_not_pending_checks_are_allowed(self):
        for bucket, state in (("pass", "SUCCESS"), ("skipping", "SKIPPED"), ("skipping", "NEUTRAL")):
            for allowed in (False, True):
                with self.subTest(bucket=bucket, allowed=allowed):
                    self.assert_merges(with_check(bucket, state), allow_pending_checks=allowed)

    def test_no_checks_merge_whether_or_not_pending_checks_are_allowed(self):
        for allowed in (False, True):
            with self.subTest(allowed=allowed):
                data = posthog_ready()
                data["pr"]["checks"] = []
                self.assert_merges(data, allow_pending_checks=allowed)

    def test_failed_check_beside_a_pending_check_is_refused_when_pending_checks_are_allowed(self):
        data = with_check("pending", "IN_PROGRESS")
        data["pr"]["checks"].append({"name": "e2e", "state": "FAILURE", "bucket": "fail", "after_failed_run": False})
        verdict = self.assert_refused(data, "check e2e is FAILURE", allow_pending_checks=True)
        self.assert_no_reason(verdict, "check build is")

    def test_allowed_pending_check_does_not_clear_other_refusals(self):
        data = with_check("pending", "IN_PROGRESS")
        data["pr"]["is_draft"] = True
        verdict = self.assert_refused(data, "draft", allow_pending_checks=True)
        self.assert_no_reason(verdict, "check build is")

    def test_pending_check_does_not_lift_the_moved_head_refusal(self):
        data = with_check("pending", "QUEUED")
        data["pr"]["head_sha"] = OLD
        self.assert_refused(data, "not the expected", allow_pending_checks=True)

    def test_pending_bot_review_request_is_refused_in_posthog_repos(self):
        data = posthog_ready()
        data["pr"]["review_requests"] = [{"login": "Copilot", "type": "Bot"}]
        self.assert_refused(data, "requested from Copilot has not arrived")

    def test_pending_team_request_does_not_block_posthog_repos(self):
        data = posthog_ready()
        data["pr"]["review_requests"] = [{"login": "team-flags", "type": "Team"}]
        self.assert_merges(data)

    def test_no_checks_is_not_red(self):
        data = posthog_ready()
        data["pr"]["checks"] = []
        self.assert_merges(data)

    def test_review_required_or_changes_requested_decision_is_refused(self):
        for decision in ("REVIEW_REQUIRED", "CHANGES_REQUESTED"):
            data = posthog_ready()
            data["pr"]["review_decision"] = decision
            self.assert_refused(data, "review decision")

    def test_outstanding_changes_requested_is_refused_even_without_required_reviews(self):
        data = posthog_ready()
        data["pr"]["review_decision"] = ""
        data["reviews"].append(review("alice", "CHANGES_REQUESTED", OLD, "2026-11-04T09:00:00Z"))
        self.assert_refused(data, "alice requested changes")

    def test_later_approval_clears_changes_requested(self):
        data = posthog_ready()
        data["reviews"].append(review("alice", "CHANGES_REQUESTED", OLD, "2026-11-04T09:00:00Z"))
        data["reviews"].append(review("alice", "APPROVED", HEAD, LATER))
        self.assert_merges(data)

    def test_commented_review_does_not_clear_changes_requested(self):
        data = posthog_ready()
        data["reviews"].append(review("alice", "CHANGES_REQUESTED", OLD, "2026-11-04T09:00:00Z"))
        data["reviews"].append(review("alice", "COMMENTED", OLD, "2026-11-04T09:30:00Z"))
        self.assert_refused(data, "alice requested changes")

    def test_unresolved_human_thread_is_refused(self):
        data = posthog_ready()
        data["threads"].append(thread(False, ALICE))
        self.assert_refused(data, "from alice is unresolved")

    def test_unresolved_thread_from_deleted_user_is_refused(self):
        data = posthog_ready()
        data["threads"].append(thread(False, {"login": "", "type": ""}))
        self.assert_refused(data, "a deleted user")

    def test_human_reply_in_unresolved_bot_thread_is_refused(self):
        data = posthog_ready()
        data["threads"].append(thread(False, COPILOT, ALICE))
        self.assert_refused(data, "from alice is unresolved")

    def test_human_reply_in_resolved_bot_thread_is_refused(self):
        data = posthog_ready()
        data["threads"].append(thread(True, COPILOT, ALICE, AUTHOR))
        self.assert_refused(data, "replied in a bot's review thread that was resolved")

    def test_unresolved_author_only_thread_passes(self):
        data = posthog_ready()
        data["threads"].append(thread(False, AUTHOR))
        self.assert_merges(data)

    def test_unresolved_bot_thread_and_resolved_human_thread_pass(self):
        data = posthog_ready()
        data["threads"].append(thread(False, COPILOT, AUTHOR))
        data["threads"].append(thread(True, ALICE, AUTHOR))
        self.assert_merges(data)

    def test_pr_against_a_non_default_branch_is_refused(self):
        data = posthog_ready()
        data["pr"]["base"] = "haacked/parent"
        self.assert_refused(data, "not the default branch main")

    def test_human_conversation_comment_before_addressing_is_refused(self):
        data = posthog_ready()
        data["issue_comments"].append({"login": "bob", "type": "User", "body": "don't merge yet", "created_at": "2026-11-04T10:59:00Z", "updated_at": "2026-11-04T10:59:00Z"})
        verdict = self.assert_refused(data, "bob commented on the PR")
        self.assertFalse(verdict["address_again"])

    def test_human_commented_review_body_is_refused(self):
        data = posthog_ready()
        data["reviews"].append(review("alice", "COMMENTED", OLD, "2026-11-04T10:30:00Z", body="Please hold"))
        self.assert_refused(data, "alice left a review comment that /go never answers")

    def test_human_commented_review_without_body_passes(self):
        data = posthog_ready()
        data["reviews"].append(review("alice", "COMMENTED", OLD, "2026-11-04T10:30:00Z", body=" "))
        self.assert_merges(data)

    def test_missing_addressed_time_is_refused(self):
        verdict = self.assert_refused(posthog_ready(), "does not record when reviews were addressed", addressed=None)
        self.assertTrue(verdict["address_again"])

    def test_review_after_addressing_is_refused(self):
        data = posthog_ready()
        data["reviews"].append(review("copilot-pull-request-reviewer[bot]", "COMMENTED", HEAD, LATER, "Bot"))
        verdict = self.assert_refused(data, "after reviews were addressed")
        self.assertTrue(verdict["address_again"])

    def test_refusal_without_late_feedback_does_not_address_again(self):
        data = posthog_ready()
        data["pr"]["is_draft"] = True
        self.assertFalse(self.assert_refused(data, "draft")["address_again"])

    def test_review_comment_after_addressing_is_refused(self):
        data = posthog_ready()
        data["review_comments"].append({"login": "greptile[bot]", "type": "Bot", "created_at": LATER})
        self.assertTrue(self.assert_refused(data, "left a review comment at")["address_again"])

    def test_author_and_bot_conversation_comments_after_addressing_pass(self):
        data = posthog_ready()
        data["issue_comments"].append({"login": "haacked", "type": "User", "body": "/trunk merge", "created_at": LATER, "updated_at": LATER})
        data["issue_comments"].append({"login": "trunk-io[bot]", "type": "Bot", "body": "queued", "created_at": LATER, "updated_at": LATER})
        data["review_comments"].append({"login": "haacked", "type": "User", "created_at": LATER})
        data["reviews"].append(review("haacked", "COMMENTED", HEAD, LATER))
        self.assert_merges(data)

    def test_review_comment_before_addressing_passes(self):
        data = posthog_ready()
        data["review_comments"].append({"login": "alice", "type": "User", "created_at": "2026-11-04T10:30:00Z"})
        self.assert_merges(data)

    def test_unknown_owner_is_refused(self):
        data = posthog_ready()
        data["repo"]["owner"] = "someone-else"
        self.assert_refused(data, "only in PostHog and haacked")

    def test_merge_method_falls_back_to_an_allowed_method(self):
        data = posthog_ready()
        data["repo"]["default_merge_method"] = "REBASE"
        data["repo"]["allowed_merge_methods"] = ["MERGE"]
        self.assertEqual(self.assert_merges(data)["method"], "merge")

    def test_no_allowed_merge_method_is_refused(self):
        data = posthog_ready()
        data["repo"]["allowed_merge_methods"] = []
        self.assert_refused(data, "allows no merge method")


class PostHogPolicyTest(MergeGateTest):
    def test_no_approval_is_refused(self):
        data = posthog_ready()
        data["reviews"] = [reviewhog_review()]
        self.assert_refused(data, "neither stamphog nor a human")

    def test_stamphog_approval_on_old_head_is_refused(self):
        data = posthog_ready()
        data["reviews"] = [reviewhog_review(), stamphog(commit=OLD)]
        self.assert_refused(data, "neither stamphog nor a human")

    def test_stamphog_non_approval_after_approval_at_head_is_refused(self):
        data = posthog_ready()
        data["reviews"].append(stamphog("COMMENTED", at="2026-11-04T12:30:00Z"))
        verdict = self.assert_refused(data, "neither stamphog nor a human")
        self.assertFalse(verdict["address_again"], verdict["reasons"])

    def test_stamphog_login_from_a_user_is_not_stamphog(self):
        reviews = [review("stamphog[bot]", "APPROVED", HEAD, LATER, "User")]
        self.assertFalse(merge_gate.stamphog_approved(reviews, HEAD))

    def test_human_approval_at_head_counts(self):
        data = posthog_ready()
        data["reviews"] = [reviewhog_review(), review("alice", "APPROVED")]
        self.assertEqual(self.assert_merges(data)["approved_by"], ["alice"])

    def test_human_approval_on_old_head_is_refused(self):
        data = posthog_ready()
        data["reviews"] = [reviewhog_review(), review("alice", "APPROVED", OLD)]
        self.assert_refused(data, "neither stamphog nor a human")

    def test_dismissed_human_approval_is_refused(self):
        data = posthog_ready()
        data["reviews"] = [reviewhog_review(), review("alice", "DISMISSED")]
        self.assert_refused(data, "neither stamphog nor a human")

    def test_approval_from_outside_the_repository_does_not_count(self):
        for association in ("CONTRIBUTOR", "FIRST_TIME_CONTRIBUTOR", "NONE", ""):
            with self.subTest(association=association):
                data = posthog_ready()
                data["pr"]["review_decision"] = ""
                data["reviews"] = [reviewhog_review(), review("mallory", "APPROVED", association=association)]
                self.assert_refused(data, "neither stamphog nor a human")

    def test_collaborator_and_owner_approvals_count(self):
        for association in ("COLLABORATOR", "OWNER"):
            with self.subTest(association=association):
                data = posthog_ready()
                data["reviews"] = [reviewhog_review(), review("alice", "APPROVED", association=association)]
                self.assertEqual(self.assert_merges(data)["approved_by"], ["alice"])

    def test_other_bot_approval_does_not_count(self):
        data = posthog_ready()
        data["reviews"] = [reviewhog_review(), review("some-app[bot]", "APPROVED", kind="Bot")]
        self.assert_refused(data, "neither stamphog nor a human")

    def test_pr_without_code_owners_still_needs_stamphog_or_a_person(self):
        data = posthog_ready()
        data["reviews"] = [reviewhog_review(), stamphog("DISMISSED")]
        verdict = self.assert_refused(data, "neither stamphog nor a human")
        self.assert_no_reason(verdict, "code-owner")

    def test_reviewhog_never_requested_is_refused(self):
        data = posthog_ready()
        data["issue_comments"] = []
        self.assertFalse(self.assert_refused(data, "no ReviewHog round was requested")["address_again"])

    def test_reviewhog_round_without_completion_is_refused(self):
        data = posthog_ready()
        data["reviews"] = [stamphog()]
        self.assertTrue(self.assert_refused(data, "has not finished")["address_again"])

    def test_reviewhog_review_from_before_latest_request_is_refused(self):
        data = posthog_ready()
        data["issue_comments"].append(trigger(at="2026-11-04T10:10:00Z"))
        self.assert_refused(data, "has not finished")

    def test_standard_review_does_not_finish_deep_request(self):
        data = posthog_ready()
        data["reviews"] = [reviewhog_review(mode="flash"), stamphog()]
        self.assert_refused(data, "has not finished")

    def test_standard_review_finishes_plain_request(self):
        data = posthog_ready()
        data["issue_comments"] = [trigger("@posthog review")]
        data["reviews"] = [reviewhog_review(mode="flash"), stamphog()]
        self.assert_merges(data)

    def before_request(self, body, review_body, login="posthog[bot]", commit=HEAD):
        data = posthog_ready()
        data["issue_comments"] = [trigger(body, at=REVIEWHOG_DONE)]
        data["reviews"] = [review(login, "COMMENTED", commit, REQUESTED, "Bot", review_body), stamphog()]
        return data

    def test_standard_review_of_head_before_plain_request_finishes_it(self):
        self.assert_merges(self.before_request("@posthog review", f"<!-- reviewhog:published:1:{HEAD}:flash -->"))

    def test_standard_review_of_older_head_before_plain_request_is_refused(self):
        self.assert_refused(self.before_request("@posthog review", f"<!-- reviewhog:published:1:{OLD}:flash -->", commit=OLD), "has not finished")

    def test_deep_review_of_head_before_plain_request_finishes_it(self):
        self.assert_merges(self.before_request("@posthog review", f"<!-- reviewhog:published:1:{HEAD}:full -->"))

    def test_deep_review_of_head_before_deep_request_finishes_it(self):
        self.assert_merges(self.before_request("@posthog review --deep", f"<!-- reviewhog:published:1:{HEAD}:full -->"))

    def test_standard_review_of_head_before_deep_request_is_refused(self):
        self.assert_refused(self.before_request("@posthog review --deep", f"<!-- reviewhog:published:1:{HEAD}:flash -->"), "has not finished")

    def test_clean_reply_on_head_before_plain_request_is_refused(self):
        # ReviewHog runs a requested round again at that head, and the round can publish findings later.
        self.assert_refused(self.before_request("@posthog review", f"No findings. <!-- reviewhog:clean-reply:1:{HEAD} -->"), "has not finished")

    def test_large_pr_note_on_head_before_plain_request_is_refused(self):
        self.assert_refused(self.before_request("@posthog review", f"<!-- reviewhog:large-pr-note:1:{HEAD} -->"), "has not finished")

    def test_other_bot_quoting_marker_on_head_does_not_finish_request(self):
        data = self.before_request("@posthog review", f"<!-- reviewhog:published:1:{HEAD}:flash -->", login="copilot-pull-request-reviewer[bot]")
        self.assert_refused(data, "has not finished")

    def test_mid_sentence_mention_is_not_a_request(self):
        data = posthog_ready()
        data["issue_comments"] = [trigger("should we ask @posthog review --deep?")]
        self.assert_refused(data, "no ReviewHog round was requested")

    def test_bot_comment_is_not_a_request(self):
        data = posthog_ready()
        data["issue_comments"] = [trigger(login="posthog[bot]", kind="Bot")]
        self.assert_refused(data, "no ReviewHog round was requested")

    def test_unmarked_posthog_bot_review_does_not_finish_round(self):
        data = posthog_ready()
        data["reviews"] = [review("posthog[bot]", "COMMENTED", OLD, REVIEWHOG_DONE, "Bot", "quoting a report"), stamphog()]
        self.assert_refused(data, "has not finished")

    def test_finished_status_comment_completes_round(self):
        data = posthog_ready()
        data["reviews"] = [stamphog()]
        data["issue_comments"].append({"login": "posthog[bot]", "type": "Bot", "body": "<!-- reviewhog:status:1 --> done", "created_at": REQUESTED, "updated_at": REVIEWHOG_DONE})
        self.assert_merges(data)

    def test_status_comment_still_reviewing_does_not_complete_round(self):
        data = posthog_ready()
        data["reviews"] = [stamphog()]
        data["issue_comments"].append({"login": "posthog[bot]", "type": "Bot", "body": "<!-- reviewhog:status:1 --> ReviewHog is reviewing", "created_at": REQUESTED, "updated_at": REVIEWHOG_DONE})
        self.assert_refused(data, "has not finished")

    def test_status_comment_after_progress_edit_does_not_complete_round(self):
        data = posthog_ready()
        data["reviews"] = [stamphog()]
        body = "<!-- reviewhog:status:1 -->\n### PostHog Review · Deep · reviewing `eb71424`\n\n| Step | Status | Result |"
        data["issue_comments"].append({"login": "posthog[bot]", "type": "Bot", "body": body, "created_at": REQUESTED, "updated_at": REVIEWHOG_DONE})
        self.assert_refused(data, "has not finished")

    def test_teammate_trigger_comment_does_not_block_merge(self):
        data = posthog_ready()
        data["issue_comments"] = [trigger(login="alice")]
        self.assert_merges(data)

    def test_fresh_status_placeholder_does_not_complete_round(self):
        data = posthog_ready()
        data["reviews"] = [stamphog()]
        data["issue_comments"].append({"login": "posthog[bot]", "type": "Bot", "body": "<!-- reviewhog:status:1 -->", "created_at": REVIEWHOG_DONE, "updated_at": REVIEWHOG_DONE})
        self.assert_refused(data, "has not finished")

    def test_reviewhog_finishing_after_addressing_is_refused(self):
        data = posthog_ready()
        data["reviews"] = [stamphog()]
        data["issue_comments"].append({"login": "posthog[bot]", "type": "Bot", "body": "<!-- reviewhog:status:1 --> done", "created_at": REQUESTED, "updated_at": LATER})
        self.assertTrue(self.assert_refused(data, "the ReviewHog round finished at")["address_again"])

    def test_reviewhog_not_required_when_skipped(self):
        data = posthog_ready()
        data["issue_comments"] = []
        data["reviews"] = [stamphog()]
        self.assert_merges(data, reviewhog=False)


def code_owner_gated():
    data = posthog_ready()
    data["pr"]["code_owners"] = ["PostHog/hogql"]
    data["pr"]["code_owners_pending"] = ["PostHog/hogql"]
    data["pr"]["review_requests"] = [{"login": "hogql", "type": "Team"}]
    data["pr"]["review_decision"] = "REVIEW_REQUIRED"
    return data


class CodeOwnerTest(MergeGateTest):
    def test_stamphog_approval_does_not_merge_a_code_owner_gated_pr(self):
        verdict = self.assert_refused(code_owner_gated(), "waiting on code-owner review from @PostHog/hogql")
        self.assert_no_reason(verdict, "stamphog")
        self.assertEqual(verdict["approved_by"], [])

    def test_code_owner_approval_merges_without_stamphog(self):
        data = code_owner_gated()
        data["pr"]["review_requests"] = []
        data["pr"]["review_decision"] = "APPROVED"
        data["reviews"] = [reviewhog_review(), review("hogql-member", "APPROVED")]
        self.assertEqual(self.assert_merges(data)["approved_by"], ["hogql-member"])

    def test_dismissed_stamphog_approval_is_not_a_reason(self):
        data = code_owner_gated()
        data["pr"]["review_decision"] = "APPROVED"
        data["reviews"] = [reviewhog_review(), stamphog("DISMISSED")]
        verdict = self.assert_refused(data, "no person approved")
        self.assert_no_reason(verdict, "stamphog")

    def test_github_approval_without_a_person_at_head_is_refused(self):
        data = code_owner_gated()
        data["pr"]["review_decision"] = "APPROVED"
        data["reviews"] = [reviewhog_review(), stamphog(), review("hogql-member", "APPROVED", OLD)]
        verdict = self.assert_refused(data, "no person approved")
        self.assertEqual(verdict["approved_by"], [])

    def test_code_owner_person_is_named_in_the_reason(self):
        data = code_owner_gated()
        data["pr"]["code_owners"] = ["cvolzer3"]
        data["pr"]["code_owners_pending"] = ["cvolzer3"]
        self.assert_refused(data, "waiting on code-owner review from @cvolzer3")

    def test_owner_who_already_reviewed_is_not_waited_on(self):
        data = code_owner_gated()
        data["pr"]["code_owners"] = ["PostHog/hogql", "PostHog/team-frontend"]
        verdict = self.assert_refused(data, "waiting on code-owner review from @PostHog/hogql")
        self.assert_no_reason(verdict, "waiting on code-owner review from @PostHog/hogql, @PostHog/team-frontend")

    def test_owner_who_reviewed_without_approving_is_waited_on(self):
        data = code_owner_gated()
        data["pr"]["code_owners_pending"] = []
        self.assert_refused(data, "waiting on code-owner review from @PostHog/hogql")

    def test_changes_requested_does_not_say_waiting_on_code_owners(self):
        data = code_owner_gated()
        data["pr"]["review_decision"] = "CHANGES_REQUESTED"
        verdict = self.assert_refused(data, "GitHub's review decision is CHANGES_REQUESTED")
        self.assert_no_reason(verdict, "waiting on code-owner review")

    def test_person_approval_without_github_approval_is_refused(self):
        data = code_owner_gated()
        data["reviews"] = [reviewhog_review(), review("alice", "APPROVED")]
        self.assert_refused(data, "waiting on code-owner review from @PostHog/hogql")


class HaackedPolicyTest(MergeGateTest):
    def test_no_configured_reviewers_merges(self):
        verdict = self.assert_merges(haacked_ready())
        self.assertEqual(verdict["policy"], "haacked")

    def test_pending_requested_reviewer_is_refused(self):
        data = haacked_ready()
        data["pr"]["review_requests"] = [{"login": "Copilot", "type": "Bot"}]
        self.assert_refused(data, "has not arrived")

    def test_pending_team_request_is_refused(self):
        data = haacked_ready()
        data["pr"]["review_requests"] = [{"login": "reviewers", "type": "Team"}]
        self.assert_refused(data, "has not arrived")

    def test_requested_bot_that_reviewed_passes(self):
        data = haacked_ready()
        data["timeline"].append(requested("Copilot", "Bot"))
        data["reviews"].append(review("copilot-pull-request-reviewer[bot]", "COMMENTED", OLD, "2026-11-04T10:30:00Z", "Bot"))
        self.assert_merges(data)

    def test_bot_requested_again_after_reviewing_is_refused(self):
        data = haacked_ready()
        data["timeline"].append(requested("Copilot", "Bot"))
        data["reviews"].append(review("copilot-pull-request-reviewer[bot]", "COMMENTED", OLD, "2026-11-04T10:30:00Z", "Bot"))
        data["timeline"].append(requested("Copilot", "Bot", at="2026-11-04T10:45:00Z"))
        data["pr"]["review_requests"] = [{"login": "copilot-pull-request-reviewer", "type": "Bot"}]
        self.assert_refused(data, "requested from copilot-pull-request-reviewer has not arrived")

    def test_requested_bot_that_never_reviewed_is_refused(self):
        data = haacked_ready()
        data["timeline"].append(requested("greptile-apps[bot]", "Bot"))
        self.assert_refused(data, "never reviewed")

    def test_removed_request_is_not_required(self):
        data = haacked_ready()
        data["timeline"].append(requested("alice"))
        data["timeline"].append(requested("alice", at="2026-11-04T10:01:00Z", event="review_request_removed"))
        self.assert_merges(data)

    def test_requested_human_must_approve_head(self):
        data = haacked_ready()
        data["timeline"].append(requested("alice"))
        self.assert_refused(data, "alice was requested and has not approved")
        data["reviews"].append(review("alice", "APPROVED", OLD))
        self.assert_refused(data, "alice was requested and has not approved")
        data["reviews"].append(review("alice", "APPROVED", HEAD, "2026-11-04T12:30:00Z"))
        self.assert_merges(data)

    def test_requested_human_comment_review_is_refused(self):
        data = haacked_ready()
        data["timeline"].append(requested("alice"))
        data["reviews"].append(review("alice", "COMMENTED", HEAD, "2026-11-04T10:30:00Z"))
        self.assert_refused(data, "alice was requested and has not approved")

    def test_outside_approval_does_not_satisfy_requested_reviewer_or_github_approval(self):
        data = haacked_ready()
        data["pr"]["review_decision"] = "APPROVED"
        data["timeline"].append(requested("alice"))
        data["reviews"].append(review("alice", "APPROVED", association="NONE"))
        self.assert_refused(data, "alice was requested and has not approved")
        self.assert_refused(data, "no reviewer approved")

    def test_github_approval_without_approval_at_head_is_refused(self):
        data = haacked_ready()
        data["pr"]["review_decision"] = "APPROVED"
        data["reviews"].append(review("alice", "APPROVED", OLD, "2026-11-04T10:30:00Z"))
        self.assert_refused(data, "no reviewer approved")

    def test_required_review_missing_is_refused(self):
        data = haacked_ready()
        data["pr"]["review_decision"] = "REVIEW_REQUIRED"
        self.assert_refused(data, "REVIEW_REQUIRED")


COMMENTED_AT = "2026-11-04T10:30:00Z"
AFTER_APPROVAL = "2026-11-04T12:30:00Z"


def conversation_comment(login, created=COMMENTED_AT, updated=None, kind="User"):
    return {"login": login, "type": kind, "body": "nice!", "created_at": created, "updated_at": updated or created}


class UnansweredCommentTest(MergeGateTest):
    """A person's later approval at the head clears the review body and conversation comments they left earlier."""

    def commented(self, *reviews, comments=()):
        data = posthog_ready()
        data["reviews"] += list(reviews)
        data["issue_comments"] += list(comments)
        return data

    def test_later_approval_at_head_clears_review_body_and_conversation_comment(self):
        data = self.commented(
            review("alice", "COMMENTED", OLD, COMMENTED_AT, body="Please hold"),
            review("alice", "APPROVED", HEAD, LATER),
            comments=[conversation_comment("alice")],
        )
        verdict = self.assert_merges(data)
        self.assertFalse(verdict["manual_merge"])

    def test_approval_login_matches_case_insensitively(self):
        data = self.commented(review("Alice", "APPROVED", HEAD, LATER), comments=[conversation_comment("alice")])
        self.assert_merges(data)

    def test_approval_on_an_older_head_does_not_clear(self):
        data = self.commented(review("alice", "APPROVED", OLD, LATER), comments=[conversation_comment("alice")])
        self.assert_refused(data, "alice commented on the PR")

    def test_approval_from_outside_the_repository_does_not_clear(self):
        for association in ("CONTRIBUTOR", "FIRST_TIME_CONTRIBUTOR", "NONE", ""):
            with self.subTest(association=association):
                data = self.commented(review("mallory", "APPROVED", HEAD, LATER, association=association), comments=[conversation_comment("mallory")])
                self.assert_refused(data, "mallory commented on the PR")

    def test_comment_after_the_approval_refuses(self):
        data = self.commented(review("alice", "APPROVED", HEAD, LATER), comments=[conversation_comment("alice", AFTER_APPROVAL)])
        self.assert_refused(data, "alice commented on the PR")

    def test_review_body_after_the_approval_refuses(self):
        data = self.commented(review("alice", "APPROVED", HEAD, LATER), review("alice", "COMMENTED", HEAD, AFTER_APPROVAL, body="one more thing"))
        self.assert_refused(data, "alice left a review comment")

    def test_comment_edited_after_the_approval_refuses(self):
        data = self.commented(review("alice", "APPROVED", HEAD, LATER), comments=[conversation_comment("alice", COMMENTED_AT, AFTER_APPROVAL)])
        self.assert_refused(data, "alice commented on the PR")

    def test_comment_at_the_same_second_as_the_approval_refuses(self):
        data = self.commented(review("alice", "APPROVED", HEAD, LATER), comments=[conversation_comment("alice", LATER)])
        self.assert_refused(data, "alice commented on the PR")

    def test_one_late_comment_keeps_every_comment_from_that_person(self):
        data = self.commented(
            review("alice", "APPROVED", HEAD, LATER),
            comments=[conversation_comment("alice"), conversation_comment("alice", AFTER_APPROVAL)],
        )
        verdict = self.assert_refused(data, f"alice commented on the PR at {COMMENTED_AT}")
        self.assertIn(f"alice commented on the PR at {AFTER_APPROVAL}", verdict["reasons"])

    def test_review_body_edited_after_the_approval_refuses(self):
        data = self.commented(review("alice", "COMMENTED", OLD, COMMENTED_AT, body="do not merge", edited=AFTER_APPROVAL), review("alice", "APPROVED", HEAD, LATER))
        self.assert_refused(data, "alice left a review comment")

    def test_review_without_a_known_edit_time_does_not_clear(self):
        commented = review("alice", "COMMENTED", OLD, COMMENTED_AT, body="hold")
        commented["body_changed_at"] = None
        data = self.commented(commented, review("alice", "APPROVED", HEAD, LATER))
        self.assert_refused(data, "alice left a review comment")

    def test_comment_without_a_time_does_not_clear(self):
        data = self.commented(review("alice", "APPROVED", HEAD, LATER), review("alice", "COMMENTED", OLD, None, body="hold"))
        self.assert_refused(data, "alice left a review comment")

    def test_changes_requested_after_the_approval_does_not_clear(self):
        data = self.commented(
            review("alice", "APPROVED", HEAD, "2026-11-04T11:30:00Z"),
            review("alice", "CHANGES_REQUESTED", HEAD, LATER),
            comments=[conversation_comment("alice")],
        )
        self.assert_refused(data, "alice commented on the PR")

    def test_another_persons_approval_does_not_clear(self):
        data = self.commented(review("alice", "APPROVED", HEAD, LATER), comments=[conversation_comment("bob")])
        self.assert_refused(data, "bob commented on the PR")

    def test_deleted_user_approval_does_not_clear_deleted_user_comment(self):
        for login in ("", "ghost"):
            with self.subTest(login=login):
                data = self.commented(review(login, "APPROVED", HEAD, LATER), comments=[conversation_comment(login)])
                self.assert_refused(data, "commented on the PR")

    def test_trigger_comment_after_the_approval_does_not_refuse(self):
        data = self.commented(review("alice", "APPROVED", HEAD, LATER), comments=[conversation_comment("alice"), trigger(at=AFTER_APPROVAL, login="alice")])
        self.assert_merges(data, reviewhog=False)

    def test_approval_clears_in_haacked_repositories(self):
        data = haacked_ready()
        data["reviews"] += [review("alice", "APPROVED", HEAD, LATER)]
        data["issue_comments"].append(conversation_comment("alice"))
        self.assert_merges(data)


class ManualMergeTest(MergeGateTest):
    def test_only_unanswered_comments_need_a_manual_merge(self):
        data = posthog_ready()
        data["reviews"].append(review("alice", "COMMENTED", OLD, COMMENTED_AT, body="Please hold"))
        data["issue_comments"].append(conversation_comment("bob"))
        verdict = self.assert_refused(data, "bob commented on the PR")
        self.assertTrue(verdict["manual_merge"])
        self.assertFalse(verdict["address_again"])

    def test_another_refusal_is_not_a_manual_merge(self):
        data = posthog_ready()
        data["issue_comments"].append(conversation_comment("bob"))
        data["pr"]["is_draft"] = True
        self.assertFalse(self.assert_refused(data, "draft")["manual_merge"])

    def test_feedback_to_address_is_not_a_manual_merge(self):
        data = posthog_ready()
        data["issue_comments"].append(conversation_comment("bob"))
        verdict = self.assert_refused(data, "does not record when reviews were addressed", addressed=None)
        self.assertFalse(verdict["manual_merge"])

    def test_other_refusals_are_not_a_manual_merge(self):
        self.assertFalse(self.assert_refused(base_data("haacked") | {"timeline": [requested("bob")]}, "bob was requested")["manual_merge"])

    def test_a_mergeable_pr_is_not_a_manual_merge(self):
        self.assertFalse(self.assert_merges(posthog_ready())["manual_merge"])


ASKS = "Two asks before merge: rename fetchAll and add a test."
REVIEW_STATES = ("APPROVED", "COMMENTED", "CHANGES_REQUESTED", "DISMISSED")


class FeedbackAfterAddressingTest(MergeGateTest):
    """A person's review body or conversation comment that changed after --addressed-at needs another address pass."""

    def with_feedback(self, *reviews, comments=(), ready=posthog_ready):
        data = ready()
        data["reviews"] += list(reviews)
        data["issue_comments"] += list(comments)
        return data

    def assert_addresses_again(self, data, fragment, **kwargs):
        verdict = self.assert_refused(data, fragment, **kwargs)
        self.assertTrue(verdict["address_again"], verdict["reasons"])
        return verdict


    def test_human_approved_review_with_body_after_addressing_addresses_again_in_every_policy(self):
        for policy, ready in READY_DATA.items():
            with self.subTest(policy=policy):
                data = self.with_feedback(review("alice", "APPROVED", body=ASKS), ready=ready)
                verdict = self.assert_addresses_again(data, f"alice submitted a APPROVED review at {LATER}, after reviews were addressed")
                self.assertFalse(verdict["manual_merge"])

    def test_human_approved_review_with_body_before_addressing_passes(self):
        self.assert_merges(self.with_feedback(review("alice", "APPROVED", at=COMMENTED_AT, body=ASKS)))

    def test_human_approved_review_with_body_at_the_addressed_second_passes(self):
        verdict = self.assert_merges(self.with_feedback(review("alice", "APPROVED", at=ADDRESSED, body=ASKS)))
        self.assertFalse(verdict["address_again"])

    def test_blank_approval_body_after_addressing_passes(self):
        for body in ("", " ", "\n\t"):
            with self.subTest(body=body):
                verdict = self.assert_merges(self.with_feedback(review("alice", "APPROVED", body=body)))
                self.assertFalse(verdict["address_again"])

    def test_stamphog_approval_after_addressing_passes(self):
        data = posthog_ready()
        self.assertEqual([r["submitted_at"] for r in data["reviews"] if r["login"] == "stamphog[bot]"], [LATER])
        verdict = self.assert_merges(data)
        self.assertFalse(verdict["address_again"])

    def test_stamphog_approval_body_edited_after_addressing_passes(self):
        data = posthog_ready()
        data["reviews"] = [reviewhog_review(), review("stamphog[bot]", "APPROVED", at=COMMENTED_AT, kind="Bot", body="**Approved.** Consider renaming fetchAll.", edited=LATER)]
        verdict = self.assert_merges(data)
        self.assertFalse(verdict["address_again"])

    def test_other_bot_approval_with_body_after_addressing_passes(self):
        verdict = self.assert_merges(self.with_feedback(review("some-app[bot]", "APPROVED", kind="Bot", body="LGTM")))
        self.assertFalse(verdict["address_again"])

    def test_copilot_approval_with_body_after_addressing_passes(self):
        verdict = self.assert_merges(self.with_feedback(review("copilot-pull-request-reviewer[bot]", "APPROVED", kind="Bot", body="Looks good, but rename fetchAll.")))
        self.assertFalse(verdict["address_again"])

    def test_person_review_body_after_addressing_addresses_again_in_every_state(self):
        for state in REVIEW_STATES:
            with self.subTest(state=state):
                data = self.with_feedback(review("alice", state, body=ASKS))
                self.assert_addresses_again(data, f"alice submitted a {state} review at {LATER}")

    def test_deleted_user_approval_with_body_after_addressing_addresses_again(self):
        for login, name in (("", "a deleted user"), ("ghost", "ghost")):
            with self.subTest(login=login):
                data = self.with_feedback(review(login, "APPROVED", kind="", body=ASKS))
                self.assert_addresses_again(data, f"{name} submitted a APPROVED review at {LATER}")

    def test_approval_body_edited_after_addressing_addresses_again(self):
        data = self.with_feedback(review("alice", "APPROVED", at=COMMENTED_AT, body=ASKS, edited=LATER))
        verdict = self.assert_addresses_again(data, f"alice edited the body of a APPROVED review at {LATER}, after reviews were addressed")
        self.assertFalse(verdict["manual_merge"])

    def test_commented_review_body_edited_after_addressing_addresses_again(self):
        data = self.with_feedback(review("alice", "COMMENTED", OLD, COMMENTED_AT, body=ASKS, edited=LATER))
        self.assert_addresses_again(data, f"alice edited the body of a COMMENTED review at {LATER}")

    def test_review_body_edited_after_addressing_addresses_again_in_every_state(self):
        for state in REVIEW_STATES:
            with self.subTest(state=state):
                data = self.with_feedback(review("alice", state, at=COMMENTED_AT, body=ASKS, edited=LATER))
                self.assert_addresses_again(data, f"alice edited the body of a {state} review at {LATER}")

    def test_review_body_edited_before_addressing_passes(self):
        data = self.with_feedback(review("alice", "APPROVED", at=COMMENTED_AT, body=ASKS, edited="2026-11-04T10:45:00Z"))
        self.assertFalse(self.assert_merges(data)["address_again"])

    def test_author_review_body_edited_after_addressing_passes(self):
        data = self.with_feedback(review("haacked", "COMMENTED", at=COMMENTED_AT, body="Note to self", edited=LATER))
        self.assertFalse(self.assert_merges(data)["address_again"])

    def test_approval_without_a_known_edit_time_is_refused(self):
        approval = review("alice", "APPROVED", at=COMMENTED_AT, body=ASKS)
        approval["body_changed_at"] = None
        verdict = self.assert_refused(self.with_feedback(approval), "could not read when alice's APPROVED review body last changed")
        self.assertFalse(verdict["address_again"])
        self.assertFalse(verdict["manual_merge"])

    def test_approval_without_a_known_edit_time_submitted_after_addressing_addresses_again(self):
        approval = review("alice", "APPROVED", body=ASKS)
        approval["body_changed_at"] = None
        verdict = self.assert_addresses_again(self.with_feedback(approval), f"alice submitted a APPROVED review at {LATER}")
        self.assert_no_reason(verdict, "could not read when")

    def test_blank_approval_without_a_known_edit_time_passes(self):
        approval = review("alice", "APPROVED", at=COMMENTED_AT, body=" ")
        approval["body_changed_at"] = None
        self.assert_merges(self.with_feedback(approval))

    def test_review_edit_time_decides_whatever_body_rest_returned(self):
        # REST is read before GraphQL, so a body added between the two reads shows as a blank body with an edit time.
        before, after = "2026-11-04T10:45:00Z", "2026-11-04T12:30:00Z"
        rows = [
            ("blank approval, never edited, before the pass", "alice", "User", "APPROVED", " ", COMMENTED_AT, None, "merge"),
            ("blank approval, never edited, after the pass", "alice", "User", "APPROVED", "", LATER, None, "merge"),
            ("blank approval edited before the pass", "alice", "User", "APPROVED", "", COMMENTED_AT, before, "merge"),
            ("blank approval edited after the pass", "alice", "User", "APPROVED", "", COMMENTED_AT, LATER, "edited"),
            ("blank approval submitted and edited after the pass", "alice", "User", "APPROVED", "", LATER, after, "edited"),
            ("blank dismissed review edited after the pass", "alice", "User", "DISMISSED", "\n", COMMENTED_AT, LATER, "edited"),
            ("blank comment review edited after the pass", "alice", "User", "COMMENTED", "", COMMENTED_AT, LATER, "edited"),
            ("deleted user's blank approval edited after the pass", "", "", "APPROVED", "", COMMENTED_AT, LATER, "edited"),
            ("approval with a body edited after the pass", "alice", "User", "APPROVED", ASKS, COMMENTED_AT, LATER, "edited"),
            ("approval with a body edited before the pass", "alice", "User", "APPROVED", ASKS, COMMENTED_AT, before, "merge"),
            ("approval with a body submitted after the pass", "alice", "User", "APPROVED", ASKS, LATER, None, "submitted"),
            ("author's blank review edited after the pass", "haacked", "User", "COMMENTED", "", COMMENTED_AT, LATER, "merge"),
            ("bot's blank approval edited after the pass", "some-app[bot]", "Bot", "APPROVED", "", COMMENTED_AT, LATER, "merge"),
            ("stamphog's blank approval edited after the pass", "stamphog[bot]", "Bot", "APPROVED", "", COMMENTED_AT, LATER, "merge"),
            ("blank approval edited in its submission second, after the pass", "alice", "User", "APPROVED", "", LATER, LATER, "edited"),
            ("blank dismissed review edited in its submission second, after the pass", "alice", "User", "DISMISSED", "", LATER, LATER, "submitted"),
            ("deleted user's blank approval edited in its submission second, after the pass", "", "", "APPROVED", " ", LATER, LATER, "edited"),
            ("blank approval edited in its submission second, before the pass", "alice", "User", "APPROVED", "", COMMENTED_AT, COMMENTED_AT, "merge"),
            ("blank approval submitted after the pass, edited before its submission", "alice", "User", "APPROVED", "", LATER, before, "merge"),
            ("approval with a body edited in its submission second, after the pass", "alice", "User", "APPROVED", ASKS, LATER, LATER, "submitted"),
            ("author's blank approval edited in its submission second, after the pass", "haacked", "User", "APPROVED", "", LATER, LATER, "merge"),
            ("bot's blank approval edited in its submission second, after the pass", "some-app[bot]", "Bot", "APPROVED", "", LATER, LATER, "merge"),
        ]
        for name, login, kind, state, body, at, edited, expected in rows:
            with self.subTest(case=name):
                data = self.with_feedback(review(login, state, at=at, kind=kind, body=body, edited=edited))
                verdict = decide(data)
                reasons = " | ".join(verdict["reasons"])
                self.assertEqual(verdict["address_again"], expected != "merge", reasons)
                self.assertEqual(verdict["merge"], expected == "merge", reasons)
                if expected == "merge":
                    self.assertEqual(verdict["reasons"], [])
                else:
                    verb = "edited the body of" if expected == "edited" else "submitted"
                    self.assertIn(f"{login or 'a deleted user'} {verb} a {state} review at {max(at, edited or '')}, after reviews were addressed", reasons)

    def test_unsubmitted_review_edited_after_addressing_does_not_address_again(self):
        draft = review("alice", "APPROVED", at=None)
        draft["body_changed_at"] = LATER
        self.assertFalse(decide(self.with_feedback(draft))["address_again"])


    def test_person_conversation_comment_after_addressing_addresses_again(self):
        data = self.with_feedback(comments=[conversation_comment("bob", LATER)])
        verdict = self.assert_addresses_again(data, f"bob commented on the PR at {LATER}, after reviews were addressed")
        self.assertFalse(verdict["manual_merge"])

    def test_conversation_comment_edited_after_addressing_addresses_again(self):
        data = self.with_feedback(comments=[conversation_comment("bob", COMMENTED_AT, LATER)])
        self.assert_addresses_again(data, f"bob edited a comment on the PR at {LATER}, after reviews were addressed")

    def test_deleted_user_comment_after_addressing_addresses_again(self):
        for login, name in (("", "a deleted user"), ("ghost", "ghost")):
            with self.subTest(login=login):
                data = self.with_feedback(comments=[conversation_comment(login, LATER, kind="")])
                self.assert_addresses_again(data, f"{name} commented on the PR at {LATER}, after reviews were addressed")

    def test_conversation_comment_at_the_addressed_second_needs_only_a_manual_merge(self):
        verdict = self.assert_refused(self.with_feedback(comments=[conversation_comment("bob", ADDRESSED)]), "bob commented on the PR")
        self.assertFalse(verdict["address_again"])
        self.assertTrue(verdict["manual_merge"])

    def test_teammate_trigger_after_addressing_does_not_address_again(self):
        verdict = self.assert_merges(self.with_feedback(comments=[trigger(login="alice", at=LATER)]), reviewhog=False)
        self.assertFalse(verdict["address_again"])

    def test_comment_that_only_resembles_a_trigger_after_addressing_addresses_again(self):
        for body in ("@posthog reviewed this already", "please @posthog review"):
            with self.subTest(body=body):
                data = self.with_feedback(comments=[trigger(body=body, login="alice", at=LATER)])
                self.assert_addresses_again(data, f"alice commented on the PR at {LATER}, after reviews were addressed", reviewhog=False)

    def test_bot_and_author_conversation_comments_edited_after_addressing_pass(self):
        data = self.with_feedback(comments=[
            conversation_comment("haacked", COMMENTED_AT, LATER),
            conversation_comment("trunk-io[bot]", COMMENTED_AT, LATER, kind="Bot"),
        ])
        self.assertFalse(self.assert_merges(data)["address_again"])

    # Convergence: a pass that started after the item clears the address_again reason.

    def test_approval_body_covered_by_a_later_pass_merges(self):
        data = self.with_feedback(review("alice", "APPROVED", body=ASKS))
        self.assertFalse(self.assert_merges(data, addressed=AFTER_APPROVAL)["address_again"])

    def test_edited_approval_body_covered_by_a_later_pass_merges(self):
        data = self.with_feedback(review("alice", "APPROVED", at=COMMENTED_AT, body=ASKS, edited=LATER))
        self.assertFalse(self.assert_merges(data, addressed=AFTER_APPROVAL)["address_again"])

    def test_edited_commented_review_body_covered_by_a_later_pass_needs_only_a_manual_merge(self):
        data = self.with_feedback(review("alice", "COMMENTED", OLD, COMMENTED_AT, body=ASKS, edited=LATER))
        verdict = self.assert_refused(data, "alice left a review comment that /go never answers", addressed=AFTER_APPROVAL)
        self.assertFalse(verdict["address_again"])
        self.assertTrue(verdict["manual_merge"])

    def test_conversation_comment_covered_by_a_later_pass_needs_only_a_manual_merge(self):
        for name, comment in (("created", conversation_comment("bob", LATER)), ("edited", conversation_comment("bob", COMMENTED_AT, LATER))):
            with self.subTest(case=name):
                verdict = self.assert_refused(self.with_feedback(comments=[comment]), "bob commented on the PR", addressed=AFTER_APPROVAL)
                self.assertFalse(verdict["address_again"])
                self.assertTrue(verdict["manual_merge"])


class VeriaGateTest(MergeGateTest):
    """Veria AI's check run is a reviewer, and the gate refuses while pending-reviews.jq says Veria is reviewing the head."""

    def veria_reason(self, verdict):
        return [reason for reason in verdict["reasons"] if VERIA_REASON in reason]

    def assert_veria_refused(self, data, **kwargs):
        verdict = decide(data, **kwargs)
        self.assertFalse(verdict["merge"], verdict)
        reasons = self.veria_reason(verdict)
        self.assertEqual(len(reasons), 1, verdict["reasons"])
        self.assertIn(HEAD[:7], reasons[0])
        return verdict

    def assert_no_veria_reason(self, verdict):
        self.assertEqual(self.veria_reason(verdict), [], verdict["reasons"])

    def test_veria_pending_at_head_refuses_in_every_policy(self):
        for policy, ready in READY_DATA.items():
            with self.subTest(policy=policy):
                data = with_veria(ready(), RUNNING, veria_comment(veria_line("In progress")))
                self.assert_veria_refused(data)

    def test_veria_pending_at_head_refuses_when_pending_checks_are_allowed(self):
        data = with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("In progress")))
        verdict = self.assert_veria_refused(data, allow_pending_checks=True)
        self.assert_no_reason(verdict, f"check {VERIA_CHECK}")

    def test_veria_run_without_a_comment_refuses(self):
        self.assert_veria_refused(with_veria(posthog_ready(), RUNNING))

    def test_stuck_veria_check_with_a_done_head_line_merges(self):
        for allowed in (False, True):
            with self.subTest(allow_pending_checks=allowed):
                data = with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("1 new issue")))
                verdict = self.assert_merges(data, allow_pending_checks=allowed)
                self.assert_no_veria_reason(verdict)

    def test_actions_check_named_like_veria_refuses_without_pending_checks_allowed(self):
        data = with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("1 new issue")), checks=[ci_check_named_like_veria()])
        verdict = self.assert_refused(data, f"check {VERIA_CHECK} is IN_PROGRESS")
        self.assert_no_veria_reason(verdict)

    def test_failed_actions_check_named_like_veria_refuses_when_pending_checks_are_allowed(self):
        data = with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("1 new issue")), checks=[ci_check_named_like_veria("FAILURE", "fail")])
        self.assert_refused(data, f"check {VERIA_CHECK} is FAILURE", allow_pending_checks=True)

    def test_head_line_in_progress_while_an_older_line_is_done_refuses(self):
        comment = veria_comment(veria_line("1 new issue", OLD), veria_line("In progress"))
        self.assert_veria_refused(with_veria(posthog_ready(), RUNNING, comment))

    def test_only_an_older_commits_line_done_refuses(self):
        self.assert_veria_refused(with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("1 new issue", OLD))))

    def test_line_whose_short_sha_matches_the_head_but_not_its_full_sha_refuses(self):
        self.assert_veria_refused(with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("1 new issue", SAME_SHORT_SHA))))

    def test_done_head_line_from_a_person_or_another_bot_refuses(self):
        for login, kind in (("haacked", "User"), (VERIA_LOGIN, "User"), ("github-actions[bot]", "Bot")):
            with self.subTest(login=login, kind=kind):
                comments = [veria_comment(veria_line("In progress"), updated=VERIA_STARTED), veria_comment(veria_line("1 new issue"), login=login, kind=kind)]
                data = with_veria(posthog_ready(), RUNNING, *comments)
                self.assert_veria_refused(data)

    def test_newer_veria_comment_in_progress_beside_an_older_done_one_refuses(self):
        comments = [veria_comment(veria_line("In progress"), updated=VERIA_COMMENTED), veria_comment(veria_line("1 new issue"), updated=VERIA_STARTED)]
        self.assert_veria_refused(with_veria(posthog_ready(), RUNNING, *comments))

    def test_first_state_comment_with_only_reviews_heading_is_read(self):
        for status, refuses in (("In progress", True), ("No new issues", False)):
            with self.subTest(status=status):
                body = f"### Reviews\n\n{veria_line(status)}\n"
                data = with_veria(posthog_ready(), RUNNING, veria_comment(body=body))
                if refuses:
                    self.assert_veria_refused(data)
                else:
                    self.assert_merges(data)

    def test_in_progress_head_line_refuses_beside_a_later_run_at_the_same_commit(self):
        repo = veria_repo(runs=[veria_run(started="2026-11-04T11:10:03Z"), veria_run(started="2026-11-04T11:12:00Z", completed="2026-11-04T11:13:00Z")])
        self.assert_veria_refused(with_veria(posthog_ready(), repo, veria_comment(veria_line("In progress"), updated="2026-11-04T11:10:04Z")))

    def test_completed_run_without_a_head_line_refuses(self):
        for name, comments in (("no comment", []), ("only an older commit's line", [veria_comment(veria_line("1 new issue", OLD))])):
            with self.subTest(name=name):
                self.assert_veria_refused(with_veria(posthog_ready(), COMPLETED_RUN, *comments))

    def test_done_head_line_inside_a_fenced_example_refuses(self):
        for fence in ("```", "~~~"):
            with self.subTest(fence=fence):
                self.assert_veria_refused(with_veria(posthog_ready(), RUNNING, veria_comment(body=fenced_example(fence))))

    def test_done_head_line_that_is_not_a_reviews_list_line_at_column_0_refuses(self):
        done = veria_line("No new issues")
        bodies = {
            "indented four spaces": f"### Reviews\n\n    {done}\n",
            "after a fence in a list item": f"### Reviews\n\n- example:\n  ```\n  text\n```\n{done}\n```\n",
            "under an indented heading": f"### Reviews\n\nEarlier reviews.\n  ### PR overview\n\n{done}\n",
        }
        for name, body in bodies.items():
            with self.subTest(name=name):
                self.assert_veria_refused(with_veria(posthog_ready(), RUNNING, veria_comment(body=body)))

    def test_in_progress_head_line_refuses_whenever_the_comment_was_updated(self):
        for updated in (VERIA_SUITE, VERIA_STARTED, VERIA_COMMENTED):
            with self.subTest(updated=updated):
                self.assert_veria_refused(with_veria(posthog_ready(), COMPLETED_RUN, veria_comment(veria_line("In progress"), updated=updated)))

    def test_in_progress_head_line_without_a_run_refuses_after_the_grace_window(self):
        repo = veria_repo(suite_at=VERIA_SUITE)
        self.assert_veria_refused(with_veria(posthog_ready(), repo, veria_comment(veria_line("In progress"))))

    def test_in_progress_head_line_above_a_fenced_block_without_a_run_refuses_after_the_grace_window(self):
        body = f"### Reviews\n\n{veria_line('In progress')}\n\n```\nexample\n```\n"
        self.assert_veria_refused(with_veria(posthog_ready(), veria_repo(suite_at=VERIA_SUITE), veria_comment(body=body)))

    def test_head_commit_bullet_outside_the_reviews_section_refuses(self):
        body = f"### PR overview\n\n- [Latest commit](https://github.com/PostHog/posthog/pull/7/commits/{HEAD}) updates the default value\n\n### Reviews\n\n{veria_line('1 new issue', OLD)}\n"
        self.assert_veria_refused(with_veria(posthog_ready(), RUNNING, veria_comment(body=body)))

    def test_unknown_head_line_status_merges(self):
        self.assert_merges(with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("Skipped"))))

    def test_query_head_other_than_the_pr_head_refuses(self):
        repo = veria_repo(oid=OLD, runs=[veria_run()])
        self.assert_veria_refused(with_veria(posthog_ready(), repo, veria_comment(veria_line("1 new issue"))))

    def test_grace_window_expired_without_a_run_merges(self):
        data = with_veria(posthog_ready(), veria_repo(suite_at=VERIA_SUITE))
        verdict = self.assert_merges(data)
        self.assert_no_veria_reason(verdict)

    def test_no_run_within_the_grace_window_refuses(self):
        self.assert_veria_refused(with_veria(posthog_ready(), veria_repo(suite_at="2026-11-04T11:58:00Z")))

    def test_ready_event_within_the_grace_window_refuses_despite_an_old_suite(self):
        self.assert_veria_refused(with_veria(posthog_ready(), veria_repo(suite_at=VERIA_SUITE, ready_at="2026-11-04T11:59:00Z")))

    def test_another_apps_suite_within_the_grace_window_refuses_when_veria_has_no_suite(self):
        self.assert_veria_refused(with_veria(posthog_ready(), veria_repo(veria_suite=False, first_suite_at="2026-11-04T11:59:00Z")))

    def test_grace_window_boundary_reads_now_from_the_data(self):
        for suite_at, refuses in (("2026-11-04T11:55:00Z", True), ("2026-11-04T11:54:59Z", False)):
            with self.subTest(suite_at=suite_at):
                data = with_veria(posthog_ready(), veria_repo(suite_at=suite_at))
                if refuses:
                    self.assert_veria_refused(data)
                else:
                    self.assert_no_veria_reason(self.assert_merges(data))

    def test_now_after_the_grace_window_merges_the_same_pr(self):
        data = with_veria(posthog_ready(), veria_repo(suite_at="2026-11-04T11:58:00Z"))
        data["now"] = "2026-11-04T13:00:00Z"
        self.assert_merges(data)

    def test_no_suite_and_no_ready_event_refuses(self):
        self.assert_veria_refused(with_veria(posthog_ready(), veria_repo(veria_suite=False)))

    def test_repo_without_veria_gives_no_veria_reason(self):
        for policy, ready in READY_DATA.items():
            with self.subTest(policy=policy):
                verdict = self.assert_merges(with_veria(ready(), NO_VERIA))
                self.assert_no_veria_reason(verdict)

    def test_history_of_bot_prs_without_a_completed_run_gives_no_veria_reason(self):
        repo = veria_repo(history=(0, 0, 0), veria_suite=False)
        self.assert_no_veria_reason(self.assert_merges(with_veria(posthog_ready(), repo)))

    def test_pr_veria_does_not_review_gives_no_veria_reason(self):
        for name, repo in (
            ("draft", veria_repo(draft=True, suite_at="2026-11-04T11:59:00Z")),
            ("fork", veria_repo(fork=True, veria_suite=False, first_suite_at="2026-11-04T11:59:00Z")),
            ("bot author", veria_repo(author="Bot", runs=[veria_run(started=None)])),
        ):
            with self.subTest(name=name):
                data = with_veria(posthog_ready(), repo)
                self.assert_no_veria_reason(decide(data))

    def test_veria_commented_review_after_addressing_addresses_again(self):
        data = with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("1 new issue")))
        data["reviews"].append(review(VERIA_LOGIN, "COMMENTED", HEAD, LATER, "Bot"))
        verdict = self.assert_refused(data, f"{VERIA_LOGIN} submitted a COMMENTED review")
        self.assertTrue(verdict["address_again"])

    def test_veria_review_comment_after_addressing_addresses_again(self):
        data = with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("1 new issue")))
        data["review_comments"].append({"login": VERIA_LOGIN, "type": "Bot", "created_at": LATER})
        verdict = self.assert_refused(data, f"{VERIA_LOGIN} left a review comment at")
        self.assertTrue(verdict["address_again"])

    def test_veria_overview_comment_is_not_an_unanswered_comment(self):
        data = with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("1 new issue"), updated=LATER))
        self.assert_no_reason(self.assert_merges(data), "commented on the PR")


class SharedRulesTest(unittest.TestCase):
    def test_copilot_logins_come_from_the_shared_file(self):
        shared = json.loads((Path(__file__).resolve().parents[5] / "bin" / "lib" / "copilot-logins.json").read_text())
        self.assertEqual(merge_gate.COPILOT_LOGINS, set(shared))

    def test_reviewhog_round_comes_from_pending_reviews_jq(self):
        data = posthog_ready()
        data["issue_comments"].insert(0, conversation_comment("bob"))
        verdict = merge_gate.pending_reviews_verdict(data)
        self.assertEqual(verdict["reviewhog"], {"requested_at": REQUESTED, "completed_at": REVIEWHOG_DONE, "triggers": [1]})

    def test_veria_verdict_comes_from_pending_reviews_jq(self):
        data = with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("In progress")))
        verdict = merge_gate.pending_reviews_verdict(data)
        self.assertEqual(verdict["veria"], {"state": "pending", "reason": None, "head_sha": HEAD, "since": VERIA_STARTED})

    def test_pending_reviews_jq_runs_once_per_decision(self):
        data = with_veria(posthog_ready(), RUNNING, veria_comment(veria_line("In progress")))
        real_run = subprocess.run
        jq_runs = []

        def recording_run(argv, *args, **kwargs):
            if str(merge_gate.PENDING_REVIEWS_JQ) in [str(arg) for arg in argv]:
                jq_runs.append(argv)
            return real_run(argv, *args, **kwargs)

        with mock.patch.object(merge_gate.subprocess, "run", recording_run):
            decide(data)

        self.assertEqual(len(jq_runs), 1)


ROLLUP = [
    {"__typename": "CheckRun", "name": "tests", "workflowName": "CI", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-04T09:00:00Z"},
    {"__typename": "CheckRun", "name": "tests", "workflowName": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-04T09:30:00Z"},
    {"__typename": "CheckRun", "name": "slow", "workflowName": "CI", "status": "IN_PROGRESS", "conclusion": "", "startedAt": "2026-11-04T09:00:00Z"},
    {"__typename": "StatusContext", "context": "ci/legacy", "state": "PENDING", "startedAt": "2026-11-04T09:00:00Z"},
]


def graphql_review(database_id, submitted=LATER, edited=None, login="alice"):
    """Return a review with every field that the gate's GraphQL review queries can select."""
    return {"databaseId": database_id, "submittedAt": submitted, "lastEditedAt": edited, "author": {"__typename": "User", "login": login}, "onBehalfOf": {"nodes": []}}


ARGUMENT_LIST = r'\((?:"(?:[^"\\\n]|\\.)*"|[^(){}"])*\)'


def selected_review_fields(query):
    """Return {field: its sub-selection or None} for each node under the response keys repository > pullRequest > reviews > nodes.

    The helper tokenizes the whole query and parses every selection set from the operation's root.
    At each level of that path, every entry is a field with an optional alias and at most one argument list, and the path key appears once, with no alias, with the arguments that the real queries pass, and with a sub-selection.
    Inside nodes, no entry has an alias, a fragment, a directive, or a repeated field.
    Raises ValueError for any other query, including one that holds a comment, a block string, or anything before the query keyword or after the root selection set.
    """
    # The tokenizer does not read comments or block strings, which can hide a brace or a parenthesis.
    if "#" in query or '"""' in query:
        raise ValueError("cannot answer a query that holds a comment or a block string")
    # The four alternatives cover every character but whitespace and commas, so no part of the query goes unread.
    tokens = re.findall(rf"[{{}}]|{ARGUMENT_LIST}|\w+|[^\s,{{}}\w]+", query)

    position = 0

    def is_name(token):
        return re.fullmatch(r"\w+", token) is not None

    def is_arguments(token):
        return re.fullmatch(ARGUMENT_LIST, token) is not None

    def take_if(matches, ahead=0):
        """Return the token `ahead` places after the next one and move past it, or None when it does not match."""
        nonlocal position
        if position + ahead < len(tokens) and matches(tokens[position + ahead]):
            position += ahead + 1
            return tokens[position - 1]
        return None

    def selection_set():
        """Return the (response key, aliased, readable, arguments, sub-selection) entries up to the closing brace."""
        entries = []
        while (key := take_if(lambda token: True)) is not None:
            if key == "}":
                return entries
            if key == "{":
                entries.append((key, False, False, None, selection_set()))
                continue
            readable = is_name(key)
            aliased = readable and tokens[position : position + 1] == [":"] and take_if(is_name, ahead=1) is not None
            arguments = take_if(is_arguments) if readable else None
            entries.append((key, aliased, readable, arguments, selection_set() if take_if("{".__eq__) else None))
        raise ValueError("the fixture cannot read a query with an unclosed selection set")

    def unread(entries):
        return [key for key, _, readable, _, _ in entries if not readable]

    def node_fields(entries):
        fields = {}
        for key, aliased, readable, _, sub in entries:
            if not readable or aliased or key in fields:
                raise ValueError(f"the fixture cannot read {key} in the selection of a review node")
            fields[key] = None if sub is None else node_fields(sub)
        return fields

    opens = take_if("query".__eq__) and (take_if(is_name), take_if(is_arguments), take_if("{".__eq__))[-1]
    if not opens:
        raise ValueError("the fixture reads only a query keyword, an optional name, and one optional argument list before the first brace")
    entries = selection_set()
    if position != len(tokens):
        raise ValueError(f"the fixture cannot read {tokens[position]} after the query's selection set")
    # An argument such as a state filter or another PR number changes which reviews the query returns.
    path = {"repository": "(owner: $owner, name: $name)", "pullRequest": "(number: $number)", "reviews": "(first: 100, after: $endCursor)", "nodes": None}
    for path_key, path_arguments in path.items():
        found = [sub for key, aliased, _, arguments, sub in entries if key == path_key and not aliased and arguments == path_arguments and sub is not None]
        if unread(entries) or len(found) != 1 or sum(key == path_key for key, *_ in entries) != 1:
            raise ValueError(f"the fixture cannot read {unread(entries) or path_key} beside the one unaliased {path_key} selection")
        entries = found[0]
    return node_fields(entries)


def answer_selected(value, fields):
    if isinstance(value, list):
        return [answer_selected(item, fields) for item in value]
    if isinstance(value, dict) != (fields is not None) and value is not None:
        raise ValueError(f"the fixture cannot answer the selection {fields} of {value}")
    return value if fields is None or value is None else {field: answer_selected(value[field], sub) for field, sub in fields.items()}


def answered(query, reviews):
    """Return the reviews with only the fields the query selects at each depth.

    The fixture does not validate the query against GitHub's schema.
    It tells an object from a scalar by the fixture value, so null, an empty list, and empty braces answer as they are.
    """
    return answer_selected(list(reviews), selected_review_fields(query))


def review_edit_pages(*reviews):
    return [{"data": {"repository": {"pullRequest": {"reviews": {"nodes": answered(merge_gate.REVIEW_EDITS_QUERY, reviews)}}}}}]


def list_in_code_owner_query(raw, *reviews):
    raw["code_owners"][0][0]["data"]["repository"]["pullRequest"]["reviews"]["nodes"] = answered(merge_gate.code_owners.QUERY, reviews)


def raw_gh_output(rollup=ROLLUP):
    return {
        "pr": {
            "number": 7,
            "url": "https://github.com/haacked/dotfiles/pull/7",
            "state": "OPEN",
            "isDraft": False,
            "headRefOid": HEAD,
            "baseRefName": "main",
            "author": {"login": "haacked"},
            "reviewDecision": "",
            "mergeable": "MERGEABLE",
            "statusCheckRollup": rollup,
        },
        "checks": merge_gate.checks_rollup(rollup),
        "veria_repo": NO_VERIA,
        "repo": {"owner": {"login": "haacked"}, "name": "dotfiles", "defaultBranchRef": {"name": "main"}, "viewerDefaultMergeMethod": "MERGE", "mergeCommitAllowed": True, "squashMergeAllowed": False, "rebaseMergeAllowed": True},
        "reviews": [
            {"id": 1, "user": {"login": "alice", "type": "User"}, "author_association": "MEMBER", "state": "APPROVED", "commit_id": HEAD, "submitted_at": LATER, "body": ""},
            {"id": 2, "user": {"login": "bob", "type": "User"}, "author_association": "MEMBER", "state": "COMMENTED", "commit_id": OLD, "submitted_at": COMMENTED_AT, "body": "x"},
            {"id": 3, "user": {"login": "carol", "type": "User"}, "author_association": "MEMBER", "state": "COMMENTED", "commit_id": OLD, "submitted_at": COMMENTED_AT, "body": "x"},
        ],
        "review_edits": review_edit_pages(graphql_review(1), graphql_review(2, COMMENTED_AT, AFTER_APPROVAL, "bob")),
        "review_comments": [{"user": None, "created_at": LATER}],
        "issue_comments": [{"user": {"login": "posthog[bot]", "type": "Bot"}, "body": "x", "created_at": REQUESTED, "updated_at": LATER}],
        "timeline": [
            {"event": "labeled", "label": {"name": "posthog-review"}, "created_at": REQUESTED},
            {"event": "review_requested", "requested_reviewer": {"login": "alice", "type": "User"}, "created_at": REQUESTED},
            {"event": "review_requested", "requested_team": {"slug": "core"}, "created_at": REQUESTED},
            {"event": "committed"},
        ],
        "code_owners": ([{"data": {"repository": {
            "github": {"text": "posthog/hogql/** @PostHog/hogql\n"},
            "root": None,
            "docs": None,
            "pullRequest": {
                "author": {"login": "haacked"},
                "baseRef": {"branchProtectionRule": None},
                "reviewRequests": {"nodes": [{"asCodeOwner": True, "requestedReviewer": {"combinedSlug": "PostHog/hogql"}}]},
                "reviews": {"nodes": []},
            },
        }}}], [{"type": "pull_request", "parameters": {"require_code_owner_review": True}}]),
        "threads": [
            {"data": {"repository": {"pullRequest": {
                "reviewRequests": {"nodes": [
                    {"requestedReviewer": {"__typename": "Team", "slug": "core"}},
                    {"requestedReviewer": {"__typename": "Bot", "login": "copilot-pull-request-reviewer"}},
                ]},
                "reviewThreads": {"nodes": [
                {"isResolved": False, "comments": {"nodes": [
                    {"url": "u1", "author": {"login": "copilot-pull-request-reviewer", "__typename": "Bot"}},
                    {"url": "u1r", "author": {"login": "alice", "__typename": "User"}},
                ]}},
                {"isResolved": True, "comments": {"nodes": [{"url": "u2", "author": None}]}},
            ]},
            }}}},
        ],
    }


def normalized(raw):
    """Return normalize's data with the time that main() adds before it decides."""
    data = merge_gate.normalize(raw)
    data["now"] = LATER
    return data


class NormalizeTest(unittest.TestCase):
    def test_normalize_shapes(self):
        data = normalized(raw_gh_output())
        self.assertEqual(data["repo"]["owner"], "haacked")
        self.assertEqual(data["repo"]["default_branch"], "main")
        self.assertEqual(data["pr"]["base"], "main")
        self.assertEqual(data["repo"]["allowed_merge_methods"], ["MERGE", "REBASE"])
        self.assertEqual(
            sorted(data["pr"]["checks"], key=lambda c: c["name"]),
            [
                {"name": "ci/legacy", "state": "PENDING", "bucket": "pending", "after_failed_run": False},
                {"name": "slow", "state": "IN_PROGRESS", "bucket": "pending", "after_failed_run": False},
                {"name": "tests", "state": "SUCCESS", "bucket": "pass", "after_failed_run": False},
            ],
        )
        self.assertEqual(data["pr"]["review_requests"], [{"login": "core", "type": "Team"}, {"login": "copilot-pull-request-reviewer", "type": "Bot"}])
        self.assertEqual(data["pr"]["code_owners"], ["PostHog/hogql"])
        self.assertEqual(data["pr"]["code_owners_pending"], ["PostHog/hogql"])
        self.assertEqual(data["review_comments"], [{"login": "", "type": "", "created_at": LATER}])
        self.assertEqual(data["reviews"][0], {"login": "alice", "type": "User", "state": "APPROVED", "commit_id": HEAD, "submitted_at": LATER, "body_changed_at": LATER, "body_edited": False, "body": "", "association": "MEMBER"})
        self.assertEqual([r["body_changed_at"] for r in data["reviews"]], [LATER, AFTER_APPROVAL, None])
        self.assertEqual([r["body_edited"] for r in data["reviews"]], [False, True, False])
        self.assertEqual(data["issue_comments"], [{"login": "posthog[bot]", "type": "Bot", "body": "x", "created_at": REQUESTED, "updated_at": LATER}])
        self.assertEqual([e["event"] for e in data["timeline"]], ["review_requested"])
        self.assertEqual(data["timeline"][0]["reviewer"], {"login": "alice", "type": "User"})
        self.assertEqual(
            data["threads"],
            [
                {"resolved": False, "authors": [{"login": "copilot-pull-request-reviewer", "type": "Bot"}, {"login": "alice", "type": "User"}], "url": "u1"},
                {"resolved": True, "authors": [{"login": "", "type": ""}], "url": "u2"},
            ],
        )

    def test_review_edit_at_or_after_submission_is_an_edit(self):
        rows = [
            ("never edited", None, False, LATER),
            ("edited before submission", COMMENTED_AT, False, LATER),
            ("edited in the submission second", LATER, True, LATER),
            ("edited after submission", AFTER_APPROVAL, True, AFTER_APPROVAL),
        ]
        for name, edited_at, edited, changed_at in rows:
            with self.subTest(case=name):
                raw = raw_gh_output()
                raw["review_edits"] = review_edit_pages(graphql_review(1, edited=edited_at))
                approval = normalized(raw)["reviews"][0]
                self.assertEqual((approval["body_edited"], approval["body_changed_at"]), (edited, changed_at))

    def test_blank_approval_edited_in_its_submission_second_addresses_again(self):
        raw = mergeable_raw()
        raw["reviews"] = [{"id": 1, "user": {"login": "alice", "type": "User"}, "author_association": "MEMBER", "state": "APPROVED", "commit_id": HEAD, "submitted_at": LATER, "body": ""}]
        for edited_at, address_again in ((None, False), (LATER, True)):
            with self.subTest(edited_at=edited_at):
                raw["review_edits"] = review_edit_pages(graphql_review(1, edited=edited_at))
                verdict = merge_gate.decide(normalized(raw), HEAD, ADDRESSED, False)
                self.assertEqual((verdict["merge"], verdict["address_again"]), (not address_again, address_again), verdict["reasons"])

    def test_gate_merges_only_when_rest_returned_every_submitted_review_graphql_lists(self):
        edits, owners = "review_edits", "code-owner query"
        rows = [
            # name, REST's copy of review 42, the GraphQL lists that name it, its GraphQL submission time, --addressed-at, expected
            ("GraphQL lists only the review REST returned", None, (), None, ADDRESSED, "merge"),
            ("submitted after the pass", None, (edits,), LATER, ADDRESSED, "address again"),
            ("submitted before the pass", None, (edits,), COMMENTED_AT, ADDRESSED, "refuse"),
            ("submitted in the addressed second", None, (edits,), ADDRESSED, ADDRESSED, "refuse"),
            ("pending draft without a submission time", None, (edits,), None, ADDRESSED, "merge"),
            ("submitted after a pass that covers the listed review", None, (edits,), LATER, AFTER_APPROVAL, "refuse"),
            ("REST returned it pending, submitted after the pass", "pending", (edits,), LATER, ADDRESSED, "address again"),
            ("REST returned it pending, submitted before the pass", "pending", (edits,), COMMENTED_AT, ADDRESSED, "refuse"),
            ("REST returned it pending, and only the code-owner query lists it submitted", "pending", (owners,), LATER, ADDRESSED, "address again"),
            ("REST and both lists hold it pending", "pending", (edits, owners), None, ADDRESSED, "merge"),
            ("only the code-owner query lists it, submitted after the pass", None, (owners,), LATER, ADDRESSED, "address again"),
            ("only the code-owner query lists it, submitted before the pass", None, (owners,), COMMENTED_AT, ADDRESSED, "refuse"),
            ("only the code-owner query lists it, pending", None, (owners,), None, ADDRESSED, "merge"),
            ("both lists name it, submitted after the pass", None, (edits, owners), LATER, ADDRESSED, "address again"),
            ("REST returned it submitted, and both lists name it", "submitted", (edits, owners), LATER, ADDRESSED, "merge"),
            ("REST returned it submitted, and only the code-owner query lists it", "submitted", (owners,), LATER, ADDRESSED, "merge"),
        ]
        for name, rest_copy, lists, submitted_at, addressed, expected in rows:
            with self.subTest(case=name):
                raw = mergeable_raw()
                if rest_copy:
                    copy = {"id": 42, "user": {"login": "bob", "type": "User"}, "author_association": "MEMBER", "state": "PENDING", "commit_id": HEAD, "body": ""}
                    if rest_copy == "submitted":
                        copy.update(state="APPROVED", submitted_at=submitted_at)
                    raw["reviews"].append(copy)
                listed = [graphql_review(1), graphql_review(42, submitted_at, login="bob")]
                raw["review_edits"] = review_edit_pages(*(listed if edits in lists else listed[:1]))
                list_in_code_owner_query(raw, *(listed if owners in lists else listed[:1]))
                verdict = merge_gate.decide(normalized(raw), HEAD, addressed, False)
                reasons = " | ".join(verdict["reasons"])
                self.assertEqual((verdict["merge"], verdict["address_again"]), (expected == "merge", expected == "address again"), reasons)
                self.assertFalse(verdict["manual_merge"], reasons)
                if expected == "merge":
                    self.assertEqual(verdict["reasons"], [])
                else:
                    suffix = ", after reviews were addressed" if expected == "address again" else ""
                    self.assertEqual(verdict["reasons"], [f"the gate did not read a review submitted at {submitted_at}{suffix}"])

    def test_submitted_review_that_only_graphql_lists_refuses_without_an_addressed_time(self):
        for lists_it in ("review_edits", "code-owner query"):
            with self.subTest(lists_it=lists_it):
                raw = mergeable_raw()
                listed = [graphql_review(1), graphql_review(42, login="bob")]
                if lists_it == "review_edits":
                    raw["review_edits"] = review_edit_pages(*listed)
                else:
                    list_in_code_owner_query(raw, *listed)
                verdict = merge_gate.decide(normalized(raw), HEAD, None, False)
                self.assertFalse(verdict["merge"])
                self.assertIn(f"the gate did not read a review submitted at {LATER}", verdict["reasons"])

    def test_review_without_a_graphql_id_counts_as_unread(self):
        raw = mergeable_raw()
        raw["review_edits"] = review_edit_pages(graphql_review(1), graphql_review(None))
        verdict = merge_gate.decide(normalized(raw), HEAD, ADDRESSED, False)
        self.assertEqual((verdict["merge"], verdict["address_again"]), (False, True), verdict["reasons"])

    def test_listed_review_is_read_only_when_rest_returned_its_id(self):
        edits, owners = "review_edits", "code-owner query"
        absent = object()
        null_early, null_late = graphql_review(None, COMMENTED_AT, login="bob"), graphql_review(None, LATER, login="bob")
        rows = [
            # name, id of REST's submitted review, reviews listed beside review 1, the lists that name them, expected unread submission times, or KeyError when the read fails
            ("REST and GraphQL both return a null id", None, [graphql_review(None)], (edits,), [LATER]),
            ("REST returns no id, and GraphQL a null id", absent, [graphql_review(None)], (edits,), KeyError),
            ("REST returns a null id, and GraphQL lists a second null id", None, [null_early, null_late], (edits,), [LATER, COMMENTED_AT]),
            ("REST returns a null id, and the code-owner query lists a null id", None, [null_late], (owners,), [LATER]),
            ("two null ids, the later one listed first", 1, [null_late, null_early], (edits,), [LATER, COMMENTED_AT]),
            ("two null ids, the later one listed last", 1, [null_early, null_late], (edits,), [COMMENTED_AT, LATER]),
            ("two null ids in the code-owner query, the later one listed first", 1, [null_late, null_early], (owners,), [LATER, COMMENTED_AT]),
            ("one null id that both lists name", 1, [null_late], (edits, owners), [LATER]),
            ("two unread ids, the later one listed first", 1, [graphql_review(42, login="bob"), graphql_review(43, COMMENTED_AT, login="bob")], (edits,), [LATER, COMMENTED_AT]),
            ("two unread ids submitted in one second", 1, [graphql_review(42, login="bob"), graphql_review(43, login="bob")], (edits, owners), [LATER]),
            ("a pending review with a null id", 1, [graphql_review(None, None, login="bob")], (edits, owners), []),
        ]
        for name, rest_id, extra, lists, expected in rows:
            with self.subTest(case=name):
                raw = mergeable_raw()
                if rest_id is absent:
                    del raw["reviews"][0]["id"]
                else:
                    raw["reviews"][0]["id"] = rest_id
                first = graphql_review(1 if rest_id == 1 else None)
                raw["review_edits"] = review_edit_pages(first, *(extra if edits in lists else ()))
                list_in_code_owner_query(raw, first, *(extra if owners in lists else ()))
                if expected is KeyError:
                    self.assertRaises(KeyError, normalized, raw)
                    continue
                data = normalized(raw)
                self.assertEqual(data["unread_reviews"], expected)
                verdict = merge_gate.decide(data, HEAD, ADDRESSED, False)
                self.assertEqual((verdict["merge"], verdict["address_again"]), (not expected, LATER in expected), verdict["reasons"])

    def test_listed_review_without_a_field_the_gate_reads_fails_the_read(self):
        for lists_it in ("review_edits", "code-owner query"):
            for submitted_at, missing_from in ((None, 42), (LATER, 42), (LATER, 1)):
                for field in ("databaseId", "submittedAt"):
                    with self.subTest(lists_it=lists_it, submitted_at=submitted_at, missing_from=missing_from, field=field):
                        raw = mergeable_raw()
                        listed = [graphql_review(1), graphql_review(42, submitted_at, login="bob")]
                        if lists_it == "review_edits":
                            raw["review_edits"] = review_edit_pages(*listed)
                            nodes = raw["review_edits"][0]["data"]["repository"]["pullRequest"]["reviews"]["nodes"]
                        else:
                            list_in_code_owner_query(raw, *listed)
                            nodes = raw["code_owners"][0][0]["data"]["repository"]["pullRequest"]["reviews"]["nodes"]
                        del nodes[0 if missing_from == 1 else -1][field]
                        with self.assertRaises(KeyError):
                            normalized(raw)

    def test_fixture_answers_only_what_a_review_query_selects_at_each_depth(self):
        no_teams = graphql_review(7)
        review = {**no_teams, "onBehalfOf": {"nodes": [{"__typename": "Team", "combinedSlug": "PostHog/hogql"}]}}
        author, teams = {"login": "alice"}, {"nodes": [{"combinedSlug": "PostHog/hogql"}]}
        owner_node = {"databaseId": 7, "submittedAt": LATER, "author": author, "onBehalfOf": teams}
        edits_query, owners_query = merge_gate.REVIEW_EDITS_QUERY, merge_gate.code_owners.QUERY
        rows = [
            # name, query, text to replace, its replacement, fixture review, expected node or ValueError
            ("review_edits as written", edits_query, "", "", review, {"databaseId": 7, "lastEditedAt": None, "submittedAt": LATER}),
            ("the code-owner query as written", owners_query, "", "", review, owner_node),
            ("the author's login replaced", owners_query, "author { login }", "author { __typename }", review, {**owner_node, "author": {"__typename": "User"}}),
            ("the author's login beside its type", owners_query, "author { login }", "author { __typename login }", review, {**owner_node, "author": {"__typename": "User", "login": "alice"}}),
            ("the author dropped", owners_query, "author { login } ", "", review, {key: value for key, value in owner_node.items() if key != "author"}),
            ("the team slug dropped", owners_query, "nodes { combinedSlug }", "nodes { __typename }", review, {**owner_node, "onBehalfOf": {"nodes": [{"__typename": "Team"}]}}),
            ("the author without subfields", owners_query, "author { login }", "author", review, ValueError),
            ("the teams without subfields", owners_query, "nodes { combinedSlug }", "nodes", review, ValueError),
            ("a scalar with subfields", owners_query, "submittedAt", "submittedAt { login }", review, ValueError),
            ("an alias that names another fixture field", owners_query, "author { login }", "author { login: __typename }", review, ValueError),
            ("an alias that names no fixture field", owners_query, "author { login }", "author { who: login }", review, ValueError),
            ("an alias of a node field", edits_query, "lastEditedAt", "submittedAt: lastEditedAt", review, ValueError),
            ("an object selected twice with different subfields", owners_query, "author { login }", "author { login } author { __typename }", review, ValueError),
            ("a scalar selected twice", edits_query, "lastEditedAt", "lastEditedAt lastEditedAt", review, ValueError),
            ("a field with two selection sets", owners_query, "author { login }", "author { login } { __typename }", review, ValueError),
            ("a fragment spread", owners_query, "author { login }", "author { ...AuthorFields }", review, ValueError),
            ("an inline fragment", owners_query, "author { login }", "author { ... on User { login } }", review, ValueError),
            ("a directive on an object", owners_query, "author { login }", "author @skip(if: true) { login }", review, ValueError),
            ("a directive on a scalar", edits_query, "lastEditedAt", "lastEditedAt @include(if: true)", review, ValueError),
            ("a closing brace without its opening brace", owners_query, "author { login }", "author } login", review, ValueError),
            ("a closing brace before a field", edits_query, "submittedAt", "} submittedAt", review, ValueError),
            ("a stray closing parenthesis", edits_query, "lastEditedAt", "lastEditedAt )", review, ValueError),
            ("a stray opening parenthesis", edits_query, "lastEditedAt", "lastEditedAt (", review, ValueError),
            ("an unclosed argument list", owners_query, "author { login }", "author(x { login }", review, ValueError),
            ("two argument lists", owners_query, "author { login }", "author(a: 1)(b: 2) { login }", review, ValueError),
            ("an argument list before any field", edits_query, "databaseId", "(a: 1) databaseId", review, ValueError),
            ("fields separated by commas", edits_query, "databaseId lastEditedAt submittedAt", "databaseId, lastEditedAt, submittedAt", review, {"databaseId": 7, "lastEditedAt": None, "submittedAt": LATER}),
            ("an opening brace without its closing brace", owners_query, "author { login }", "author { login", review, ValueError),
            # The fixture answers only what the query selects under the response keys repository > pullRequest > reviews > nodes.
            ("an aliased larger connection before the reviews", edits_query, "      reviews(", "      other: reviews(first: 100, after: $endCursor) {\n        nodes { databaseId lastEditedAt submittedAt author { login } }\n      }\n      reviews(", review, {"databaseId": 7, "lastEditedAt": None, "submittedAt": LATER}),
            ("an aliased larger nodes before the nodes", edits_query, "nodes { databaseId lastEditedAt submittedAt }", "other:\n          nodes { databaseId lastEditedAt submittedAt }\n        nodes { databaseId }", review, {"databaseId": 7}),
            ("an alias of the pull request", edits_query, "pullRequest(", "pr: pullRequest(", review, ValueError),
            ("a fragment before the operation", edits_query, "\nquery(", "\nfragment F on PullRequestReview { databaseId }\nquery(", review, ValueError),
            ("a second operation after the query", edits_query, "  }\n}\n", "  }\n}\nquery Other { viewer { login } }\n", review, ValueError),
            ("a directive on a path field", edits_query, "after: $endCursor) {", "after: $endCursor) @include(if: true) {", review, ValueError),
            ("unbalanced arguments", edits_query, "databaseId", "databaseId(()", review, ValueError),
            ("a string argument that holds a brace, a quote, and a parenthesis", owners_query, "onBehalfOf(first: 20)", 'onBehalfOf(first: 20, query: "a{\\")b")', review, owner_node),
            ("a comment that hides a closing parenthesis", edits_query, "nodes { databaseId lastEditedAt submittedAt }", "nodes { databaseId(x: 1 # ) lastEditedAt submittedAt (\n) }", review, ValueError),
            ("a comment in a sibling that hides a brace", edits_query, "nodes { databaseId lastEditedAt submittedAt }", "nodes { databaseId lastEditedAt submittedAt } # {\n}", review, ValueError),
            ("a state filter on the reviews connection", edits_query, "reviews(first: 100,", "reviews(states: [PENDING], first: 100,", review, ValueError),
            ("a state filter on the code-owner reviews connection", owners_query, "reviews(first: 100,", "reviews(states: [PENDING], first: 100,", review, ValueError),
            ("another pull request", edits_query, "pullRequest(number: $number)", "pullRequest(number: 1)", review, ValueError),
            ("the reviews connection without arguments", edits_query, "reviews(first: 100, after: $endCursor)", "reviews", review, ValueError),
            ("a block string argument", edits_query, "nodes { databaseId lastEditedAt submittedAt }", 'nodes { databaseId(q: """a"b) lastEditedAt submittedAt (c"d""") }', review, ValueError),
            # These selections answer a value that holds no fixture data, so nothing unselected reaches the gate.
            ("an empty team list without subfields", owners_query, "nodes { combinedSlug }", "nodes", no_teams, {**owner_node, "onBehalfOf": {"nodes": []}}),
            ("a null author without subfields", owners_query, "author { login }", "author", {**review, "author": None}, {**owner_node, "author": None}),
            ("a null scalar with subfields", edits_query, "lastEditedAt", "lastEditedAt { id }", review, {"databaseId": 7, "lastEditedAt": None, "submittedAt": LATER}),
            ("an author with empty braces", owners_query, "author { login }", "author {}", review, {**owner_node, "author": {}}),
        ]
        for name, query, old, new, fixture, expected in rows:
            with self.subTest(case=name):
                self.assertIn(old, query)
                changed = query.replace(old, new)
                if isinstance(expected, dict):
                    self.assertEqual(answered(changed, [fixture]), [expected])
                else:
                    self.assertRaises(expected, answered, changed, [fixture])

    def test_code_owner_request_without_a_rule_requiring_it_is_not_a_code_owner(self):
        data = normalized(mergeable_raw())
        self.assertEqual(data["pr"]["code_owners"], [])

    def test_rerun_green_check_replaces_its_failed_run(self):
        data = normalized(raw_gh_output(ROLLUP[:2]))
        self.assertEqual(data["pr"]["checks"], [{"name": "tests", "state": "SUCCESS", "bucket": "pass", "after_failed_run": False}])

    def test_running_check_with_an_earlier_failed_run_refuses_when_pending_checks_are_allowed(self):
        for conclusion in ("FAILURE", "CANCELLED"):
            with self.subTest(conclusion=conclusion):
                rollup = [
                    {"__typename": "CheckRun", "name": "test", "workflowName": "CI", "status": "COMPLETED", "conclusion": conclusion, "startedAt": "2026-11-04T08:00:00Z"},
                    {"__typename": "CheckRun", "name": "test", "workflowName": "CI", "status": "IN_PROGRESS", "conclusion": "", "startedAt": "2026-11-04T09:00:00Z"},
                ]
                data = normalized(raw_gh_output(rollup))
                self.assertEqual([c["state"] for c in data["pr"]["checks"]], ["IN_PROGRESS"])
                verdict = merge_gate.decide(data, HEAD, ADDRESSED, True, allow_pending_checks=True)
                self.assertIn("check test is IN_PROGRESS, and its last finished run at this head did not pass", verdict["reasons"])

    def test_running_check_with_an_earlier_failed_run_of_another_check_passes_when_pending_checks_are_allowed(self):
        rollup = [
            {"__typename": "CheckRun", "name": "test", "workflowName": "Other", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-04T08:00:00Z"},
            {"__typename": "CheckRun", "name": "test", "workflowName": "CI", "status": "IN_PROGRESS", "conclusion": "", "startedAt": "2026-11-04T09:00:00Z"},
        ]
        data = normalized(raw_gh_output(rollup))
        verdict = merge_gate.decide(data, HEAD, ADDRESSED, True, allow_pending_checks=True)
        self.assertEqual([r for r in verdict["reasons"] if r.startswith("check test is IN_PROGRESS")], [])

    def running_check_reasons(self, rollup):
        data = normalized(raw_gh_output(rollup))
        verdict = merge_gate.decide(data, HEAD, ADDRESSED, True, allow_pending_checks=True)
        return [reason for reason in verdict["reasons"] if reason.startswith("check ")]

    def test_running_check_after_a_stale_or_startup_failure_refuses_when_pending_checks_are_allowed(self):
        for conclusion in ("STALE", "STARTUP_FAILURE"):
            with self.subTest(conclusion=conclusion):
                rollup = [
                    {"__typename": "CheckRun", "name": "test", "workflowName": "CI", "status": "COMPLETED", "conclusion": conclusion, "startedAt": "2026-11-04T08:00:00Z"},
                    {"__typename": "CheckRun", "name": "test", "workflowName": "CI", "status": "IN_PROGRESS", "conclusion": "", "startedAt": "2026-11-04T09:00:00Z"},
                ]
                self.assertEqual(self.running_check_reasons(rollup), ["check test is IN_PROGRESS, and its last finished run at this head did not pass"])

    def test_running_check_after_a_passing_retry_passes_when_pending_checks_are_allowed(self):
        rollup = [
            {"__typename": "CheckRun", "name": "test", "workflowName": "CI", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-04T07:00:00Z"},
            {"__typename": "CheckRun", "name": "test", "workflowName": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-04T08:00:00Z"},
            {"__typename": "CheckRun", "name": "test", "workflowName": "CI", "status": "IN_PROGRESS", "conclusion": "", "startedAt": "2026-11-04T09:00:00Z"},
        ]
        self.assertEqual(self.running_check_reasons(rollup), [])

    def test_commit_status_does_not_inherit_a_check_run_failure_with_the_same_name(self):
        rollup = [
            {"__typename": "CheckRun", "name": "build", "workflowName": "", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-04T07:00:00Z"},
            {"__typename": "CheckRun", "name": "build", "workflowName": "", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-04T08:00:00Z"},
            {"__typename": "StatusContext", "context": "build", "state": "PENDING", "startedAt": "2026-11-04T09:00:00Z"},
        ]
        self.assertEqual(self.running_check_reasons(rollup), [])

    def test_failed_run_that_jq_merges_through_a_slash_refuses_the_running_check(self):
        rollup = [
            {"__typename": "CheckRun", "name": "unit/linux", "workflowName": "CI", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-04T08:00:00Z"},
            {"__typename": "CheckRun", "name": "unit", "workflowName": "linux/CI", "status": "IN_PROGRESS", "conclusion": "", "startedAt": "2026-11-04T09:00:00Z"},
        ]
        self.assertEqual(self.running_check_reasons(rollup), ["check unit is IN_PROGRESS, and its last finished run at this head did not pass"])

    def test_check_name_with_a_line_separator_is_read(self):
        rollup = [{"__typename": "CheckRun", "name": "test\N{LINE SEPARATOR}linux", "workflowName": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-04T09:00:00Z"}]
        self.assertEqual(self.running_check_reasons(rollup), [])

    def test_normalized_cancelled_check_refuses_when_pending_checks_are_allowed(self):
        rollup = [{"__typename": "CheckRun", "name": "build", "workflowName": "CI", "status": "COMPLETED", "conclusion": "CANCELLED", "startedAt": "2026-11-04T09:00:00Z"}]
        data = normalized(raw_gh_output(rollup))
        verdict = merge_gate.decide(data, HEAD, ADDRESSED, True, allow_pending_checks=True)
        self.assertIn("check build is CANCELLED", verdict["reasons"])

    def test_empty_rollup_has_no_checks(self):
        self.assertEqual(merge_gate.checks_rollup(None), [])

    def test_normalized_running_checks_pass_when_pending_checks_are_allowed(self):
        data = normalized(raw_gh_output())
        verdict = merge_gate.decide(data, HEAD, ADDRESSED, True, allow_pending_checks=True)
        self.assertFalse(any(reason.startswith("check ") for reason in verdict["reasons"]), verdict["reasons"])

    def test_normalized_pending_bucket_that_is_not_running_refuses_when_pending_checks_are_allowed(self):
        rollup = [
            {"__typename": "CheckRun", "name": "boot", "workflowName": "CI", "status": "COMPLETED", "conclusion": "STARTUP_FAILURE", "startedAt": "2026-11-04T09:00:00Z"},
            {"__typename": "CheckRun", "name": "old", "workflowName": "CI", "status": "COMPLETED", "conclusion": "STALE", "startedAt": "2026-11-04T09:00:00Z"},
            {"__typename": "StatusContext", "context": "ci/blank", "state": "", "startedAt": "2026-11-04T09:00:00Z"},
        ]
        data = normalized(raw_gh_output(rollup))
        self.assertEqual({c["bucket"] for c in data["pr"]["checks"]}, {"pending"})
        verdict = merge_gate.decide(data, HEAD, ADDRESSED, True, allow_pending_checks=True)
        for reason in ("check boot is STARTUP_FAILURE", "check old is STALE", "check ci/blank is UNKNOWN"):
            self.assertIn(reason, verdict["reasons"])

    def test_normalized_pending_checks_refuse(self):
        data = normalized(raw_gh_output())
        verdict = merge_gate.decide(data, HEAD, ADDRESSED, True)
        self.assertIn("check slow is IN_PROGRESS", verdict["reasons"])
        self.assertIn("check ci/legacy is PENDING", verdict["reasons"])

    def test_normalize_carries_the_veria_repository(self):
        raw = raw_gh_output()
        raw["veria_repo"] = RUNNING
        self.assertEqual(merge_gate.normalize(raw)["veria_repo"], RUNNING)

    def test_normalize_leaves_veria_check_runs_out(self):
        rollup = [
            {"__typename": "CheckRun", "name": "tests", "workflowName": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-04T09:00:00Z"},
            veria_node(),
        ]
        checks = merge_gate.normalize(raw_gh_output(rollup))["pr"]["checks"]
        self.assertEqual([c["name"] for c in checks], ["tests"])

    def test_veria_rerun_after_a_failed_run_does_not_mark_a_status_named_like_veria(self):
        # The StatusContext's (name, workflow) key matches the key of Veria's check run.
        rollup = [
            {"__typename": "CheckRun", "name": VERIA_CHECK, "workflowName": "", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-04T08:00:00Z"},
            veria_node(),
            {"__typename": "StatusContext", "context": VERIA_CHECK, "state": "PENDING", "startedAt": "2026-11-04T09:00:00Z"},
        ]
        checks = merge_gate.normalize(raw_gh_output(rollup))["pr"]["checks"]
        self.assertEqual(checks, [{"name": VERIA_CHECK, "state": "PENDING", "bucket": "pending", "after_failed_run": False}])

    def normalized_veria(self, rollup, repo, *comments):
        raw = mergeable_raw(rollup)
        raw["veria_repo"] = repo
        data = normalized(raw)
        data["issue_comments"] += list(comments)
        data["now"] = LATER
        return data

    def test_normalized_stuck_veria_check_with_a_done_head_line_merges(self):
        for workflow in ("", None):
            for allowed in (False, True):
                with self.subTest(workflow=workflow, allow_pending_checks=allowed):
                    rollup = [
                        *ROLLUP[:2],
                        {"__typename": "CheckRun", "name": VERIA_CHECK, "workflowName": workflow, "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-04T08:00:00Z"},
                        {"__typename": "CheckRun", "name": VERIA_CHECK, "workflowName": workflow, "status": "IN_PROGRESS", "conclusion": None, "startedAt": "2026-11-04T09:00:00Z"},
                    ]
                    data = self.normalized_veria(rollup, RUNNING, veria_comment(veria_line("1 new issue")))
                    verdict = merge_gate.decide(data, HEAD, ADDRESSED, True, allow_pending_checks=allowed)
                    self.assertTrue(verdict["merge"], verdict["reasons"])

    def test_normalized_veria_check_in_every_unfinished_or_failed_state_does_not_refuse(self):
        nodes = [veria_node(state) for state in (*RUNNING_STATES, *NOT_RUNNING_PENDING_STATES)]
        nodes += [veria_node("COMPLETED", conclusion) for conclusion in ("FAILURE", "CANCELLED", "TIMED_OUT")]
        for node in nodes:
            with self.subTest(status=node["status"], conclusion=node["conclusion"]):
                data = self.normalized_veria([*ROLLUP[:2], node], RUNNING, veria_comment(veria_line("No new issues")))
                self.assertEqual([c["name"] for c in data["pr"]["checks"]], ["tests"])
                verdict = merge_gate.decide(data, HEAD, ADDRESSED, True)
                self.assertTrue(verdict["merge"], verdict["reasons"])

    def test_normalized_veria_check_does_not_hide_a_failing_ci_check(self):
        e2e = {"__typename": "CheckRun", "name": "e2e", "workflowName": "CI", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-04T09:00:00Z"}
        data = self.normalized_veria([*ROLLUP[:2], veria_node(), e2e], RUNNING, veria_comment(veria_line("1 new issue")))
        verdict = merge_gate.decide(data, HEAD, ADDRESSED, True, allow_pending_checks=True)
        self.assertEqual([r for r in verdict["reasons"] if r.startswith("check ")], ["check e2e is FAILURE"])

    def test_normalized_veria_check_still_reviewing_refuses_with_the_veria_reason(self):
        rollup = [*ROLLUP[:2], {"__typename": "CheckRun", "name": VERIA_CHECK, "workflowName": "", "status": "IN_PROGRESS", "conclusion": None, "startedAt": "2026-11-04T09:00:00Z"}]
        data = self.normalized_veria(rollup, RUNNING, veria_comment(veria_line("In progress")))
        verdict = merge_gate.decide(data, HEAD, ADDRESSED, True, allow_pending_checks=True)
        self.assertEqual([r for r in verdict["reasons"] if r.startswith("check ")], [])
        self.assertTrue(any(VERIA_REASON in r for r in verdict["reasons"]), verdict["reasons"])

    def test_normalized_check_named_like_veria_that_is_not_an_app_check_run_refuses(self):
        cases = {
            "actions job": {"__typename": "CheckRun", "name": VERIA_CHECK, "workflowName": "CI", "status": "IN_PROGRESS", "conclusion": None, "startedAt": "2026-11-04T09:00:00Z"},
            "status context": {"__typename": "StatusContext", "context": VERIA_CHECK, "state": "PENDING", "startedAt": "2026-11-04T09:00:00Z"},
        }
        for name, node in cases.items():
            with self.subTest(name=name):
                data = self.normalized_veria([*ROLLUP[:2], node], RUNNING, veria_comment(veria_line("1 new issue")))
                verdict = merge_gate.decide(data, HEAD, ADDRESSED, True)
                self.assertTrue(any(r.startswith(f"check {VERIA_CHECK} is ") for r in verdict["reasons"]), verdict["reasons"])

    def test_failed_actions_job_named_like_veria_still_marks_its_rerun_behind_a_failed_run(self):
        rollup = [
            {"__typename": "CheckRun", "name": VERIA_CHECK, "workflowName": "CI", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-11-04T08:00:00Z"},
            {"__typename": "CheckRun", "name": VERIA_CHECK, "workflowName": "CI", "status": "IN_PROGRESS", "conclusion": None, "startedAt": "2026-11-04T09:00:00Z"},
        ]
        self.assertEqual(self.running_check_reasons(rollup), [f"check {VERIA_CHECK} is IN_PROGRESS, and its last finished run at this head did not pass"])


def mergeable_raw(rollup=ROLLUP[:2]):
    raw = raw_gh_output(rollup)
    raw["reviews"] = raw["reviews"][:1]
    raw["review_edits"] = review_edit_pages(graphql_review(1))
    raw["threads"] = []
    raw["timeline"] = []
    raw["review_comments"] = []
    raw["code_owners"] = (raw["code_owners"][0], [])
    return raw


def posthog_without_reviewhog_raw():
    raw = mergeable_raw()
    raw["pr"]["url"] = "https://github.com/PostHog/posthog/pull/7"
    raw["repo"]["owner"] = {"login": "PostHog"}
    raw["issue_comments"] = []
    return raw


class MainTest(unittest.TestCase):
    def run_main(self, argv, fetched=(), error=None):
        out = io.StringIO()
        pages = list(fetched)
        self.sleeps = []

        def fake_fetch(_pr):
            if error:
                raise merge_gate.GateError(error)
            return pages.pop(0)

        with mock.patch.object(merge_gate, "fetch", fake_fetch), mock.patch.object(merge_gate.time, "sleep", self.sleeps.append), mock.patch("sys.stdout", out):
            code = merge_gate.main(argv)
        return code, json.loads(out.getvalue())

    def test_refusal_exits_3(self):
        code, verdict = self.run_main(["--head", HEAD, "--addressed-at", ADDRESSED], [raw_gh_output()])
        self.assertEqual(code, 3)
        self.assertFalse(verdict["merge"])

    def test_merge_exits_0(self):
        raw = mergeable_raw()
        code, verdict = self.run_main(["--head", HEAD, "--addressed-at", ADDRESSED], [raw])
        self.assertEqual(code, 0, verdict)
        self.assertEqual(verdict["method"], "merge")

    def test_no_reviewhog_flag_drops_the_reviewhog_requirement(self):
        argv = ["--head", HEAD, "--addressed-at", ADDRESSED]
        code, verdict = self.run_main([*argv, "--no-reviewhog"], [posthog_without_reviewhog_raw()])
        self.assertEqual(code, 0, verdict)
        code, verdict = self.run_main(argv, [posthog_without_reviewhog_raw()])
        self.assertEqual(code, 3)
        self.assertIn("no ReviewHog round was requested on this PR", verdict["reasons"])

    def test_allow_pending_checks_flag_reaches_decide(self):
        argv = ["--head", HEAD, "--addressed-at", ADDRESSED]
        code, verdict = self.run_main([*argv, "--allow-pending-checks"], [mergeable_raw(ROLLUP[:3])])
        self.assertEqual(code, 0, verdict)
        code, verdict = self.run_main(argv, [mergeable_raw(ROLLUP[:3])])
        self.assertEqual(code, 3)
        self.assertIn("check slow is IN_PROGRESS", verdict["reasons"])

    def test_unknown_mergeability_is_read_again_once(self):
        unknown = mergeable_raw()
        unknown["pr"]["mergeable"] = "UNKNOWN"
        code, verdict = self.run_main(["--head", HEAD, "--addressed-at", ADDRESSED], [unknown, mergeable_raw()])
        self.assertEqual(code, 0, verdict)
        self.assertEqual(self.sleeps, [merge_gate.MERGEABILITY_RETRY_SECONDS])

    def test_unknown_mergeability_twice_is_refused(self):
        unknown = mergeable_raw()
        unknown["pr"]["mergeable"] = "UNKNOWN"
        code, verdict = self.run_main(["--head", HEAD, "--addressed-at", ADDRESSED], [unknown, unknown])
        self.assertEqual(code, 3)
        self.assertIn("GitHub reports the PR as UNKNOWN, not MERGEABLE", verdict["reasons"])

    def test_grace_window_is_measured_from_a_clock_read_before_the_fetch(self):
        raw = mergeable_raw()
        raw["veria_repo"] = veria_repo(suite_at="2026-11-04T11:55:01Z")
        clock = ["2026-11-04T12:00:00Z"]
        out = io.StringIO()

        def slow_fetch(_pr):
            clock[0] = "2026-11-04T12:02:00Z"
            return raw

        with mock.patch.object(merge_gate, "fetch", slow_fetch), mock.patch.object(merge_gate.time, "strftime", lambda *_: clock[0]), mock.patch("sys.stdout", out):
            code = merge_gate.main(["--head", HEAD, "--addressed-at", ADDRESSED])
        verdict = json.loads(out.getvalue())
        self.assertEqual(code, 3, verdict)
        self.assertTrue(any(VERIA_REASON in reason for reason in verdict["reasons"]), verdict["reasons"])

    def test_review_query_that_drops_a_field_the_gate_reads_fails_the_read(self):
        rows = [
            ("neither query drops a field", merge_gate, "REVIEW_EDITS_QUERY", "", 3),
            ("review_edits drops databaseId", merge_gate, "REVIEW_EDITS_QUERY", "databaseId", 1),
            ("review_edits drops lastEditedAt", merge_gate, "REVIEW_EDITS_QUERY", "lastEditedAt", 1),
            ("review_edits drops submittedAt", merge_gate, "REVIEW_EDITS_QUERY", "submittedAt", 1),
            ("the code-owner query drops databaseId", merge_gate.code_owners, "QUERY", "databaseId", 1),
            ("the code-owner query drops submittedAt", merge_gate.code_owners, "QUERY", "submittedAt", 1),
        ]
        for name, module, constant, field, exit_code in rows:
            with self.subTest(case=name):
                query = getattr(module, constant)
                self.assertTrue(not field or re.search(rf"\b{field}\b", query), f"{constant} does not select {field}")
                with mock.patch.object(module, constant, re.sub(rf"\b{field} ", "", query) if field else query):
                    raw = mergeable_raw()
                    listed = [graphql_review(1), graphql_review(42, login="bob")]
                    raw["review_edits"] = review_edit_pages(*listed)
                    list_in_code_owner_query(raw, *listed)
                code, verdict = self.run_main(["--head", HEAD], [raw])
                self.assertEqual(code, exit_code, verdict)
                if exit_code == 1:
                    self.assertEqual(verdict, {"merge": False, "error": repr(field)})
                else:
                    self.assertIn(f"the gate did not read a review submitted at {LATER}", verdict["reasons"])

    def test_fetch_failure_exits_1(self):
        code, verdict = self.run_main(["--head", HEAD], error="gh pr view failed")
        self.assertEqual(code, 1)
        self.assertEqual(verdict, {"merge": False, "error": "gh pr view failed"})

    def test_reviewhog_verdict_failure_exits_1(self):
        raw = mergeable_raw()
        raw["pr"]["url"] = "https://github.com/PostHog/posthog/pull/7"
        raw["repo"]["owner"] = {"login": "PostHog"}
        with mock.patch.object(merge_gate, "PENDING_REVIEWS_JQ", Path("/nonexistent/pending-reviews.jq")):
            code, verdict = self.run_main(["--head", HEAD, "--addressed-at", ADDRESSED], [raw])
        self.assertEqual(code, 1)
        self.assertFalse(verdict["merge"])
        self.assertIn("pending-reviews.jq failed", verdict["error"])

    def test_malformed_addressed_time_is_rejected(self):
        with mock.patch("sys.stderr", io.StringIO()), self.assertRaises(SystemExit) as raised:
            merge_gate.main(["--head", HEAD, "--addressed-at", "2026-11-04 11:00"])
        self.assertEqual(raised.exception.code, 2)


# A fake gh that answers merge-gate.py's and check-pending-reviews.sh's calls for
# haacked/dotfiles#7 from the JSON file FAKE_GH_WORLD names. Any other call fails, so a new
# call shape shows up as an error that names it.
FAKE_GH = r'''
import json, os, subprocess, sys

args = sys.argv[1:]
world = json.load(open(os.environ["FAKE_GH_WORLD"]))
joined = " ".join(args)


def fail(message):
    sys.stderr.write(message + "\n")
    sys.exit(1)


def option(name):
    return args[args.index(name) + 1] if name in args else None


def empty_page(field, extra=None):
    return {"data": {"repository": {"pullRequest": {**(extra or {}), field: {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []}}}}}


if args[:2] == ["pr", "view"]:
    out = world["pr"]
elif args[:2] == ["repo", "view"]:
    out = world["repo"]
elif args[:2] == ["api", "graphql"]:
    if "veriaSuites" in joined:
        if os.environ.get("FAKE_GH_VERIA_READ"):
            open(os.environ["FAKE_GH_VERIA_READ"], "w").close()
        if world["veria"] == "FAIL":
            fail("HTTP 502: Bad Gateway")
        out = world["veria"]
    elif "reviewThreads" in joined:
        out = empty_page("reviewThreads", {"reviewRequests": {"nodes": []}})
    elif "lastEditedAt" in joined:
        out = empty_page("reviews")
    elif "reviewRequests" in joined:
        out = {"data": {"repository": {"pullRequest": {"reviewRequests": {"nodes": []}}}}}
    else:
        fail("fake gh: unexpected call: gh " + joined)
elif args[:1] == ["api"]:
    path = next((a for a in args[1:] if a.startswith("repos/")), "").split("?")[0]
    routes = {
        "repos/haacked/dotfiles/pulls/7": {"head": {"sha": world["pr"]["headRefOid"]}},
        "repos/haacked/dotfiles/pulls/7/reviews": world["reviews"],
        "repos/haacked/dotfiles/pulls/7/comments": [],
        "repos/haacked/dotfiles/issues/7/comments": world["issue_comments"],
        "repos/haacked/dotfiles/issues/7/timeline": [],
    }
    if path not in routes:
        fail("fake gh: unexpected call: gh " + joined)
    out = routes[path]
else:
    fail("fake gh: unexpected call: gh " + joined)

if "--slurp" in args:
    out = [out]
text = json.dumps(out)
projection = option("--jq") or option("-q")
if projection is not None:
    result = subprocess.run(["jq", "-c", projection], input=text, capture_output=True, text=True)
    if result.returncode != 0:
        fail(result.stderr)
    text = result.stdout
print(text)
'''

CHECK_PENDING_REVIEWS = merge_gate.SKILLS_DIR / "wait-for-pr-reviews" / "scripts" / "check-pending-reviews.sh"
CI_PASSED = {"__typename": "CheckRun", "name": "tests", "workflowName": "CI", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-11-04T09:00:00Z"}
VERIA_NODE = {"__typename": "CheckRun", "name": VERIA_CHECK, "workflowName": "", "status": "IN_PROGRESS", "conclusion": None, "startedAt": VERIA_STARTED}


def rest_comment(comment):
    return {"user": {"login": comment["login"], "type": comment["type"]}, "body": comment["body"], "created_at": comment["created_at"], "updated_at": comment["updated_at"]}


def gh_world(repo=NO_VERIA, comments=(), rollup=(CI_PASSED,), draft=False):
    """Return a fake-gh world for a ready haacked/dotfiles#7 that the gate merges when Veria does not refuse it."""
    return {
        "pr": {
            "number": 7, "url": "https://github.com/haacked/dotfiles/pull/7", "state": "OPEN", "isDraft": draft,
            "headRefOid": HEAD, "baseRefName": "main", "author": {"login": "haacked"}, "reviewDecision": "",
            "mergeable": "MERGEABLE", "statusCheckRollup": list(rollup),
        },
        "repo": {"owner": {"login": "haacked"}, "name": "dotfiles", "defaultBranchRef": {"name": "main"}, "viewerDefaultMergeMethod": "MERGE", "mergeCommitAllowed": True, "squashMergeAllowed": False, "rebaseMergeAllowed": True},
        "reviews": [],
        "issue_comments": [rest_comment(c) for c in comments],
        "veria": "FAIL" if repo == "FAIL" else {"data": {"repository": repo}},
    }


class FakeGhTest(unittest.TestCase):
    """Runs the real gh calls of merge-gate.py and check-pending-reviews.sh against a fake gh on PATH."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        gh = Path(cls.tmp.name) / "gh"
        gh.write_text(f"#!{sys.executable}\n" + FAKE_GH)
        gh.chmod(0o755)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def env(self, world):
        path = Path(self.tmp.name) / f"world-{self.id()}.json"
        path.write_text(json.dumps(world))
        return {"PATH": f"{self.tmp.name}{os.pathsep}{os.environ['PATH']}", "FAKE_GH_WORLD": str(path)}

    def run_gate(self, world, *argv):
        out = io.StringIO()
        with mock.patch.dict(os.environ, self.env(world)), mock.patch.object(merge_gate.time, "sleep"), mock.patch("sys.stdout", out):
            code = merge_gate.main(["--head", HEAD, "--addressed-at", ADDRESSED, *argv])
        return code, json.loads(out.getvalue())

    def gate_veria(self, world):
        """Return the Veria verdict the gate computes from its own fetch of the world."""
        with mock.patch.dict(os.environ, self.env(world)):
            data = normalized(merge_gate.fetch(None))
        data["now"] = time_now()
        return merge_gate.pending_reviews_verdict(data)["veria"]

    def wait_loop_veria(self, world):
        result = subprocess.run([str(CHECK_PENDING_REVIEWS), "haacked/dotfiles", "7"], env={**os.environ, **self.env(world)}, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout)["veria"]


def time_now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


class MainVeriaTest(FakeGhTest):
    def veria_reasons(self, verdict):
        return [r for r in verdict.get("reasons", []) if VERIA_REASON in r]

    def test_the_fake_gh_world_merges_without_veria(self):
        code, verdict = self.run_gate(gh_world())
        self.assertEqual(code, 0, verdict)

    def test_failed_veria_query_exits_1(self):
        code, verdict = self.run_gate(gh_world("FAIL"))
        self.assertEqual(code, 1, verdict)
        self.assertFalse(verdict["merge"])
        self.assertIn("error", verdict)

    def test_veria_query_without_a_repository_exits_1(self):
        code, verdict = self.run_gate(gh_world(None))
        self.assertEqual(code, 1, verdict)
        self.assertFalse(verdict["merge"])

    def test_veria_query_without_a_pull_request_exits_1(self):
        repo = {**RUNNING, "pullRequest": None}
        code, verdict = self.run_gate(gh_world(repo))
        self.assertEqual(code, 1, verdict)
        self.assertFalse(verdict["merge"])

    def test_veria_still_reviewing_the_head_exits_3(self):
        world = gh_world(RUNNING, [veria_comment(veria_line("In progress"))], [CI_PASSED, VERIA_NODE])
        code, verdict = self.run_gate(world)
        self.assertEqual(code, 3, verdict)
        self.assertEqual(len(self.veria_reasons(verdict)), 1, verdict["reasons"])

    def test_stuck_veria_check_with_a_done_head_line_exits_0(self):
        for argv in ((), ("--allow-pending-checks",)):
            with self.subTest(argv=argv):
                world = gh_world(RUNNING, [veria_comment(veria_line("1 new issue"))], [CI_PASSED, VERIA_NODE])
                code, verdict = self.run_gate(world, *argv)
                self.assertEqual(code, 0, verdict)

    def test_expired_grace_window_reads_the_clock_in_a_format_jq_parses(self):
        code, verdict = self.run_gate(gh_world(veria_repo(suite_at=VERIA_SUITE)))
        self.assertEqual(code, 0, verdict)

    def test_wait_loop_measures_the_grace_window_from_a_clock_read_before_the_veria_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            mark = Path(tmp) / "veria-read"
            date = Path(tmp) / "date"
            date.write_text(f'#!/bin/bash\nif [[ -e "{mark}" ]]; then echo 2026-11-04T12:02:00Z; else echo 2026-11-04T12:00:00Z; fi\n')
            date.chmod(0o755)
            env = {**os.environ, **self.env(gh_world(veria_repo(suite_at="2026-11-04T11:55:01Z"))), "FAKE_GH_VERIA_READ": str(mark)}
            env["PATH"] = f"{tmp}{os.pathsep}{env['PATH']}"
            result = subprocess.run([str(CHECK_PENDING_REVIEWS), "haacked/dotfiles", "7"], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["veria"]["state"], "pending")

    def fetch_calls(self, pr_view):
        """Run fetch() and return the gh calls it made, in order, and a lookup of the first call holding a fragment."""
        calls = []

        def recording_gh_json(*args):
            joined = " ".join(args)
            calls.append(joined)
            if args[:2] == ("pr", "view"):
                return pr_view
            if "veriaSuites" in joined:
                return {"data": {"repository": RUNNING}}
            return []

        with mock.patch.object(merge_gate, "gh_json", recording_gh_json):
            merge_gate.fetch(None)
        return calls, lambda fragment: next(index for index, call in enumerate(calls) if fragment in call)

    def test_veria_completion_is_read_before_the_reviews_and_review_comments(self):
        calls, position = self.fetch_calls({"url": "https://github.com/haacked/dotfiles/pull/7", "statusCheckRollup": []})
        completion = max(position("veriaSuites"), position("issues/7/comments"))
        feedback = min(position("pulls/7/reviews"), position("pulls/7/comments"), position("reviewThreads"))
        self.assertLess(completion, feedback, calls)

    def test_rest_reviews_are_read_before_both_graphql_review_lists(self):
        calls, position = self.fetch_calls({"url": "https://github.com/PostHog/posthog/pull/7", "baseRefName": "master", "statusCheckRollup": []})
        rest = position("pulls/7/reviews")
        self.assertLess(rest, position("lastEditedAt"), calls)
        self.assertLess(rest, position("onBehalfOf"), calls)

    def test_pending_reviews_jq_runs_once_per_gate_run(self):
        world = gh_world(RUNNING, [veria_comment(veria_line("In progress"))], [CI_PASSED, VERIA_NODE])
        real_run = subprocess.run
        jq_runs = []

        def recording_run(argv, *args, **kwargs):
            if str(merge_gate.PENDING_REVIEWS_JQ) in [str(arg) for arg in argv]:
                jq_runs.append(argv)
            return real_run(argv, *args, **kwargs)

        with mock.patch.object(merge_gate.subprocess, "run", recording_run):
            self.run_gate(world)

        self.assertEqual(len(jq_runs), 1)


# Each case is (veria repository, Veria comments, the Veria state both paths must reach). The comment bodies hold the characters
# JSON escapes and the line endings a body can carry, because the wait loop reads the body
# through jq and the gate reads it through Python before both hand it to pending-reviews.jq.
ESCAPED_BODY = "### PR overview\n\n" + 'He said "don\'t merge" and pasted C:\\temp\\new\tfile \N{ROCKET}' + "\n\n### Reviews\n\n" + veria_line("In progress", OLD) + "\n" + veria_line("1 new issue") + "\n"
PARITY_CASES = {
    "head line in progress": (RUNNING, [veria_comment(veria_line("In progress"))], "pending"),
    "head line done while the run is in progress": (RUNNING, [veria_comment(veria_line("2 new issues, 1 fixed"))], "done"),
    "run without a comment": (RUNNING, [], "pending"),
    "completed run without a comment": (COMPLETED_RUN, [], "pending"),
    "completed run beside an in-progress head line": (COMPLETED_RUN, [veria_comment(veria_line("In progress"))], "pending"),
    "done head line inside a fenced example": (RUNNING, [veria_comment(body=fenced_example())], "pending"),
    "run without a start time or a comment": (veria_repo(runs=[veria_run(started=None)]), [], "pending"),
    "only an older commit's line is done": (RUNNING, [veria_comment(veria_line("1 new issue", OLD))], "pending"),
    "short sha matches but the full sha differs": (RUNNING, [veria_comment(veria_line("No new issues", SAME_SHORT_SHA))], "pending"),
    "done line pasted by a person": (RUNNING, [veria_comment(veria_line("In progress"), updated=VERIA_STARTED), veria_comment(veria_line("1 new issue"), login="haacked", kind="User")], "pending"),
    "newer comment in progress beside an older done one": (RUNNING, [veria_comment(veria_line("In progress")), veria_comment(veria_line("1 new issue"), updated=VERIA_STARTED)], "pending"),
    "first-state comment": (RUNNING, [veria_comment(body=f"### Reviews\n\n{veria_line('No new issues')}\n")], "done"),
    "unknown status word": (RUNNING, [veria_comment(veria_line("Skipped"))], "done"),
    "escaped characters in the body": (RUNNING, [veria_comment(body=ESCAPED_BODY)], "done"),
    "CRLF line endings": (RUNNING, [veria_comment(body=veria_body(veria_line("In progress")).replace("\n", "\r\n"))], "pending"),
    "grace window expired": (veria_repo(suite_at=VERIA_SUITE), [], "not_started"),
    "ready event long before a head with no suite": (veria_repo(veria_suite=False, ready_at=REQUESTED), [], "pending"),
    "in-progress line without a run after the grace window": (veria_repo(suite_at=VERIA_SUITE), [veria_comment(veria_line("In progress"))], "pending"),
    "run from before the PR opened": (veria_repo(runs=[veria_run()], created_at=VERIA_COMMENTED), [], "pending"),
    "done line older than a run": (veria_repo(runs=[veria_run(started=VERIA_COMMENTED)]), [veria_comment(veria_line("No new issues"), updated=VERIA_STARTED)], "done"),
    "head commit bullet outside the reviews section": (RUNNING, [veria_comment(body=f"### PR overview\n\n- [Latest commit](https://github.com/PostHog/posthog/pull/7/commits/{HEAD}) updates the default value\n\n### Reviews\n")], "pending"),
    "prose link to the head commit": (RUNNING, [veria_comment(f"See [the latest commit](https://github.com/PostHog/posthog/pull/7/commits/{HEAD}).", veria_line("1 new issue", OLD))], "pending"),
    "no suite and no ready event": (veria_repo(veria_suite=False), [], "pending"),
    "query head differs from the PR head": (veria_repo(oid=OLD, runs=[veria_run()]), [veria_comment(veria_line("1 new issue"))], "pending"),
    "repo without Veria": (NO_VERIA, [], "not_applicable"),
    "history of bot PRs only": (veria_repo(history=(0, 0), veria_suite=False), [], "not_applicable"),
    "draft": (veria_repo(draft=True, veria_suite=False), [], "not_applicable"),
    "fork": (veria_repo(fork=True, veria_suite=False), [], "not_applicable"),
    "bot author": (veria_repo(author="Bot", runs=[veria_run(started=None)]), [], "not_applicable"),
}


class WaitLoopAndGateParityTest(FakeGhTest):
    """check-pending-reviews.sh and merge-gate.py must reach the same Veria verdict from the same GitHub state."""

    def test_wait_loop_and_gate_agree_on_the_veria_verdict(self):
        for name, (repo, comments, expected) in PARITY_CASES.items():
            with self.subTest(case=name):
                world = gh_world(repo, comments, [CI_PASSED, VERIA_NODE])
                wait_loop = self.wait_loop_veria(world)
                self.assertEqual(self.gate_veria(world), wait_loop)
                self.assertEqual(wait_loop["state"], expected)

    def test_gate_refuses_exactly_when_the_wait_loop_reports_veria_pending(self):
        for name, (repo, comments, _) in PARITY_CASES.items():
            with self.subTest(case=name):
                world = gh_world(repo, comments, [CI_PASSED, VERIA_NODE])
                pending = self.wait_loop_veria(world)["state"] == "pending"
                _, verdict = self.run_gate(world)
                refused = any(VERIA_REASON in r for r in verdict.get("reasons", []))
                self.assertEqual(refused, pending, verdict)

    def test_parity_cases_cover_every_veria_state(self):
        states = {expected for _, _, expected in PARITY_CASES.values()}
        self.assertEqual(states, {"pending", "done", "not_started", "not_applicable"})


if __name__ == "__main__":
    unittest.main()
