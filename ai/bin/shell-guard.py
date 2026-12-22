#!/usr/bin/env python3
"""Claude Code PreToolUse hook for Bash that refuses a short list of risky commands.

It refuses:
- a download that a shell or interpreter runs as its program, such as `curl … | sh`;
- decoded text that runs as code, such as `base64 -d … | bash`;
- gh commands that print the token, sign in, install an extension, change account keys, delete a repository, or make code public;
- a git commit or push that skips the repository's hooks;
- a force-push with `--force`, `-f` or a `+` refspec, even beside `--force-with-lease`, because git then skips the lease check;
- a git command that discards uncommitted work across the whole tree, such as `git reset --hard`, `git checkout .` or `git clean -fd`, and `git stash clear`;
- `pkill -f`, and `pgrep -f` that feeds `kill`, when the pattern matches the agent's own shell.

Each refusal says what to do instead.

The hook reads the command with a small shell tokenizer, not a full shell parser. It catches a model that runs an injected instruction as written. It does not stop a person who writes a command to get past it, for example through a variable, an alias, or a script file.

A `: __review-commit__` no-op command lets a `git commit` in the same command line skip hooks. The address-pr-reviews skill uses it for a temporary commit that only a reviewer reads. It exempts no other rule.

A command that discards changes only in the paths it names, such as `git checkout -- app.py`, passes. Auto mode's classifier judges it. Paths that come from `$(…)`, `xargs`, `find -exec` or a pathspec file do not count as named.

The rules follow the guards in PostHog/hedge (MIT), rewritten here.
"""

from __future__ import annotations

import json
import os
import re
import sys


SUB = "\x00"
MAX_DEPTH = 4
REVIEW_COMMIT_MARKER = "__review-commit__"

DOWNLOAD, DECODE, TOKEN, EXTENSION, KEYS, PUBLISH, HOOKS, FORCE, DISCARD, KILL = (
    "download", "decode", "token", "extension", "keys", "publish", "hooks", "force", "discard", "kill"
)

REASONS = {
    DOWNLOAD: "This command runs code downloaded from the network as a program. "
    "Download the file into a new, empty directory as its own step, read it, and run it by path only if it does what you expect "
    "and the user asked for this tool. If you are not sure, stop and ask the user.",
    DECODE: "This command decodes encoded text and runs it as code, so nobody can read what ran. "
    "Write the script to a named file, read it, and run it by path. "
    "Decoding data that you do not run, such as `base64 -d > image.png`, is fine.",
    TOKEN: "This command prints the GitHub token or changes how gh signs in to GitHub. "
    "If it is needed, stop and ask the user to run it.",
    EXTENSION: "This command installs or upgrades a gh extension, which is code from a GitHub repository that runs with the GitHub token. "
    "If it is needed, stop and ask the user to run it.",
    KEYS: "This command changes the SSH or GPG keys on the GitHub account. If it is needed, stop and ask the user to run it.",
    PUBLISH: "This command deletes a GitHub repository or makes a repository or gist public. "
    "If it is needed, stop and ask the user to run it.",
    HOOKS: "This command skips the repository's git hooks. "
    "Run it without `--no-verify`, `-n`, or a `core.hooksPath` override. If a hook fails, fix what it reports.",
    FORCE: "This command force-pushes without a lease check. "
    "`--force`, `-f` and a `+` refspec overwrite the remote branch even when it has commits nobody here has seen, "
    "and they turn off `--force-with-lease` when both are given. "
    "Use `git push --force-with-lease` alone, best with an expected value: `--force-with-lease=refs/heads/<branch>:<sha>`.",
    DISCARD: "This command can discard uncommitted work across the whole tree, and git cannot bring that work back. "
    "To move the branch, use `git reset --keep <commit>` or `git switch <branch>`, which stop when they would overwrite an uncommitted change in a file. "
    "To set changes aside, use `git stash push -u -m '<unique tag>'`. "
    "To undo your own edits, name each file: `git restore --staged --worktree <file>`. "
    "To delete untracked files, list them with `git clean -nd`, then name the paths. "
    "If the user wants everything discarded, ask the user to run the command.",
    KILL: "This command matches processes by their full command line. The pattern also matches the agent's own shell, "
    "which holds this command's text, so it kills the tool call. "
    "Find the PID with `pgrep -a <name>` or `ps`, then run `kill <pid>`. "
    "A bracket pattern such as `pkill -f '[b]un dev'` cannot match itself.",
}

