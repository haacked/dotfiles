import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import subprocess

import pytest


SCRIPT = Path(__file__).resolve().parents[1] / "bin" / "check-unverified-claims.py"
LOADER = importlib.machinery.SourceFileLoader("check_unverified_claims", str(SCRIPT))
SPEC = importlib.util.spec_from_loader("check_unverified_claims", LOADER)
hook = importlib.util.module_from_spec(SPEC)
LOADER.exec_module(hook)

CLAIM = "I haven't traced what would go wrong for an alert without the cohort check"


def run_hook(stdin, entrypoint="cli"):
    env = {**os.environ, "CLAUDE_CODE_ENTRYPOINT": entrypoint}
    return subprocess.run([str(SCRIPT)], input=stdin, capture_output=True, text=True, timeout=10, check=False, env=env)


@pytest.mark.parametrize(
    "message",
    [
        CLAIM,
        "I haven\u2019t traced the alert path.",
        "I **haven't** checked the cache.",
        "I've not checked the cache.",
        "I didn't run the tests.",
        "I did not verify the migration on EU.",
        "I have not yet checked the cache.",
        "I haven't personally verified it.",
        "We haven't actually confirmed the count.",
        "I haven't been able to reproduce it.",
        "I'd need to check how the worker reads it.",
        "It would help to know how many rows match.",
        "The fix is still unverified.",
        "```\nfoo\n```\nI haven't checked the cache.\n```\nbar\n```",
        "```\nI haven't checked the cache.",
    ],
)
def test_finds_a_claim_of_an_unchecked_fact(message):
    assert hook.find_claim(message) is not None


@pytest.mark.parametrize(
    "message",
    [
        "I checked the cache and it holds 40 keys.",
        "I didn't change the tests.",
        "I haven't changed anything outside ai/bin.",
        "They didn't run the migration.",
        "The save writes the list without checking the current row.",
        "I did not run into any problems.",
        "I didn't read that as a request.",
        "I didn't look away.",
        "Here is the rule: `I haven't checked` sets the hook off.",
        "Here is the rule: ``I haven't checked`` sets the hook off.",
        "```\nI haven't checked\n```",
        "~~~text\nI haven't checked\n~~~",
        "- Example:\n\n  ```\n  I haven't checked\n  ```",
        "- ```\n  I haven't checked\n  ```",
        "> I haven't traced what would go wrong\n\nI traced it: the alert fails closed.",
        "- > I haven't checked",
    ],
)
def test_ignores_text_that_is_not_a_claim_of_an_unchecked_fact(message):
    assert hook.find_claim(message) is None


def test_blocks_the_stop_with_the_claim_in_the_reason():
    result = run_hook(json.dumps({"stop_hook_active": False, "last_assistant_message": CLAIM}))
    assert result.returncode == 0, result.stderr
    output = json.loads(result.stdout)
    assert output["decision"] == "block"
    assert output["reason"] == f'You wrote "I haven\'t traced". {hook.REASON}'


def test_lets_claude_stop_when_a_stop_hook_already_sent_it_back():
    result = run_hook(json.dumps({"stop_hook_active": True, "last_assistant_message": CLAIM}))
    assert (result.returncode, result.stdout, result.stderr) == (0, "", "")


def test_does_nothing_in_a_headless_run():
    result = run_hook(json.dumps({"last_assistant_message": CLAIM}), entrypoint="sdk-cli")
    assert (result.returncode, result.stdout, result.stderr) == (0, "", "")


@pytest.mark.parametrize("stdin", ["", "not json", "[]", "{}", '{"last_assistant_message": null}'])
def test_exits_quietly_on_input_without_a_reply(stdin):
    result = run_hook(stdin)
    assert (result.returncode, result.stdout, result.stderr) == (0, "", "")
