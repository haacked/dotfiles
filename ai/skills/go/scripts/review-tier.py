#!/usr/bin/env python3
"""Decide whether go's fix-commit review, Final simplify, or Test plan runs over a commit range, and how deep go's reviews go.

For the test-plan purpose, `full` means the change warrants a manual test plan.
The review-depth purpose never skips. It returns `deep` or `standard`, and each reviewer maps that to its own setting.
"""

import argparse
import fnmatch
import json
import os
from pathlib import Path
import re
import subprocess
import sys


FIX_REVIEW_MAX_LINES = 100
REVIEW_DEPTH_MAX_CODE_LINES = 300
FINAL_SIMPLIFY_MAX_LINES = 20
TEST_PLAN_MIN_CODE_LINES = 20
TEST_PLAN_MIN_COMPONENTS = 3

PROMPT_NAMES = {
    "skill.md",
    "agents.md",
    "claude.md",
    "gemini.md",
    "copilot-instructions.md",
    ".cursorrules",
}
PROMPT_SEGMENTS = {
    "skills",
    "agents",
    "commands",
    "prompts",
    "handlers",
    "contexts",
    "rules",
    "evals",
    ".claude",
    ".cursor",
}
TEST_SEGMENTS = {"test", "tests", "__tests__", "spec", "testdata"}
TEST_NAME = re.compile(
    r"test_.*\.py|test-.*\.(sh|bash)|conftest\.py|.*_test\.go|.*_spec\.rb|.*\.(test|spec)\.(js|jsx|ts|tsx|mjs|cjs)"
)
DOCS_EXTENSIONS = (".md", ".mdx", ".rst", ".adoc")
DOCS_PREFIXES = ("README", "CHANGELOG", "LICENSE")

API_SEGMENTS = {"api", "openapi", "serializers", "sdk"}
WIRE_EXTENSIONS = (".proto", ".avsc", ".capnp", ".thrift", ".fbs")
AUTH_WORDS = (
    "auth",
    "permission",
    "access_control",
    "access-control",
    "rbac",
    "csrf",
    "cors",
    "secret",
    "credential",
    "crypt",
    "password",
    "security",
    "saml",
    "sso",
)
INFRA_SEGMENTS = {
    "charts",
    "helm",
    "terraform",
    "k8s",
    "kubernetes",
    "argocd",
    ".github",
    "deploy",
    "infra",
}
DEPENDENCY_NAMES = {
    "package.json",
    "package-lock.json",
    "pnpm-lock.yaml",
    "yarn.lock",
    "pyproject.toml",
    "poetry.lock",
    "uv.lock",
    "pipfile",
    "pipfile.lock",
    "cargo.toml",
    "cargo.lock",
    "go.mod",
    "go.sum",
    "gemfile",
    "gemfile.lock",
}
DATA_DELETION = re.compile(
    r"\bDELETE\s+FROM\b|\bDROP\s+(TABLE|COLUMN|DATABASE|INDEX)\b|\bTRUNCATE\s+TABLE\b|\bALTER\s+TABLE\b|\brm\s+-rf\b",
    re.IGNORECASE,
)
STATUS_REASONS = {
    "R": "uncertain-rename",
    "C": "uncertain-copy",
    "D": "uncertain-deleted-file",
    "T": "uncertain-type-change",
}
UI_EXTENSIONS = (".tsx", ".jsx", ".vue", ".svelte", ".css", ".scss", ".less", ".html")
COMPONENT_CONTAINERS = {
    "products",
    "common",
    "services",
    "rust",
    "ee",
    "packages",
    "apps",
    "libs",
    "tools",
    "plugins",
}
SNAPSHOT_EXTENSIONS = (".ambr", ".snap")
REVIEW_DEPTH_LINE = re.compile(
    r"^[ \t]*(?:(?:[-*+]|\d+[.)])[ \t]+|\|[ \t]*)?\*\*Review depth:?\*\*[ \t:*`|]*([^\s`*|,.;:]*)",
    re.IGNORECASE | re.MULTILINE,
)
FENCE_LINE = re.compile(r"[ \t]*(?:(?:[-*+]|\d+[.)])[ \t]+)?(`{3,}|~{3,})(.*)")
PATHSPEC_BATCH_BYTES = 64_000
SUBMODULE_MODE = "160000"
SYMLINK_MODE = "120000"


def git(*args):
    # surrogateescape lets a path that is not valid UTF-8 go back to git as the same bytes.
    return subprocess.run(
        ["git", *args], check=True, capture_output=True
    ).stdout.decode(errors="surrogateescape")