SHELLS = {"sh", "bash", "zsh", "dash", "ksh", "fish"}
INTERPRETER = re.compile(r"^(?:python[\d.]*|pypy[\d.]*|node|bun|deno|perl|ruby|php|pwsh)$")
INLINE_CODE_FLAGS = {"-c", "-e", "--eval", "-p", "--print"}
INLINE_FLAGS = INLINE_CODE_FLAGS | {"-m", "-r"}
INTERPRETER_VALUED = {"-W", "-X"}
SHELL_VALUED = {"-o", "+o", "-O", "+O", "--rcfile", "--init-file"}
# Each wrapper maps to its short options that take a value and the number of operands before the wrapped command.
WRAPPERS = {
    "sudo": ("ugCDhprtUT", 0),
    "env": ("uCSP", 0),
    "nice": ("n", 0),
    "timeout": ("sk", 1),
    "exec": ("a", 0),
    "command": ("", 0),
    "builtin": ("", 0),
    "nohup": ("", 0),
    "time": ("", 0),
}
KEYWORDS = {"if", "then", "else", "elif", "fi", "do", "done", "while", "until", "{", "}", "!"}
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*\+?=")

GIT_VALUED_GLOBALS = {"-c", "-C", "--config-env", "--git-dir", "--work-tree", "--namespace", "--super-prefix"}
# Matches a pathspec that covers a whole directory tree: `.`, `..`, `*`, `:/`, `:(top)`, or any exclusion such as `:!docs`.
# It also matches a path that contains a command substitution, because the guard cannot read what the substitution prints.
WHOLE_TREE = re.compile(rf"^(?::(?:/|\([^)]*\))?)?[./*]*$|^:(?:[!^]|\([^)]*exclude)|{SUB}")
PGREP_VALUED = "dgGPstuUF"
PGREP_VALUED_LONG = {
    "--delimiter", "--pgroup", "--group", "--parent", "--session", "--terminal", "--euid", "--uid",
    "--pidfile", "--signal", "--ns", "--nslist", "--cgroup", "--env",
}
SHELL_PREFIXES = ["", "bash -c ", "/bin/bash -c ", "sh -c ", "/bin/sh -c ", "zsh -c ", "/bin/zsh -c "]

REDIRECT = re.compile(r"\d*(<<<|<<-|<<|<>|<&|<|>>|>&|>\||>|&>>|&>)")


class ParseError(Exception):
    pass


class Word:
    def __init__(self):
        self.text = ""
        self.subs = []


class Command:
    """One simple command. `resolve` sets `head`, `name` and `args` once the scanner has read all of its words."""

    def __init__(self):
        self.words = []
        self.stdin = []
        self.heredocs = []

    def resolve(self):
        words = self.words
        while words:
            head = words[0].text
            wrapper = WRAPPERS.get(os.path.basename(head))
            if ASSIGNMENT.match(head) or head in KEYWORDS:
                words = words[1:]
            elif wrapper:
                valued, operands = wrapper
                words = words[1:]
                while words and (words[0].text.startswith("-") or ASSIGNMENT.match(words[0].text)):
                    words = words[2:] if takes_next(words[0].text, valued) else words[1:]
                words = words[operands:]
            else:
                break
        self.head = words[0] if words else None
        self.name = os.path.basename(words[0].text) if words else ""
        self.args = words[1:]


