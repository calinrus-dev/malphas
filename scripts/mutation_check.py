#!/usr/bin/env python3
"""Mutate the lines a branch adds and report which mutants a test command fails to detect.

Mutants run in temporary clones of HEAD, so uncommitted edits are ignored and the checkout is never written.
Submodules and .pixi are linked into each clone; the test command must not write to them.
"""

from __future__ import annotations

import argparse
import itertools
import os
import queue
import re
import signal
import subprocess
import sys
import tempfile
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import NamedTuple

from check_hygiene import strip_c_comments_and_strings, strip_mojo_comments_and_strings

ROOT = Path(__file__).resolve().parent.parent
INDENTED = (".py", ".mojo")
SUFFIXES = (*INDENTED, ".c", ".h", ".slang")

SUBMODULE, SYMLINK = "160000", "120000"

# A git hook exports GIT_DIR and GIT_INDEX_FILE, which would point the clones at the real repository. Python
# validates bytecode by size and whole seconds, so a cached module could hide a one-character mutant.
ENV = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")} | {"PYTHONDONTWRITEBYTECODE": "1"}

SWAPS = {
    "<": "<=", "<=": "<", ">": ">=", ">=": ">", "==": "!=", "!=": "==", "&&": "||", "||": "&&", "and": "or", "or": "and",
    "+": "-", "-": "+", "0": "1", "1": "0", "True": "False", "False": "True", "true": "false", "false": "true",
}
# `<` and `>` need spaces around them, which leaves out generics, includes, shifts and arrows.
CONDITION_RE = re.compile(r"(?<=\s)(?:<=?|>=?)(?=\s)|(?<![=!<>])[=!]=(?!=)|&&|\|\||\b(?:and|or)\b")
ARITHMETIC_RE = re.compile(r"(?<=[\w)\]]\s)[+-](?==?\s)")
CONSTANT_RE = re.compile(r"(?<![\w.])[01](?=[uUlL]*(?![\w.]))")
RETURN_RE = re.compile(r"(?<=\breturn )(?:[Tt]rue|[Ff]alse)\b")
BARE_RETURN_RE = re.compile(r"\breturn(?=\s*(?:;|$))")
GUARD_RE = re.compile(r"\b(?:if|elif|while|for|assert|guard|return)\b|\?")
# One space only: a blanked string can follow the keyword.
IF_RE = re.compile(r"(?:^\s*|(?<=else ))(?:if|elif)\b ?")
HUNK_RE = re.compile(r"@@ -\d+(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")


class Mutant(NamedTuple):
    rank: int  # 0 for a guard, then other conditions and returns, arithmetic, constants
    path: str
    line: int
    column: int
    old: str
    new: str

    def apply(self, text: str) -> str:
        lines = text.split("\n")
        source = lines[self.line - 1]
        lines[self.line - 1] = source[:self.column] + self.new + source[self.column + len(self.old):]
        return "\n".join(lines)


def git(root: Path, *args: str) -> str:
    # Text mode would also turn a lone CR into a line break and shift the line numbers of the diff.
    result = subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, env=ENV)
    return result.stdout.decode("utf-8").replace("\r\n", "\n")


def paths_with_mode(root: Path, head: str, mode: str) -> list[str]:
    entries = git(root, "ls-tree", "-r", "-z", head).split("\0")
    return [entry.split("\t", 1)[1] for entry in entries if entry.startswith(mode)]


def added_lines(diff: str) -> dict[str, list[int]]:
    """Maps each path in a `--unified=0` diff to the line numbers it adds or modifies."""
    added: dict[str, list[int]] = {}
    path, skip = "", 0
    for line in diff.split("\n"):
        if skip:
            skip -= not line.startswith("\\")
        elif line.startswith("+++ b/"):
            path = line[6:].rstrip("\t")
        elif hunk := HUNK_RE.match(line):
            removed, start, count = (int(n) if n else 1 for n in hunk.groups())
            skip = removed + count
            added.setdefault(path, []).extend(range(start, start + count))
    return added


def _condition_span(code: str, indented: bool) -> tuple[int, int] | None:
    """Finds the condition of an `if` that ends on the same line."""
    match = IF_RE.search(code)
    if not match or (not indented and code[match.end():match.end() + 1] != "("):
        return None
    depth = 0
    for i in range(match.end(), len(code)):
        depth += (code[i] in "([{") - (code[i] in ")]}")
        if depth == 0 and code[i] == (":" if indented else ")") and code[i:i + 2] != ":=":
            return (match.end(), i) if indented else (match.end() + 1, i)
    return None


