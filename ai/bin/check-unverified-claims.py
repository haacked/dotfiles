#!/usr/bin/env python3
"""Claude Code Stop hook that sends Claude back to check what it said it did not check.

When Claude's final reply says it has not checked, traced, verified, or tested something, the hook blocks the stop. Its reason tells Claude to run the check, or to say in one sentence why it cannot.

The hook blocks only once per stop. When Claude stops again after a block, Claude Code sets `stop_hook_active`, and the hook then lets it stop.

Code spans, fenced code, and `>` quotes do not count, so Claude can quote a phrase without setting the hook off.

The hook does nothing in a headless `claude -p` run. A block there replaces the reply that the calling script reads.
"""

from __future__ import annotations

import json
import os
import re
import sys


REASON = (
    "If your tools can check it now (read the code, run the command or test, query the data), do that and report what you found. "
    "If they cannot, because the check needs the user, needs access you do not have, or has side effects, "
    "say why in one sentence and stop. Do not claim a check you did not run."
)

DENIAL = r"\b(?:I|we)(?:\s+(?:have|had|did)(?:n't|\s+not)|'ve\s+not)"
FILLER = r"(?:(?:yet|actually|fully|really|explicitly|independently|personally|been\s+able\s+to|get\s+to|had\s+time\s+to|have\s+time\s+to)\s+){0,2}"
VERB = (
    r"(?:check(?:ed)?|verify|verified|traced?|confirm(?:ed)?|test(?:ed)?|inspect(?:ed)?|investigated?|measured?|reproduced?|validated?"
    r"|(?:run|ran)(?!\s+(?:into|out|across)\b)"
    r"|look(?:ed)?(?!\s+away\b)"
    r"|read(?!\s+(?:\w+\s+){1,3}as\b))"
)

PATTERNS = [
    re.compile(rf"{DENIAL}\s+{FILLER}{VERB}\b", re.IGNORECASE),
    re.compile(r"\bI(?:'d|\s+would)\s+need\s+to\s+(?:check|verify|trace|confirm|test|look)\b", re.IGNORECASE),
    re.compile(r"\bwould\s+help\s+to\s+know\b", re.IGNORECASE),
    re.compile(r"\b(?:is|are|remains?)\s+(?:still\s+)?unverified\b", re.IGNORECASE),
]

LIST_MARKERS = r"[ \t]*(?:(?:[-*+]|\d+[.)])[ \t]+)*"
FENCE = re.compile(rf"^{LIST_MARKERS}(`{{3,}}|~{{3,}}).*?^[ \t]*\1[`~]*[ \t]*$", re.MULTILINE | re.DOTALL)
QUOTE_LINE = re.compile(rf"^{LIST_MARKERS}>.*$", re.MULTILINE)
CODE_SPAN = re.compile(r"(?<!`)(`+)(?!`).+?(?<!`)\1(?!`)")


def prose(text: str) -> str:
    text = FENCE.sub("", text)
    text = QUOTE_LINE.sub("", text)
    text = CODE_SPAN.sub("", text)
    return text.replace("*", "").replace("\u2019", "'")


def find_claim(text: str) -> str | None:
    cleaned = prose(text)
    for pattern in PATTERNS:
        match = pattern.search(cleaned)
        if match:
            return match.group(0)
    return None


def main() -> int:
    if os.environ.get("CLAUDE_CODE_ENTRYPOINT", "").startswith("sdk"):
        return 0
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    if not isinstance(payload, dict) or payload.get("stop_hook_active"):
        return 0
    reply = payload.get("last_assistant_message")
    if not isinstance(reply, str):
        return 0

    claim = find_claim(reply)
    if claim:
        print(json.dumps({"decision": "block", "reason": f'You wrote "{claim}". {REASON}'}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