class Scanner:
    """Splits shell text into pipelines of commands and records each `$(…)`, backtick and `<(…)` body as a nested script."""

    def __init__(self, text: str):
        self.s = text
        self.i = 0
        self.pending_heredocs = []

    def peek(self, n: int = 1) -> str:
        return self.s[self.i:self.i + n]

    def script(self, end: str | None = None) -> list:
        pipelines, pipeline, command = [], [], Command()

        def end_command():
            nonlocal command
            if command.words or command.stdin or command.heredocs:
                command.resolve()
                pipeline.append(command)
            command = Command()

        def end_pipeline():
            nonlocal pipeline
            end_command()
            if pipeline:
                pipelines.append(pipeline)
            pipeline = []

        while True:
            while self.peek() in (" ", "\t") or self.peek(2) == "\\\n":
                self.i += 2 if self.peek() == "\\" else 1
            c = self.peek()
            if c == "":
                if end is not None:
                    raise ParseError("unclosed substitution")
                break
            if c == end:
                self.i += 1
                break
            if c == "\n":
                self.i += 1
                self.skip_heredoc_bodies()
                end_pipeline()
            elif self.peek(2) in ("&&", "||"):
                self.i += 2
                end_pipeline()
            elif self.peek(2) in ("<(", ">("):
                command.words.append(self.word())
            elif REDIRECT.match(self.s, self.i):
                self.redirect(command)
            elif c in (";", "&"):
                self.i += 1
                end_pipeline()
            elif c == "|":
                self.i += 2 if self.peek(2) == "|&" else 1
                end_command()
            elif c == "(":
                self.i += 1
                end_pipeline()
                pipelines.extend(self.script(")"))
            elif c == ")":
                self.i += 1
                end_pipeline()
            elif c == "#":
                while self.peek() not in ("", "\n"):
                    self.i += 1
            else:
                command.words.append(self.word())
        end_pipeline()
        return pipelines

    def redirect(self, command: Command):
        match = REDIRECT.match(self.s, self.i)
        op = match.group(1)
        self.i = match.end()
        while self.peek() in (" ", "\t"):
            self.i += 1
        target = self.word()
        if op in ("<<", "<<-"):
            self.pending_heredocs.append((target.text, op == "<<-", command))
        elif op in ("<", "<<<"):
            command.stdin.append(target)

    def skip_heredoc_bodies(self):
        for delimiter, strip_tabs, command in self.pending_heredocs:
            lines = []
            while True:
                if self.i >= len(self.s):
                    raise ParseError("unclosed heredoc")
                end = self.s.find("\n", self.i)
                end = len(self.s) if end == -1 else end
                line = self.s[self.i:end]
                self.i = min(end + 1, len(self.s))
                if (line.lstrip("\t") if strip_tabs else line) == delimiter:
                    break
                lines.append(line)
            command.heredocs.append("\n".join(lines))
        self.pending_heredocs = []

    def word(self) -> Word:
        word = Word()
        if self.peek(2) in ("<(", ">("):
            self.i += 2
            word.text = SUB
            word.subs.append(self.script(")"))
            return word
        text = []
        while True:
            c = self.peek()
            if c == "" or c in " \t\n;&|<>()":
                break
            if c == "\\":
                if self.peek(2) != "\\\n":
                    text.append(self.s[self.i + 1:self.i + 2])
                self.i += 2
            elif c == "'":
                end = self.s.find("'", self.i + 1)
                if end == -1:
                    raise ParseError("unclosed quote")
                text.append(self.s[self.i + 1:end])
                self.i = end + 1
            elif self.peek(2) == "$'":
                self.i += 2
                while self.peek() != "'":
                    if self.peek() == "":
                        raise ParseError("unclosed quote")
                    self.i += 2 if self.peek() == "\\" else 1
                self.i += 1
                text.append(SUB)
            elif c == '"':
                self.i += 1
                self.double_quoted(word, text)
            elif c in ("$", "`"):
                self.expansion(word, text)
            else:
                text.append(c)
                self.i += 1
        word.text = "".join(text)
        return word

    def double_quoted(self, word: Word, text: list):
        while True:
            c = self.peek()
            if c == "":
                raise ParseError("unclosed quote")
            if c == '"':
                self.i += 1
                return
            if c == "\\":
                following = self.s[self.i + 1:self.i + 2]
                text.append(following if following in '"\\$`' else c + following)
                self.i += 2
            elif c in ("$", "`"):
                self.expansion(word, text)
            else:
                text.append(c)
                self.i += 1

    def expansion(self, word: Word, text: list):
        if self.peek(3) == "$((":
            self.skip_balanced("((", "))")
            text.append(SUB)
        elif self.peek(2) == "$(":
            self.i += 2
            word.subs.append(self.script(")"))
            text.append(SUB)
        elif self.peek(2) == "${":
            self.skip_balanced("{", "}")
            text.append("${}")
        elif self.peek() == "`":
            end = self.i + 1
            while end < len(self.s) and self.s[end] != "`":
                end += 2 if self.s[end] == "\\" else 1
            if end >= len(self.s):
                raise ParseError("unclosed backtick")
            word.subs.append(Scanner(self.s[self.i + 1:end]).script())
            self.i = end + 1
            text.append(SUB)
        else:
            text.append("$")
            self.i += 1

    def skip_balanced(self, open_: str, close: str):
        self.i += 1
        depth = 0
        while True:
            if self.i >= len(self.s):
                raise ParseError("unclosed expansion")
            if self.s.startswith(open_, self.i):
                depth += 1
                self.i += len(open_)
            elif self.s.startswith(close, self.i):
                depth -= 1
                self.i += len(close)
                if depth == 0:
                    return
            else:
                self.i += 1