def git_diff(*args, top=None):
    # A user's external diff driver or textconv filter would change the output this script parses.
    # Literal pathspecs keep a path that holds glob characters from matching other files.
    # Diff paths are relative to the repository root, so a diff that takes paths runs from there.
    # --no-relative keeps diff.relative from printing paths relative to the current directory.
    location = ["-C", top] if top else []
    return git(
        *location, "--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--no-relative", *args
    )


def path_batches(paths):
    """Split paths into groups whose command line stays far below the system's limit."""
    batch, size = [], 0
    for path in paths:
        if batch and size + len(os.fsencode(path)) > PATHSPEC_BATCH_BYTES:
            yield batch
            batch, size = [], 0
        batch.append(path)
        size += len(os.fsencode(path)) + 1
    if batch:
        yield batch


def split_path(path):
    parts = path.split("/")
    return parts[:-1], parts[-1]


def file_class(path):
    # A file counts as docs or tests only when its name says so.
    # Any file the rules do not recognize counts as code, so the review runs.
    segments, name = split_path(path)
    lowered = {segment.lower() for segment in segments}
    lower_name = name.lower()
    if lower_name in PROMPT_NAMES:
        return "code"
    if lowered & TEST_SEGMENTS or TEST_NAME.fullmatch(name):
        return "test"
    if lowered & PROMPT_SEGMENTS:
        return "code"
    suffix = lower_name.rpartition(".")[2] if "." in lower_name else ""
    if lower_name.endswith(DOCS_EXTENSIONS) or (
        name.startswith(DOCS_PREFIXES) and suffix in {"", "txt"}
    ):
        return "docs"
    return "code"


def path_risks(path):
    segments, name = split_path(path)
    lowered = {segment.lower() for segment in segments}
    lower_name = name.lower()
    lower_path = path.lower()
    risks = []
    if (
        any("migration" in segment for segment in lowered)
        or "alembic" in lowered
        or lower_name.endswith(".sql")
    ):
        risks.append("risky-migration")
    if lowered & API_SEGMENTS or lower_name.endswith(".graphql"):
        risks.append("risky-api")
    if lower_name.endswith(WIRE_EXTENSIONS):
        risks.append("risky-wire-format")
    if any(word in lower_path for word in AUTH_WORDS):
        risks.append("risky-auth")
    if (
        lowered & INFRA_SEGMENTS
        or lower_name.endswith((".tf", ".tfvars"))
        or lower_name.startswith(("dockerfile", "docker-compose"))
        or (lower_name.startswith("values") and lower_name.endswith((".yaml", ".yml")))
    ):
        risks.append("risky-infra")
    if lower_name in DEPENDENCY_NAMES or fnmatch.fnmatch(
        lower_name, "requirements*.txt"
    ):
        risks.append("risky-dependency")
    return [f"{risk}: {path}" for risk in risks]


def raw_entries(base, head):
    fields = git_diff("--raw", "-z", "-M", "-C", base, head).split("\0")
    entries = []
    index = 0
    while index < len(fields) and fields[index]:
        old_mode, new_mode, _, _, status = fields[index][1:].split(" ")
        paths = 2 if status[0] in "RC" else 1
        entries.append(
            {
                "old_mode": old_mode,
                "new_mode": new_mode,
                "status": status[0],
                "path": fields[index + paths],
            }
        )
        index += 1 + paths
    return entries


def line_counts(base, head):
    fields = git_diff("--numstat", "-z", "-M", "-C", base, head).split("\0")
    counts = {}
    index = 0
    while index < len(fields) and fields[index]:
        added, removed, path = fields[index].split("\t", 2)
        if path:
            index += 1
        else:
            path = fields[index + 2]
            index += 3
        counts[path] = (
            None if added == "-" else (int(added), int(removed))
        )
    return counts


def added_lines(base, head, paths=None):
    """Yield each added line, from every file or only from `paths`."""
    args = ["--unified=0", "--no-color", base, head]
    if paths is None:
        diffs = [git_diff(*args)]
    else:
        top = git("rev-parse", "--show-toplevel").removesuffix("\n")
        diffs = (git_diff(*args, "--", *batch, top=top) for batch in path_batches(paths))
    for diff in diffs:
        in_hunk = False
        # str.splitlines also splits on \r, \f, and other separators inside a line, which would hide added text.
        for line in diff.split("\n"):
            if line.startswith("diff --git "):
                in_hunk = False
            elif line.startswith("@@"):
                in_hunk = True
            elif in_hunk and line.startswith("+"):
                yield line[1:]