def line_mutants(path: str, number: int, source: str, code: str) -> list[Mutant]:
    """Lists the mutants of one line. `code` is `source` with comments and strings blanked."""
    indented = path.endswith(INDENTED)
    if "__name__" in code or code.lstrip().startswith("#"):
        return []
    conditions = list(CONDITION_RE.finditer(code))
    guard = 0 if GUARD_RE.search(code) else 1
    ranked = [(guard, m) for m in conditions]
    ranked += [(1, m) for m in RETURN_RE.finditer(code)]
    ranked += [(2, m) for m in ARITHMETIC_RE.finditer(code)]
    ranked += [(3, m) for m in CONSTANT_RE.finditer(code)]
    found = [Mutant(rank, path, number, m.start(), m[0], SWAPS[m[0]]) for rank, m in ranked]
    span = None if conditions else _condition_span(code, indented)
    if span:
        old = source[span[0]:span[1]]
        found.append(Mutant(0, path, number, span[0], old, f"not ({old})" if indented else f"!({old})"))
    if bare := BARE_RETURN_RE.search(code):
        found.append(Mutant(1, path, number, bare.start(), "return", "pass" if indented else ""))
    return found


def select_mutants(files: dict[str, tuple[str, list[int]]], limit: int) -> list[Mutant]:
    """Picks guards first, one per line before a second on any line, spread evenly when a tier does not fit."""
    tiers: dict[tuple[int, int], list[Mutant]] = {}
    for path, (text, numbers) in sorted(files.items()):
        strip = strip_mojo_comments_and_strings if path.endswith(INDENTED) else strip_c_comments_and_strings
        source, code = text.split("\n"), strip(text).split("\n")
        for number in numbers:
            seen: dict[int, int] = {}
            for mutant in sorted(line_mutants(path, number, source[number - 1], code[number - 1])):
                nth = seen[mutant.rank] = seen.get(mutant.rank, -1) + 1
                tiers.setdefault((mutant.rank, nth), []).append(mutant)
    picked: list[Mutant] = []
    for _, tier in sorted(tiers.items()):
        room = min(limit - len(picked), len(tier))
        picked += [tier[i * len(tier) // room] for i in range(room)]
    return picked


def make_clone(root: Path, target: Path, head: str) -> Path:
    git(root, "clone", "-q", "--shared", "--no-checkout", str(root), str(target))
    git(target, "checkout", "-q", "--detach", head)
    for name in (*paths_with_mode(root, head, SUBMODULE), ".pixi"):
        if (root / name).exists():
            if (target / name).is_dir():
                (target / name).rmdir()
            (target / name).symlink_to((root / name).resolve(), target_is_directory=True)
    return target


def kill_run(process: subprocess.Popen, marker: str) -> None:
    """Kills the process group while unreaped, then children carrying the exact marker env entry (Linux only)."""
    if process.returncode is None:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait()
    needle = f"{marker}=1".encode()
    self_pid = os.getpid()
    for environ in Path("/proc").glob("[0-9]*/environ"):
        try:
            pid = int(environ.parent.name)
            if pid == self_pid:
                continue
            if needle in environ.read_bytes().split(b"\0"):
                os.kill(pid, signal.SIGKILL)
        except OSError:
            continue  # Already gone, or owned by another user


def run_tests(command: str, clone: Path, timeout: float, deadline: float) -> tuple[str, str]:
    """Runs the command in its own process group. Returns PASS, FAIL, TIMEOUT or NOT RUN, and the output."""
    limit = min(timeout, deadline - time.monotonic())
    if limit <= 0:
        return "NOT RUN", ""
    marker = f"MUTATION_RUN_{uuid.uuid4().hex}"
    with tempfile.TemporaryFile() as log:
        process = subprocess.Popen(
            command, shell=True, cwd=clone, env=ENV | {marker: "1"}, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
            start_new_session=True,
        )
        try:
            code = process.wait(limit)
            # Someone else sent this SIGKILL, such as the OOM killer, so the run proves nothing about the mutant.
            killed = code in (-signal.SIGKILL, 128 + signal.SIGKILL)
            status = "PASS" if code == 0 else "NOT RUN" if killed else "FAIL"
        except subprocess.TimeoutExpired:
            status = "TIMEOUT" if limit == timeout else "NOT RUN"
        finally:
            kill_run(process, marker)  # Background children outlive the shell, also after a normal exit.
        log.seek(0)
        return status, log.read().decode("utf-8", "replace")


def run_mutant(mutant: Mutant, clones: queue.Queue[Path], command: str, timeout: float, deadline: float) -> str:
    clone = clones.get()
    target = clone / mutant.path
    original = target.read_bytes()
    try:
        target.write_bytes(mutant.apply(original.decode("utf-8")).encode("utf-8"))
        status, _ = run_tests(command, clone, timeout, deadline)
    finally:
        target.write_bytes(original)
        clones.put(clone)
    return {"PASS": "SURVIVED", "FAIL": "KILLED"}.get(status, status)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", default="origin/main", help="Mutate lines added since the merge base with this ref")
    parser.add_argument("--test-cmd", required=True, help="Shell command, run from the root of a clone")
    parser.add_argument("--max-mutants", type=int, default=10)
    parser.add_argument("--timeout", type=float, default=10.0, help="Seconds for each run (default: 10)")
    parser.add_argument("--budget", type=float, default=55.0, help="Seconds for the whole check (default: 55)")
    parser.add_argument("--jobs", type=int, default=min(4, os.cpu_count() or 1), help="Parallel clones (default: up to 4)")
    parser.add_argument("--min-kill-rate", type=float, default=0.0, help="Exit 1 below this percentage (default: 0)")
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root directory")
    args = parser.parse_args()
    started = time.monotonic()
    deadline = started + args.budget
    root = args.root.resolve()

    try:
        head = git(root, "rev-parse", "HEAD").strip()
        diff = git(root, "-c", "core.quotePath=false", "diff", "--unified=0", "--no-color", "--no-ext-diff",
                   "--src-prefix=a/", "--dst-prefix=b/", f"{args.base}...{head}", "--", *(f"*{s}" for s in SUFFIXES))
        # A write to a symlink lands in its target, which can be outside the clone.
        symlinks = paths_with_mode(root, head, SYMLINK)
        files = {
            path: (git(root, "show", f"{head}:{path}"), numbers)
            for path, numbers in added_lines(diff).items()
            if numbers and path not in symlinks and "tests" not in Path(path).parts and not Path(path).name.startswith("test_")
        }
    except subprocess.CalledProcessError as error:
        parser.error(error.stderr.decode("utf-8", "replace").strip())
    mutants = select_mutants(files, args.max_mutants)
    if not mutants:
        print(f"PASS MUTATION | no mutable lines between {args.base} and HEAD")
        return 0

    with tempfile.TemporaryDirectory(prefix="mutation-") as directory:
        jobs = max(1, min(args.jobs, len(mutants)))
        clones: queue.Queue[Path] = queue.Queue()
        with ThreadPoolExecutor(jobs) as pool:
            for clone in pool.map(lambda i: make_clone(root, Path(directory) / str(i), head), range(jobs)):
                clones.put(clone)
            status, output = run_tests(args.test_cmd, clones.queue[0], args.timeout, deadline)
            if status != "PASS":
                print("\n".join(output.splitlines()[-20:]), file=sys.stderr)
                print(f"ERROR MUTATION | the test command ends with {status} on unmodified HEAD", file=sys.stderr)
                return 2
            shared = (itertools.repeat(v) for v in (clones, args.test_cmd, args.timeout, deadline))
            results = list(pool.map(run_mutant, mutants, *shared))

    for mutant, result in sorted(zip(mutants, results), key=lambda pair: pair[0][1:]):
        print(f"{result:8} {mutant.path}:{mutant.line}: `{mutant.old}` -> `{mutant.new}`")
        if result == "SURVIVED":
            source = files[mutant.path][0]
            print(f"         - {source.split(chr(10))[mutant.line - 1].strip()}")
            print(f"         + {mutant.apply(source).split(chr(10))[mutant.line - 1].strip()}")
    count = {name: results.count(name) for name in ("KILLED", "SURVIVED", "TIMEOUT", "NOT RUN")}
    # A mutant that hangs was detected. One that never ran was not.
    rate = 100.0 * (count["KILLED"] + count["TIMEOUT"]) / len(results)
    passed = rate >= args.min_kill_rate
    print(f"{'PASS' if passed else 'FAIL'} MUTATION | " + " ".join(f"{k.lower().replace(' ', '_')}={v}" for k, v in count.items())
          + f" rate={rate:.1f}% min={args.min_kill_rate:.1f}% seconds={time.monotonic() - started:.1f}")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