def parse(text: str) -> list:
    return Scanner(text).script()


def texts(args) -> list:
    return [arg.text for arg in args]


def in_cluster(arg: str, letter: str, valued: str = "") -> bool:
    """Reports whether a short-option cluster such as `-fu` turns on `letter` before an option that takes the rest as its value."""
    if not re.match(r"^-[A-Za-z0-9]+$", arg):
        return False
    for char in arg[1:]:
        if char == letter:
            return True
        if char in valued:
            return False
    return False


def takes_next(arg: str, valued: str) -> bool:
    """Reports whether a short-option cluster ends in an option whose value is the next argument."""
    if not re.match(r"^-[A-Za-z0-9]+$", arg):
        return False
    first = next((i for i, char in enumerate(arg[1:], start=1) if char in valued), None)
    return first == len(arg) - 1


def walk(script: list, depth: int = 0):
    """Yields every pipeline in the script, in its substitutions, and in the shell text that `eval`, `sh -c` or a shell reading a heredoc runs."""
    if depth > MAX_DEPTH:
        return
    for pipeline in script:
        yield pipeline
        for command in pipeline:
            for word in command.words + command.stdin:
                for sub in word.subs:
                    yield from walk(sub, depth + 1)
            for text in inline_scripts(command):
                try:
                    nested = parse(text)
                except ParseError:
                    continue
                yield from walk(nested, depth + 1)


def commands(script: list):
    return (command for pipeline in walk(script) for command in pipeline)


def producer(command: Command) -> str | None:
    words = texts(command.args)
    if command.name in ("curl", "wget"):
        return DOWNLOAD
    if command.name in ("base64", "base32", "basenc", "gbase64"):
        if "--decode" in words or any(in_cluster(w, "d") or in_cluster(w, "D") for w in words):
            return DECODE
    if command.name == "xxd" and any(w == "-revert" or in_cluster(w, "r", "cglos") for w in words):
        return DECODE
    if command.name == "openssl" and words[:1] in (["base64"], ["enc"]) and "-d" in words:
        return DECODE
    return None


def produces(script: list) -> set:
    """Collects what any command in the script produces, including the commands that `walk` reaches from it."""
    return {producer(command) for command in commands(script)} - {None}


def substitutions_produce(words) -> set:
    return set().union(*(produces(sub) for word in words for sub in word.subs))


def is_inline_flag(arg: str, flags: set) -> bool:
    return arg in flags or arg[:2] in flags