def uncertain_reasons(entry, counts):
    path = entry["path"]
    modes = {entry["old_mode"], entry["new_mode"]}
    reasons = [STATUS_REASONS[entry["status"]]] if entry["status"] in STATUS_REASONS else []
    if entry["status"] == "M" and entry["old_mode"] != entry["new_mode"]:
        reasons.append("uncertain-mode-change")
    if SUBMODULE_MODE in modes:
        reasons.append("uncertain-submodule")
    if SYMLINK_MODE in modes:
        reasons.append("uncertain-symlink")
    if counts.get(path, (0, 0)) is None:
        reasons.append("uncertain-binary")
    return [f"{reason}: {path}" for reason in reasons]


def is_snapshot(path):
    segments, name = split_path(path)
    return "__snapshots__" in segments or name.lower().endswith(SNAPSHOT_EXTENSIONS)


def component_key(path):
    segments = path.split("/")
    if len(segments) == 1:
        return "(root)"
    if segments[0] in COMPONENT_CONTAINERS and len(segments) >= 3:
        return "/".join(segments[:2])
    return segments[0]


def test_plan_signals(path):
    segments, name = split_path(path)
    lowered = [segment.lower() for segment in segments]
    lower_name = name.lower()
    signals = []
    if ".stories." not in lower_name and (
        "frontend" in lowered or lower_name.endswith(UI_EXTENSIONS)
    ):
        signals.append(f"ui-file: {path}")
    if any("hogql" in segment for segment in lowered):
        signals.append(f"hogql-file: {path}")
    return signals


def test_plan_tier(entries, counts):
    code_lines = 0
    test_lines = 0
    file_signals = []
    components = set()
    for entry in entries:
        path = entry["path"]
        # A snapshot file holds generated output.
        # It adds no code lines, no test lines, no signal, and no component.
        if is_snapshot(path):
            continue
        count = counts.get(path) or (0, 0)
        kind = file_class(path)
        if kind == "test":
            test_lines += count[0]
        if kind != "code":
            continue
        code_lines += sum(count)
        file_signals += test_plan_signals(path)
        components.add(component_key(path))

    if code_lines <= TEST_PLAN_MIN_CODE_LINES:
        return "skip", [f"trivial: {code_lines} code lines, at most {TEST_PLAN_MIN_CODE_LINES}"]
    if len(components) < TEST_PLAN_MIN_COMPONENTS:
        if not file_signals:
            return "skip", ["no-signal: no UI, HogQL, or cross-component change"]
        return "full", file_signals
    cross = f"cross-component: {len(components)} components ({', '.join(sorted(components))})"
    # Unit tests do not show what a page or a HogQL query does.
    # Only a change with no UI or HogQL file can count as covered by its tests.
    if not file_signals and test_lines >= code_lines:
        return "skip", [f"covered-by-tests: {test_lines} test lines for {code_lines} code lines", cross]
    return "full", file_signals + [cross]


def without_fenced_blocks(text):
    """Drop fenced code blocks, so an example in the plan is not read as its Review depth line.

    A block closes at a fence of the same character that is at least as long as the one that opened it.
    A block that never closes is kept, so a stray fence cannot hide a Review depth line after it.
    """
    kept = []
    opener = None
    start = 0
    for line in text.split("\n"):
        fence = FENCE_LINE.fullmatch(line)
        if opener is None:
            if fence and not (fence.group(1)[0] == "`" and "`" in fence.group(2)):
                opener = fence.group(1)
                start = len(kept)
        elif (
            fence
            and fence.group(1)[0] == opener[0]
            and len(fence.group(1)) >= len(opener)
            and not fence.group(2).strip()
        ):
            opener = None
            del kept[start:]
            continue
        kept.append(line)
    return "\n".join(kept)


def plan_reasons(plan):
    """Return the reasons the plan's Review depth line adds to review-depth.

    `plan` is go's state-file entry: a plan path, or `brief`.
    A brief, a plan with no Review depth line, and `standard` values add nothing.
    Any Review depth line with another value raises the depth. A plan that cannot be read also raises it.
    """
    if plan is None or plan == "brief":
        return []
    try:
        # A plan that is not UTF-8 counts as unreadable, because decoding it with replacements could hide its Review depth line.
        text = Path(plan).expanduser().read_bytes().decode("utf-8-sig")
    except (OSError, RuntimeError, UnicodeDecodeError):
        return [f"uncertain-plan-unreadable: {plan or '(empty)'}"]
    for match in REVIEW_DEPTH_LINE.finditer(without_fenced_blocks(text)):
        value = match.group(1).lower()
        if value != "standard":
            return [f"plan-depth: {value or '(empty)'}"]
    return []


def review_depth_tier(entries, counts, deletions, plan):
    reasons = []
    code_lines = 0
    for entry in entries:
        path = entry["path"]
        reasons += path_risks(path)
        reasons += uncertain_reasons(entry, counts)
        if file_class(path) == "code" and not is_snapshot(path):
            code_lines += sum(counts.get(path) or (0, 0))
    if deletions:
        reasons.append("risky-data-deletion")
    if code_lines > REVIEW_DEPTH_MAX_CODE_LINES:
        reasons.append(
            f"too-large: {code_lines} code lines, over {REVIEW_DEPTH_MAX_CODE_LINES}"
        )
    reasons += plan_reasons(plan)
    return ("deep" if reasons else "standard"), reasons


def decide(purpose, base, head, plan=None):
    result = {"purpose": purpose, "base": base, "head": head}
    try:
        entries = raw_entries(base, head)
        counts = line_counts(base, head)
        if purpose == "fix-review":
            added = added_lines(base, head)
        elif purpose == "review-depth":
            # Only code files count, because test scripts often add `rm -rf` to clean up a temp directory.
            code = [entry["path"] for entry in entries if file_class(entry["path"]) == "code"]
            added = added_lines(base, head, code)
        else:
            added = ()
        deletions = any(DATA_DELETION.search(line) for line in added)
    except (subprocess.CalledProcessError, ValueError, IndexError, OSError) as error:
        message = getattr(error, "stderr", None) or str(error).encode()
        first_line = message.decode(errors="replace").strip().partition("\n")[0]
        return result | {
            "tier": "deep" if purpose == "review-depth" else "full",
            "reasons": [f"uncertain-diff-failed: {first_line}"],
            "stats": {"lines": 0, "files": 0},
        }
    lines = sum(sum(count) for count in counts.values() if count)
    result["stats"] = {"lines": lines, "files": len(entries)}
    if purpose == "test-plan":
        tier, reasons = test_plan_tier(entries, counts)
        return result | {"tier": tier, "reasons": reasons}
    if purpose == "review-depth":
        tier, reasons = review_depth_tier(entries, counts, deletions, plan)
        return result | {"tier": tier, "reasons": reasons}

    uncertain = []
    risky = []
    shape = []
    classes = set()
    for entry in entries:
        path = entry["path"]
        uncertain += uncertain_reasons(entry, counts)
        if purpose == "fix-review":
            risky += path_risks(path)
        kind = file_class(path)
        classes.add(kind)
        if kind == "code":
            shape.append(f"code-file: {path}")
        count = counts.get(path)
        if kind == "test" and count and count[1] > count[0]:
            shape.append(f"test-lines-removed: {path}")
    if deletions:
        risky.append("risky-data-deletion")

    if purpose == "fix-review":
        reasons = risky + uncertain + shape
        limit = FIX_REVIEW_MAX_LINES
    else:
        reasons = uncertain
        # A docs-only change skips Final simplify at any size.
        limit = None if classes == {"docs"} else FINAL_SIMPLIFY_MAX_LINES
    if limit is not None and lines > limit:
        reasons.append(f"too-large: {lines} lines, over {limit}")
    return result | {"tier": "full" if reasons else "skip", "reasons": reasons}


def plan_entry(state):
    """Return the `plan:` value of go's state file, or None when the file has no `plan:` line.

    A state file that cannot be read returns an empty value, which plan_reasons treats as an unreadable plan.
    """
    try:
        text = Path(state).read_text(errors="replace")
    except OSError:
        return ""
    match = re.search(r"^plan: (.*)$", text, re.MULTILINE)
    return match.group(1).strip() if match else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--purpose",
        choices=["fix-review", "final-simplify", "test-plan", "review-depth"],
        required=True,
    )
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    source = parser.add_mutually_exclusive_group()
    source.add_argument(
        "--plan",
        help="review-depth only: go's state-file plan entry, a plan path or `brief`",
    )
    source.add_argument(
        "--state",
        help="review-depth only: go's state file, whose `plan:` line names the plan",
    )
    args = parser.parse_args()
    if (args.plan is not None or args.state is not None) and args.purpose != "review-depth":
        parser.error("--plan and --state apply only to --purpose review-depth")
    plan = plan_entry(args.state) if args.state is not None else args.plan
    print(json.dumps(decide(args.purpose, args.base, args.head, plan)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