def split_options(command: Command):
    """Returns the arguments before the command's first operand, and that operand or None."""
    valued, cluster_valued = (SHELL_VALUED, "oO") if command.name in SHELLS else (INTERPRETER_VALUED, "")
    skip = False
    for index, arg in enumerate(command.args):
        if skip:
            skip = False
        elif arg.text in valued or takes_next(arg.text, cluster_valued):
            skip = True
        elif arg.text == "-" or not arg.text.startswith(("-", "+")):
            return command.args[:index], arg
    return command.args, None


def runs_inline_shell(options) -> bool:
    return any(in_cluster(option.text, "c", "oO") for option in options)


def reads_program_from_stdin(command: Command) -> bool:
    if command.name not in SHELLS and not INTERPRETER.match(command.name):
        return False
    options, first = split_options(command)
    if command.name in SHELLS:
        if any(in_cluster(option.text, "s", "oO") for option in options):
            return True
        if runs_inline_shell(options):
            return False
    elif any(is_inline_flag(option.text, INLINE_FLAGS) for option in options):
        return False
    return first is None or first.text == "-"


def program_words(command: Command) -> list:
    """Returns the arguments whose text the command runs as code."""
    name = command.name
    if name == "eval":
        return list(command.args)
    if name in ("source", "."):
        return command.args[:1]
    if name not in SHELLS and not INTERPRETER.match(name):
        return []
    options, first = split_options(command)
    if name in SHELLS:
        if runs_inline_shell(options):
            return [first] if first else []
    else:
        for option in options:
            if option.text in INLINE_CODE_FLAGS:
                return [first] if first else []
            if is_inline_flag(option.text, INLINE_CODE_FLAGS):
                return [option]
            if is_inline_flag(option.text, INLINE_FLAGS):
                return []
    return [] if reads_program_from_stdin(command) or first is None else [first]


def inline_scripts(command: Command) -> list:
    """Returns the shell text that `eval`, `sh -c` or a shell reading a heredoc runs."""
    if command.name == "eval":
        return texts(command.args)
    if command.name == "git":
        _, sub, words = git_subcommand(command.args)
        if sub == "submodule" and "foreach" in words:
            return [" ".join(w for w in words[words.index("foreach") + 1:] if w != "--recursive")]
    if command.name not in SHELLS:
        return []
    if reads_program_from_stdin(command):
        return command.heredocs
    return texts(program_words(command)) if runs_inline_shell(split_options(command)[0]) else []


def network_or_decoded_code(script: list) -> str | None:
    for pipeline in walk(script):
        upstream = set()
        for command in pipeline:
            kinds = substitutions_produce(program_words(command) + ([command.head] if command.head else []))
            if reads_program_from_stdin(command):
                kinds |= upstream | substitutions_produce(command.stdin)
            if kinds:
                return DOWNLOAD if DOWNLOAD in kinds else DECODE
            upstream |= produces([[command]])
    return None


def gh_exposure(args) -> str | None:
    words = texts(args)
    group, action = (words + ["", ""])[:2]
    if group == "auth":
        if action in ("token", "login", "refresh"):
            return TOKEN
        if action == "status" and any(w == "--show-token" or in_cluster(w, "t", "h") for w in words[2:]):
            return TOKEN
    if group in ("extension", "extensions", "ext") and action in ("install", "upgrade"):
        return EXTENSION
    if group in ("ssh-key", "gpg-key") and action in ("add", "delete"):
        return KEYS
    if group == "repo":
        if action == "delete":
            return PUBLISH
        if action == "create" and "--public" in words:
            return PUBLISH
        if action == "edit":
            for index, w in enumerate(words):
                value = w[len("--visibility="):] if w.startswith("--visibility=") else None
                if w == "--visibility" and index + 1 < len(words):
                    value = words[index + 1]
                if value is not None and value.lower() == "public":
                    return PUBLISH
    if group == "gist" and action == "create" and any(w == "--public" or in_cluster(w, "p", "df") for w in words[2:]):
        return PUBLISH
    return None


def git_subcommand(args):
    """Returns git's config overrides, its subcommand, and the subcommand's arguments."""
    configs, index = [], 0
    while index < len(args):
        arg = args[index].text
        if arg in GIT_VALUED_GLOBALS:
            if arg in ("-c", "--config-env") and index + 1 < len(args):
                configs.append(args[index + 1].text)
            index += 2
        elif arg.startswith("-"):
            index += 1
        else:
            return configs, arg, texts(args[index + 1:])
    return configs, "", []


def abbreviates(arg: str, option: str, shortest: str) -> bool:
    """Reports whether `arg` is `option` or a prefix of it, no shorter than `shortest`, that git accepts as that option."""
    return arg.startswith(shortest) and option.startswith(arg)


def is_no_verify(arg: str) -> bool:
    return abbreviates(arg, "--no-verify", "--no-ve")


def commit_skips_hooks(words: list) -> bool:
    skip_value = False
    for arg in words[:words.index("--")] if "--" in words else words:
        if skip_value:
            skip_value = False
        elif is_no_verify(arg):
            return True
        elif re.match(r"^-[A-Za-z]+$", arg):
            for position, char in enumerate(arg[1:], start=1):
                if char == "n":
                    return True
                if char in "mFcCt":
                    skip_value = position == len(arg) - 1
                    break
                if char in "uS":
                    break
    return False


def operands(options: list, valued: str, valued_long: str) -> list:
    """Returns the words that are neither options nor the value of a `valued` short option or the `valued_long` option."""
    named, skip = [], False
    for arg in options:
        if skip:
            skip = False
        elif arg == valued_long or takes_next(arg, valued):
            skip = True
        elif not arg.startswith("-"):
            named.append(arg)
    return named


def discards_whole_tree(sub: str, words: list) -> bool:
    """Reports whether a git command can discard uncommitted work that it does not name."""
    split = words.index("--") if "--" in words else len(words)
    options, paths = words[:split], words[split + 1:]

    def has(option: str, shortest: str, letter: str = "", valued: str = "") -> bool:
        return any(abbreviates(w, option, shortest) or (letter and in_cluster(w, letter, valued)) for w in options)

    whole_tree = any(WHOLE_TREE.search(w) for w in options + paths)
    from_file = has("--pathspec-from-file", "--pathspec-from") or any(w.startswith("--pathspec-from-file=") for w in options)
    if sub == "reset":
        return has("--hard", "--ha") or has("--merge", "--me")
    if sub == "checkout":
        # Before `--`, a substitution usually names a branch.
        whole_tree = any(WHOLE_TREE.search(w) for w in [w.replace(SUB, "$") for w in options] + paths)
        return whole_tree or from_file or (not paths and has("--force", "--f", "f", "bBU"))
    if sub == "switch":
        return has("--force", "--f", "f", "cC") or has("--discard-changes", "--di")
    if sub == "restore":
        index_only = has("--staged", "--st", "S", "sU") and not has("--worktree", "--w", "W", "sU")
        named = operands(options, "sU", "--source") + paths
        return (from_file or any(WHOLE_TREE.search(w) for w in named)) and not index_only
    if sub == "rm":
        return (whole_tree or from_file) and has("--force", "--f", "f") and not has("--cached", "--c")
    if sub == "checkout-index":
        return has("--all", "--a", "a") and has("--force", "--f", "f")
    if sub == "read-tree":
        return has("--reset", "--res") and has("-u", "-u")
    if sub == "submodule":
        return "update" in options and has("--force", "--f", "f")
    if sub == "clean":
        named = operands(options, "e", "--exclude") + paths
        return not has("--dry-run", "--d", "n", "e") and (not named or any(WHOLE_TREE.search(w) for w in named))
    return sub == "stash" and options[:1] == ["clear"]


def git_risk(args, marker: bool) -> str | None:
    configs, sub, words = git_subcommand(args)
    if discards_whole_tree(sub, words):
        return DISCARD
    if sub not in ("commit", "push"):
        return None
    overrides_hooks = any(c.split("=", 1)[0].lower() == "core.hookspath" for c in configs)
    if sub == "commit":
        return HOOKS if (overrides_hooks or commit_skips_hooks(words)) and not marker else None
    if overrides_hooks or any(is_no_verify(w) for w in words):
        return HOOKS
    if any(w == "--force" or in_cluster(w, "f", "o") or w.startswith("+") for w in words):
        return FORCE
    return None


def full_line_self_match(command: Command, raw: str) -> bool:
    """Reports whether a pkill or pgrep matches full command lines with a pattern that also matches the agent shell running `raw`."""
    if command.name not in ("pkill", "pgrep"):
        return False
    words = texts(command.args)
    if not any(w == "--full" or in_cluster(w, "f", PGREP_VALUED) for w in words):
        return False
    pattern, index = None, 0
    while index < len(words):
        w = words[index]
        if w == "--":
            pattern = words[index + 1] if index + 1 < len(words) else None
            break
        if w in PGREP_VALUED_LONG or takes_next(w, PGREP_VALUED):
            index += 1
        elif not w.startswith("-"):
            pattern = w
            break
        index += 1
    if pattern is None:
        return True
    try:
        regex = re.compile(pattern)
    except (re.error, OverflowError):
        return True
    return any(regex.search(prefix + raw) for prefix in SHELL_PREFIXES)


def kills_own_shell(script: list, raw: str) -> bool:
    """Reports whether the script runs a self-matching `pkill -f` or `kill $(pgrep -f …)`, or pipes a self-matching `pgrep -f` while it also runs `kill`."""
    runs_kill = any(
        command.name == "kill" or (command.name == "xargs" and "kill" in [os.path.basename(w) for w in texts(command.args)])
        for command in commands(script)
    )
    for pipeline in walk(script):
        for position, command in enumerate(pipeline):
            if full_line_self_match(command, raw) and (
                command.name == "pkill" or (runs_kill and position < len(pipeline) - 1)
            ):
                return True
            if command.name == "kill" and any(
                full_line_self_match(found, raw) for arg in command.args for sub in arg.subs for found in commands(sub)
            ):
                return True
    return False


def has_marker(script: list) -> bool:
    return any(command.name == ":" and texts(command.args) == [REVIEW_COMMIT_MARKER] for pipeline in script for command in pipeline)


def runs_git_on_listed_paths(command: Command) -> bool:
    """Reports whether `xargs` or `find -exec` runs a git command that discards changes in paths the guard cannot read."""
    if command.name not in ("xargs", "find"):
        return False
    for index, arg in enumerate(command.args):
        if os.path.basename(arg.text) == "git" and (
            command.name == "xargs" or command.args[index - 1].text in ("-exec", "-execdir", "-ok", "-okdir")
        ):
            _, sub, words = git_subcommand(command.args[index + 1:])
            return discards_whole_tree(sub, words + ([] if "--" in words else ["--"]) + [SUB])
    return False


def gh_or_git_risk(script: list) -> str | None:
    marker = has_marker(script)
    for command in commands(script):
        if runs_git_on_listed_paths(command):
            return DISCARD
        found = gh_exposure(command.args) if command.name == "gh" else git_risk(command.args, marker) if command.name == "git" else None
        if found:
            return found
    return None


def check(command: str) -> str | None:
    """Returns the reason to refuse the command, or None to let it run."""
    script = parse(command)
    found = network_or_decoded_code(script) or gh_or_git_risk(script) or (KILL if kills_own_shell(script, command) else None)
    return REASONS[found] if found else None


def main() -> int:
    try:
        command = json.load(sys.stdin)["tool_input"]["command"]
        reason = check(command) if isinstance(command, str) else None
    except (ValueError, KeyError, TypeError, ParseError, RecursionError):
        return 0
    if reason:
        json.dump(
            {
                "hookSpecificOutput": {
                    "hookEventName": "PreToolUse",
                    "permissionDecision": "deny",
                    "permissionDecisionReason": reason,
                }
            },
            sys.stdout,
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
