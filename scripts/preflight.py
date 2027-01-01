#!/usr/bin/env python3
"""Unified PR preflight runner, safe base-vs-head oracle verifier, and consumer chain checker."""

from __future__ import annotations

import argparse
import contextlib
import fnmatch
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import tomllib
from collections.abc import Iterator
from pathlib import Path
from typing import NamedTuple

ROOT = Path(__file__).resolve().parent.parent
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import symbol_reach  # noqa: E402

SAFE_TASK_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*$")
SAFE_UNITTEST_RE = re.compile(r"^tests/test_[A-Za-z0-9_]+\.py$")
SAFE_MOJO_TEST_RE = re.compile(r"^tests/test_[A-Za-z0-9_]+\.mojo$")
SAFE_INCLUDE_RE = re.compile(r"^(?:packages|modules|runtime|sdk|tests|deps|bench|samples|examples)(?:/[A-Za-z0-9_]+)*$")
SAFE_MOJO_FLAGS = frozenset({"-O0", "-O1", "-O2", "-O3", "--Werror"})
# Gates read the tree and run no test, so the tests of a PR are not laid over the base for them.
SAFE_GATE_SCRIPTS = frozenset({
    "scripts/check_docs.py",
    "scripts/check_hygiene.py",
    "scripts/check_invariants.py",
    "scripts/audit_engine.py",
})
# Scripts that compile and run tests, with the only flags an oracle may pass.
SAFE_SUITE_SCRIPTS = {
    "scripts/check_standalone_packages.py": frozenset(),
    "scripts/verify_abi.py": frozenset({"--compile-pal", "--host-only"}),
}
# Tests that need no compiler, submodule or built product. Any other test runs in the native oracle job.
PYTHON_ONLY_TESTS = tuple(f"tests/test_{name}.py" for name in (
    "contribution*", "hygiene_metrics", "check_invariants", "new_project", "malphas_mcp", "win64_zip", "build_tools",
    "compare_traces", "malphas_cli", "playtest_runner", "status_charts", "repo_footprint",
    "audit_engine", "preflight",
))
# Tests that open the host, both cores, the shaders and the showcase from build/ without building them.
LIVE_TESTS = tuple(f"tests/test_{name}.py" for name in (
    "visual_regression", "particles", "user_journey", "playable_slice", "viewport_capture", "text_latin1", "glb_textures",
    "glb_persist", "native_core_launch", "editor_recovery", "skin_instances", "fps_integration", "voxel_lighting",
))
# Test drivers that Pixi tasks run. An oracle lays them over the base like tests/.
TEST_DRIVER_GLOB = "scripts/test_*.py"
LIVE_BUILD_TASKS = ("build-pal", "build-shaders", "build-player", "build-editor", "bake-showcase")
ORACLE_TIMEOUT_S = 1800
SHELL_META_RE = re.compile(r"[;&|`$<>\\(){}\[\]\n\r]")
# GitHub stores bodies edited on the web with CRLF line ends.
ORACLE_LINE_RE = re.compile(r"^[ \t]*Oracle:[ \t]*([^\r\n]+?)[ \t]*\r?$", re.MULTILINE)
ORACLE_NONE_RE = re.compile(r"^none \(([^<>]{10,})\)$")
CONSUMER_LINE_RE = re.compile(r"^[ \t]*Consumer:[ \t]*(\S+)[ \t]*\r?$", re.MULTILINE)
SCOPE_EXCEPTION_RE = re.compile(r"^[ \t]*Scope-exception:[ \t]*([^\r\n]+?)[ \t]*\r?$", re.MULTILINE)
FEAT_TITLE_RE = re.compile(r"^\s*feat(?:\([^)]+\))?!?:", re.IGNORECASE)
ORACLE_TITLE_RE = re.compile(r"^\s*(?:feat|fix|perf)(?:\([^)]+\))?!?:", re.IGNORECASE)

# What unittest, the Mojo TestSuite, and the C and Mojo programs that print PASS lines report.
RAN_RE = re.compile(r"^Ran (\d+) tests?\b|\b(\d+) tests? run\b", re.MULTILINE)
SKIP_COUNT_RE = re.compile(r"\bskipped=(\d+)|, (\d+) skipped\b")
PASS_RE = re.compile(r"^\s*PASS\b|\bpassed\b", re.MULTILINE)
SKIP_LINE_RE = re.compile(r"^\s*(?:SKIP\b|skip \[).*$|^.*\bskipped ['\"].*$|\bskipped=\d+", re.MULTILINE)
FAILED_NAME_RE = re.compile(r"^(?:FAIL|ERROR): (\w+ \([\w.]+\))", re.MULTILINE)
ASSERTION_RE = re.compile(r"^FAILED \(failures=\d+|\b[1-9]\d* failed\b|\bstatic assertion failed\b", re.MULTILINE)
BROKEN_TOOL_RE = re.compile(
    # Python quotes a path with double quotes when it contains an apostrophe. When it
    # contains both quotes, repr() keeps single quotes and escapes the apostrophe.
    r"^(?:\S*sh: .*not found|.*No such file or directory: (?:'[\w+-]+'"
    r"|(?P<deps_q>['\"])(?:\\.|(?!\\|(?P=deps_q)).)*\bdeps/(?:\\.|(?!\\|(?P=deps_q)).)*(?P=deps_q))"
    # A driver that the PR deletes or renames is still named by the Pixi task of the base.
    r"|.*can't open file (?P<open_q>['\"])(?:(?:\\.|(?!\\|(?P=open_q)).)*/)?scripts/test_(?:\\.|(?!(?P=open_q))[^\\/\n])*\.py(?P=open_q).*"
    r"|.*environment directory has moved.*)$",
    re.MULTILINE,
)
BUILD_ERROR_RE = re.compile(
    r"^(?:.*\.(?:mojo|c|h|slang):\d+:\d+: (?:(?:fatal )?error|note):|.*\bmojo: error: (?!execution)|.*\bundefined (?:reference|symbol)\b"
    r"|ModuleNotFoundError:|ImportError: (?!Failed to import test module)).*$",
    re.MULTILINE,
)
PRODUCT_MAX_ADDED_LINES = 600
NON_PRODUCT_PREFIXES = ("tests/", "docs/", "bench/")
NON_PRODUCT_FILES = frozenset({"README.md", "CHANGELOG.md", "AGENTS.md", "CLAUDE.md", "pixi.lock"})
MOJO_PRODUCT_PREFIXES = ("packages/", "modules/", "runtime/", "sdk/")
GENERATED_DIFF_PATHS = frozenset({
    "scripts/audit_baseline.json",
    "scripts/reach_exceptions.json",
})


def parse_safe_oracle_command(cmd_text: str, root: Path) -> list[str]:
    """Validates and parses a single-line Oracle command without shell execution.

    Allowed forms only:
    - `pixi run [--frozen] <task>` (where `<task>` exists in `pixi.toml`)
    - `mojo run [-O<n>] [--Werror] [-I <source dir>]... tests/test_<name>.mojo`
    - `python3 -m unittest [-v] tests/test_<name>.py`
    - `python3 scripts/<gate>.py` (closed set of read-only gate scripts)
    - `python3 scripts/<suite>.py [flags]` (closed set of scripts and flags that run tests)
    """
    raw = cmd_text.strip()
    if not raw or SHELL_META_RE.search(raw):
        raise ValueError(f"Unsafe or empty oracle command: {cmd_text!r}")
    tokens = shlex.split(raw)
    if not tokens:
        raise ValueError("Empty oracle command")

    if tokens[0] == "pixi":
        rest = tokens[1:]
        if not rest or rest[0] != "run":
            raise ValueError(f"Only `pixi run <task>` is allowed, got: {raw!r}")
        rest = rest[1:]
        frozen = False
        if rest and rest[0] == "--frozen":
            frozen = True
            rest = rest[1:]
        if len(rest) != 1 or not SAFE_TASK_RE.fullmatch(rest[0]):
            raise ValueError(f"Invalid pixi task in oracle command: {raw!r}")
        if rest[0] not in _pixi_tasks(root):
            raise ValueError(f"Unknown pixi task {rest[0]!r} in oracle command")
        return ["pixi", "run", *(["--frozen"] if frozen else []), rest[0]]

    if tokens[0] == "mojo":
        if tokens[1:2] != ["run"] or not SAFE_MOJO_TEST_RE.fullmatch(tokens[-1]):
            raise ValueError(f"Only `mojo run [flags] tests/test_<name>.mojo` is allowed, got: {raw!r}")
        flags = iter(tokens[2:-1])
        for flag in flags:
            if flag not in SAFE_MOJO_FLAGS and not (flag == "-I" and SAFE_INCLUDE_RE.fullmatch(next(flags, ""))):
                raise ValueError(f"Disallowed mojo flag {flag!r} in oracle command: {raw!r}")
        return tokens

    if tokens[0] in ("python3", "python"):
        py = sys.executable
        rest = tokens[1:]
        if len(rest) in (3, 4) and rest[:2] == ["-m", "unittest"]:
            idx = 2
            verbose = False
            if rest[idx] == "-v":
                verbose = True
                idx += 1
            if idx != len(rest) - 1 or not SAFE_UNITTEST_RE.fullmatch(rest[idx]):
                raise ValueError(f"Invalid unittest target in oracle command: {raw!r}")
            return [py, "-m", "unittest", *(["-v"] if verbose else []), rest[idx]]
        if len(rest) == 1 and rest[0] in SAFE_GATE_SCRIPTS:
            return [py, rest[0]]
        if rest and rest[0] in SAFE_SUITE_SCRIPTS and SAFE_SUITE_SCRIPTS[rest[0]].issuperset(rest[1:]):
            return [py, *rest]
        raise ValueError(f"Disallowed python oracle command: {raw!r}")

    raise ValueError(f"Oracle command must start with `pixi run`, `mojo run` or `python3`: {raw!r}")


def _pixi_tasks(root: Path) -> dict:
    return tomllib.loads((root / "pixi.toml").read_text(encoding="utf-8")).get("tasks", {})


def extract_oracle_declarations(pr_body: str) -> list[str]:
    """Values of the `Oracle:` lines, without the comments of the PR template. Prose on the next line is no value."""
    visible = re.sub(r"<!--.*?-->", "", pr_body or "", flags=re.DOTALL)
    return [m[1].strip("`") for m in ORACLE_LINE_RE.finditer(visible)]


def extract_oracle_command(pr_body: str) -> str | None:
    """Extracts a single-line `Oracle: <cmd>` declaration from PR text, ignoring prose bullets."""
    commands = ("pixi run ", "mojo run ", "python3 ", "python ")
    return next((val for val in extract_oracle_declarations(pr_body) if val.startswith(commands)), None)


def needs_native_job(argv: list[str]) -> bool:
    """True unless the command runs in a bare checkout, with no submodules, compiler or built products."""
    return argv[-1] not in SAFE_GATE_SCRIPTS and not any(fnmatch.fnmatch(argv[-1], p) for p in PYTHON_ONLY_TESTS)


def plan_oracle(root: Path, base_ref: str, pr_title: str, pr_body: str) -> dict:
    """Decides which job runs the oracle of a PR, or why the declaration is not acceptable."""
    plan = {"job": "none", "command": None, "note": "", "error": ""}
    declared = extract_oracle_declarations(pr_body)
    if not declared:
        product = any(map(is_product_diff_path, changed_diff_files(root, base_ref)))
        if product and ORACLE_TITLE_RE.match(pr_title or ""):
            plan["error"] = (
                "`feat`, `fix` and `perf` PRs that change product files must declare `Oracle: <command>`, "
                "or `Oracle: none (<reason>)` when no behavior changes"
            )
        else:
            plan["note"] = "not required for this title and diff"
    elif len(declared) > 1:
        plan["error"] = f"declare one `Oracle:` line, found {len(declared)}"
    elif reason := ORACLE_NONE_RE.match(declared[0]):
        plan["note"] = f"declared none: {reason[1]}"
    else:
        try:
            argv = parse_safe_oracle_command(declared[0], root)
            plan |= {"job": "native" if needs_native_job(argv) else "python", "command": declared[0]}
        except ValueError as exc:
            plan["error"] = f"unsupported oracle: {exc}"
    return plan


def extract_consumers(pr_body: str) -> list[str]:
    return [m[1].strip().strip("`") for m in CONSUMER_LINE_RE.finditer(pr_body or "")]


def extract_scope_exception(pr_body: str) -> str | None:
    match = SCOPE_EXCEPTION_RE.search(pr_body or "")
    return match[1].strip() if match else None


def is_product_diff_path(path: str) -> bool:
    if path in GENERATED_DIFF_PATHS or path in NON_PRODUCT_FILES:
        return False
    if path.startswith(NON_PRODUCT_PREFIXES) or path.endswith((".md", ".svg")):
        return False
    return True


def diff_product_added_lines(root: Path, base_ref: str) -> int:
    """Counts added lines in product files only (excludes tests, docs, generated files, and deletions)."""
    out = subprocess.check_output(["git", "diff", "--numstat", "-z", base_ref, "HEAD"], cwd=root, text=True)
    tokens = out.split("\0")
    total = 0
    i = 0
    while i < len(tokens):
        entry = tokens[i]
        i += 1
        if not entry:
            continue
        parts = entry.split("\t")
        if len(parts) < 3:
            continue
        added_s, _, path = parts[0], parts[1], parts[2]
        if path == "":
            # Rename entry in `-z`: next two NUL tokens are old_path and new_path.
            if i + 1 < len(tokens):
                path = tokens[i + 1]
                i += 2
            else:
                break
        if added_s == "-" or not is_product_diff_path(path):
            continue
        total += int(added_s)
    return total


def changed_diff_files(root: Path, base_ref: str) -> set[str]:
    out = subprocess.check_output(["git", "diff", "--name-only", base_ref, "HEAD"], cwd=root, text=True)
    return {line.strip() for line in out.splitlines() if line.strip()}


def has_mojo_product_changes(root: Path, base_ref: str) -> bool:
    return any(
        path.startswith(MOJO_PRODUCT_PREFIXES) and path.endswith(".mojo")
        for path in changed_diff_files(root, base_ref)
    )


def _symbol_touched_in_diff(root: Path, base_ref: str, target: str) -> bool:
    """True if `target` (`path:Symbol`) is in a PR-modified file and added/changed code touches it or its body."""
    path = target.split(":", 1)[0].strip()
    if path not in changed_diff_files(root, base_ref):
        return False
    sym = target.split(":", 1)[1].strip() if ":" in target else ""
    if not sym:
        return True
    leaf = sym.rsplit(".", 1)[-1]
    patch = subprocess.check_output(["git", "diff", "-U0", base_ref, "HEAD", "--", path], cwd=root, text=True)
    pat = re.compile(rf"\b{re.escape(leaf)}\b")
    hunk_header_matches = False
    for line in patch.splitlines():
        if line.startswith("@@ "):
            hunk_header_matches = bool(pat.search(line.split("@@", 2)[-1]))
        elif line.startswith("+") and not line.startswith("+++"):
            body = line[1:]
            code = body.split("#", 1)[0]
            if pat.search(code):
                return True
            if hunk_header_matches and body[:1] in (" ", "\t") and code.strip():
                return True
            if body and body[0] not in (" ", "\t"):
                hunk_header_matches = False
    return False


def check_pr_governance(
    root: Path,
    base_ref: str,
    pr_title: str,
    pr_body: str,
    max_product_lines: int = PRODUCT_MAX_ADDED_LINES,
) -> dict:
    """Checks SCOPE-001 product added-line cap and CONSUMER-001 reachability for PRs."""
    errors: list[str] = []
    consumers = extract_consumers(pr_body)
    scope_exc = extract_scope_exception(pr_body)
    product_added = diff_product_added_lines(root, base_ref)
    if max_product_lines > 0 and product_added > max_product_lines and not scope_exc:
        errors.append(
            f"SCOPE-001: PR adds +{product_added} product lines (> {max_product_lines}); "
            "split the PR or declare `Scope-exception: <reason>`."
        )

    touches_mojo = has_mojo_product_changes(root, base_ref)
    is_feat = bool(FEAT_TITLE_RE.match(pr_title or ""))
    if is_feat and touches_mojo and not consumers:
        errors.append(
            "CONSUMER-001: `feat` PR touching Mojo product code must declare at least one `Consumer: <path>:<symbol>` line."
        )

    consumer_results: list[dict] = []
    any_touched = False
    if consumers:
        prog = symbol_reach.Program(root)
        for target in consumers:
            if target.startswith(".github/workflows/") and (root / target).is_file():
                kind, chain = "ci", ["GitHub Actions runs this workflow"]
            else:
                kind, chain = prog.explain(target)
            touched = _symbol_touched_in_diff(root, base_ref, target)
            any_touched = any_touched or (touched and kind != "ci")
            consumer_results.append({"target": target, "kind": kind, "touched": touched, "chain": chain})
            if kind not in ("product", "ci"):
                errors.append(f"CONSUMER-001: `{target}` is {kind}, expected product")
        if is_feat and touches_mojo and not any_touched:
            errors.append(
                "CONSUMER-001: at least one declared `Consumer:` must reference a symbol added or modified by this PR."
            )

    return {
        "ok": len(errors) == 0,
        "product_added_lines": product_added,
        "max_product_lines": max_product_lines,
        "scope_exception": scope_exc,
        "consumers": consumer_results,
        "errors": errors,
    }


class OracleRun(NamedTuple):
    rc: int
    text: str

    @property
    def executed(self) -> int:
        """Tests that ran and were not skipped. Programs without a count report one PASS line per check."""
        ran = [int(a or b) for a, b in RAN_RE.findall(self.text)]
        if not ran:
            return len(PASS_RE.findall(self.text))
        return sum(ran) - sum(int(a or b) for a, b in SKIP_COUNT_RE.findall(self.text))

    @property
    def skips(self) -> set[str]:
        return {re.sub(r"\[.*?\]", "", m[0]).strip() for m in SKIP_LINE_RE.finditer(self.text)}


def _oracle_env() -> dict[str, str]:
    # A git hook exports GIT_DIR and GIT_INDEX_FILE, which would point the base tree at the index of the PR.
    clean = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    return clean | {"PYTHONDONTWRITEBYTECODE": "1", "NO_COLOR": "1"}


def _git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, env=_oracle_env(), check=True, capture_output=True, text=True).stdout


def _hydrate_submodules(source: Path, tree: Path) -> list[str]:
    """Checks out each submodule of `tree` at its recorded commit from the objects of `source`. Returns those absent there."""
    absent = []
    for entry in _git(tree, "ls-tree", "-r", "-z", "HEAD").split("\0"):
        if not entry.startswith("160000 "):
            continue
        meta, path = entry.split("\t", 1)
        sha, local, target = meta.split()[2], source / path, tree / path
        if not (local / ".git").exists():
            absent.append(path)
            continue
        _git(tree, "init", "-q", str(target))
        if subprocess.run(["git", "cat-file", "-e", f"{sha}^{{commit}}"], cwd=local, capture_output=True).returncode == 0:
            objects = _git(local, "rev-parse", "--path-format=absolute", "--git-path", "objects")
            (target / ".git/objects/info/alternates").write_text(objects, encoding="utf-8")
        else:
            _git(target, "fetch", "-q", "--depth=1", _git(local, "remote", "get-url", "origin").strip(), sha)
        _git(target, "checkout", "-q", "--detach", sha)
        _hydrate_submodules(local, target)
    return absent


@contextlib.contextmanager
def base_tree(root: Path, base_ref: str, native: bool) -> Iterator[Path]:
    """A worktree of the base on disk, with its submodules and, for native oracles, the Pixi environment of `root`."""
    parent = root / "build" / "oracle"
    parent.mkdir(parents=True, exist_ok=True)
    tree = Path(tempfile.mkdtemp(prefix="base_", dir=parent))
    shared_env = tree / ".pixi"
    try:
        _git(root, "worktree", "add", "--detach", "--quiet", str(tree), base_ref)
        absent = _hydrate_submodules(root, tree)
        if native and absent:
            raise RuntimeError(f"submodules not initialized: {', '.join(absent)}; run git submodule update --init --recursive")
        if native and (root / ".pixi").exists():
            if (root / "pixi.lock").read_bytes() == (tree / "pixi.lock").read_bytes():
                shared_env.symlink_to((root / ".pixi").resolve(), target_is_directory=True)
            else:
                subprocess.run(["pixi", "install", "--frozen"], cwd=tree, env=_oracle_env(), check=True, capture_output=True, text=True)
        yield tree
    finally:
        if shared_env.is_symlink():
            shared_env.unlink()
        shutil.rmtree(tree, ignore_errors=True)
        with contextlib.suppress(OSError):
            parent.rmdir()  # Another oracle may still use it.
        # Drops the record of this tree alone. A prune would also drop worktrees of others on an unmounted disk.
        subprocess.run(["git", "worktree", "remove", "--force", str(tree)], cwd=root, check=False, capture_output=True)


def _task_commands(tree: Path, name: str, seen: set[str]) -> list[str]:
    """The shell commands of a Pixi task after those of its dependencies."""
    if name in seen:
        return []
    seen.add(name)
    task = _pixi_tasks(tree)[name]
    if isinstance(task, str):
        return [task]
    commands = [cmd for dep in task.get("depends-on", ()) for cmd in _task_commands(tree, dep, seen)]
    return commands + ([task["cmd"]] if "cmd" in task else [])


def _oracle_steps(argv: list[str], tree: Path, native: bool) -> list[list[str]]:
    """The processes of an oracle in `tree`. Raises KeyError when the tree has no such Pixi task."""
    steps = [argv]
    if argv[0] == "pixi":
        steps = [["sh", "-c", cmd] for cmd in _task_commands(tree, argv[-1], set())]
    elif argv[1:3] == ["-m", "unittest"]:
        steps = [[*argv[:3], "-v", argv[-1]]]  # Names the skipped tests.
    if any(test in arg for step in steps for arg in step for test in LIVE_TESTS):
        seen: set[str] = set()
        steps = [["sh", "-c", cmd] for task in LIVE_BUILD_TASKS for cmd in _task_commands(tree, task, seen)] + steps
    record = tree / ".pixi/envs/default/conda-meta/pixi"
    if native and record.is_file():
        # Pixi rejects an environment reached through another path, so name its owner. --as-is never updates it.
        owner = json.loads(record.read_text(encoding="utf-8"))["manifest_path"]
        steps = [["pixi", "run", "--as-is", "--manifest-path", owner, *step] for step in steps]
    return steps


def _run_steps(steps: list[list[str]], cwd: Path) -> OracleRun:
    """Runs the steps up to the first failure, each in its own process group so that a timeout ends its children."""
    rc, text = 0, ""
    for step in steps:
        try:
            proc = subprocess.Popen(
                step, cwd=cwd, env=_oracle_env(), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, errors="replace", start_new_session=True,
            )
        except FileNotFoundError as exc:
            return OracleRun(127, f"{text}{exc}\n")
        try:
            out, _ = proc.communicate(timeout=ORACLE_TIMEOUT_S)
            rc = proc.returncode
        except BaseException as exc:
            os.killpg(proc.pid, signal.SIGKILL)
            out, _ = proc.communicate()
            if not isinstance(exc, subprocess.TimeoutExpired):
                raise
            rc, out = 124, f"{out}timed out after {ORACLE_TIMEOUT_S} s\n"
        text += out
        if rc != 0:
            break
    return OracleRun(rc, text)


def _new_in_pr(root: Path, base_ref: str, name: str) -> bool:
    """True if product files contain `name`, as a word or a file name, on HEAD and not on the base."""
    def present(ref: str) -> bool:
        spec = [f":(exclude){prefix}" for prefix in NON_PRODUCT_PREFIXES] + [f":(exclude,glob){TEST_DRIVER_GLOB}"]
        if subprocess.run(["git", "grep", "-qwF", "-e", name, ref, "--", *spec], cwd=root, capture_output=True).returncode == 0:
            return True
        paths = _git(root, "ls-tree", "-r", "-z", "--name-only", ref).split("\0")
        # fnmatch lets * cross "/", unlike :(glob).
        paths = [path for path in paths if is_product_diff_path(path)
                 and not (path.count("/") == 1 and fnmatch.fnmatchcase(path, TEST_DRIVER_GLOB))]
        return any(name in (*Path(path).parts, Path(path).stem) for path in paths)

    return present("HEAD") and not present(base_ref)


def broken_environment(run: OracleRun, root: Path, base_ref: str) -> str:
    """Why a failure on the base says nothing about the product, or an empty string when a test failed.

    A test that cannot build on the base is evidence only if the build stops at a name that the PR adds.
    """
    if run.rc in (124, 126, 127, 128 + signal.SIGKILL, -signal.SIGKILL):
        return f"the command did not complete (rc={run.rc})"
    if ASSERTION_RE.search(run.text):
        return ""
    if tool := BROKEN_TOOL_RE.search(run.text):
        return tool[0].strip()
    errors = BUILD_ERROR_RE.findall(run.text)
    if not errors:
        return ""
    quoted = {name for line in errors for name in re.findall(r"['`\u2018]([\w./]+)['\u2019]", line)}
    names = {part for name in quoted for part in (Path(name).name, name.rsplit(".", 1)[-1])}
    return "" if any(_new_in_pr(root, base_ref, name) for name in names) else errors[0].strip()


def run_oracle_check(root: Path, base_ref: str, cmd_text: str) -> dict:
    """Runs the oracle on the clean base, on the base with the tests of the PR, and on HEAD.

    The clean base must pass, so that its environment cannot be what makes the second run fail. Without changed tests
    there is nothing to lay over the base, and the clean run itself must fail.
    """
    argv = parse_safe_oracle_command(cmd_text, root)
    root = root.resolve()
    native, is_gate = needs_native_job(argv), argv[-1] in SAFE_GATE_SCRIPTS
    changed_tests: list[str] = []
    if not is_gate:
        diff = _git(root, "diff", "--name-only", "--no-renames", "-z", base_ref, "HEAD", "--", "tests/", f":(glob){TEST_DRIVER_GLOB}")
        changed_tests = [path for path in diff.split("\0") if path]
    result = {"command": cmd_text, "ok": False, "overlaid_tests": changed_tests, "base_clean": None, "base_rc": None, "head_rc": None}
    t0 = time.perf_counter()

    def verdict(reason: str, detail: str = "") -> dict:
        elapsed = round((time.perf_counter() - t0) * 1000.0, 2)
        return result | {"ok": reason == "ok", "reason": reason, "detail": detail[-2000:], "duration_ms": elapsed}

    clean = OracleRun(0, "")
    try:
        with base_tree(root, base_ref, native) as tree:
            steps = _oracle_steps(argv, tree, native)
            if changed_tests and argv[-1].startswith("tests/") and not (tree / argv[-1]).is_file():
                result["base_clean"] = "new test file"
            elif changed_tests:
                clean = _run_steps(steps, tree)
                result["base_clean"] = clean.rc
                if clean.rc != 0:
                    return verdict("base_clean_failed", clean.text)
                if clean.executed < 1:
                    return verdict("base_clean_ran_no_tests", clean.text)
            for rel in changed_tests:
                target = tree / rel
                target.unlink(missing_ok=True)
                if (root / rel).is_file():
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(root / rel, target)
            base = _run_steps(steps, tree)
    except KeyError as exc:
        return verdict("oracle_task_missing_on_base", f"the base has no Pixi task {exc}; name the test file instead")
    except (RuntimeError, subprocess.CalledProcessError) as exc:
        return verdict("base_environment_broken", f"{exc}\n{getattr(exc, 'stderr', '')}")
    result["base_rc"] = base.rc
    if base.rc == 0:
        return verdict("oracle_passed_on_base", base.text)
    if why := broken_environment(base, root, base_ref):
        return verdict("base_environment_broken", f"{base.text[-1500:]}\n{why}")

    head = _run_steps(_oracle_steps(argv, root, native), root)
    result["head_rc"], result["head_tests"] = head.rc, head.executed
    if head.rc != 0:
        return verdict("oracle_failed_on_head", head.text)
    failed_on_base = FAILED_NAME_RE.findall(base.text)
    if result["base_clean"] == "new test file":
        skipped = [s for s in head.skips if any(name in s for name in failed_on_base)]
    else:
        skipped = [s for s in head.skips if s not in clean.skips | base.skips or any(name in s for name in failed_on_base)]
    if skipped:
        return verdict("head_skipped_tests", "\n".join(sorted(skipped)))
    if head.executed < 1 and not is_gate:
        return verdict("head_ran_no_tests", head.text)
    return verdict("ok")


def diff_authored_lines(root: Path, base_ref: str) -> int:
    out = subprocess.check_output(["git", "diff", "--numstat", base_ref, "HEAD"], cwd=root, text=True)
    total = 0
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) != 3 or parts[0] == "-" or parts[2] in GENERATED_DIFF_PATHS:
            continue
        total += int(parts[0]) + int(parts[1])
    return total


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root")
    parser.add_argument("--base", default="origin/main", help="Git base ref")
    parser.add_argument("--oracle", help="Safe single-line oracle command to verify on base vs HEAD")
    parser.add_argument("--oracle-from-pr-body-env", help="Env var holding PR body text to scan for `Oracle:`")
    parser.add_argument("--oracle-only", action="store_true", help="Run only the oracle check (skip fast gates)")
    parser.add_argument("--pr-oracle", choices=("python", "native"), help="Run the oracle of the PR env if it belongs to this CI job")
    parser.add_argument("--pr-governance", action="store_true", help="Check SCOPE-001 and Consumer: reachability from PR env")
    parser.add_argument("--pr-title-env", default="PR_TITLE", help="Env var holding PR title")
    parser.add_argument("--pr-body-env", default="PR_BODY", help="Env var holding PR body")
    parser.add_argument("--consumer", action="append", default=[], help="Verify `<path>:<symbol>` reaches a product")
    parser.add_argument("--max-lines", type=int, default=0, help="Fail if product added lines exceed this cap (0=info)")
    parser.add_argument("--out", type=Path, default=None, help="Output JSON path (default build/preflight.json)")
    args = parser.parse_args(argv)

    root = args.root.resolve()
    with contextlib.suppress(subprocess.CalledProcessError):
        # Commits that reached the base after this branch left it are not part of the PR.
        args.base = _git(root, "merge-base", args.base, "HEAD").strip()
    if args.pr_governance:
        cap = args.max_lines if args.max_lines > 0 else PRODUCT_MAX_ADDED_LINES
        gov = check_pr_governance(
            root,
            args.base,
            os.environ.get(args.pr_title_env, ""),
            os.environ.get(args.pr_body_env, ""),
            max_product_lines=cap,
        )
        for err in gov["errors"]:
            print(f"FAIL {err}", file=sys.stderr)
        status = "PASS" if gov["ok"] else "FAIL"
        print(
            f"{status} GOVERNANCE | product_added=+{gov['product_added_lines']}/{cap} "
            f"consumers={len(gov['consumers'])} errors={len(gov['errors'])}"
        )
        return 0 if gov["ok"] else 1
    if args.pr_oracle:
        plan = plan_oracle(root, args.base, os.environ.get(args.pr_title_env, ""), os.environ.get(args.pr_body_env, ""))
        if plan["error"]:
            print(f"FAIL ORACLE-001 {plan['error']}", file=sys.stderr)
            return 1
        if plan["job"] != args.pr_oracle:
            if "GITHUB_OUTPUT" in os.environ:
                with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as output:
                    print(f"oracle={plan['job']}", file=output)
            print(f"ORACLE | job={plan['job']} {plan['command'] or plan['note']}")
            return 0
        args.oracle, args.oracle_only = plan["command"], True
    t0 = time.perf_counter()
    oracle_cmd = args.oracle
    if not oracle_cmd and args.oracle_from_pr_body_env:
        body = os.environ.get(args.oracle_from_pr_body_env, "")
        oracle_cmd = extract_oracle_command(body)

    results: dict[str, dict] = {}
    errors: list[str] = []

    if not args.oracle_only:
        py = sys.executable
        gate_cmds = [
            ("hygiene", [py, str(root / "scripts/check_hygiene.py")]),
            ("invariants", [py, str(root / "scripts/check_invariants.py"), "--base", args.base]),
            ("audit", [py, str(root / "scripts/audit_engine.py"), "--check", "--base", args.base]),
            ("status_charts", [py, str(root / "scripts/update_status_charts.py"), "--check"]),
        ]
        for name, cmd in gate_cmds:
            gt0 = time.perf_counter()
            res = subprocess.run(cmd, cwd=root, capture_output=True, text=True, check=False)
            results[name] = {"rc": res.returncode, "duration_ms": round((time.perf_counter() - gt0) * 1000.0, 2)}
            if res.returncode != 0:
                errors.append(f"gate {name} failed (rc={res.returncode}): {(res.stderr or res.stdout).strip()[-300:]}")

    consumer_results: list[dict] = []
    if args.consumer:
        prog = symbol_reach.Program(root)
        for target in args.consumer:
            kind, chain = prog.explain(target)
            consumer_results.append({"target": target, "kind": kind, "chain": chain})
            if kind != "product":
                errors.append(f"consumer {target} is {kind}, expected product")

    oracle_res = None
    if oracle_cmd:
        try:
            oracle_res = run_oracle_check(root, args.base, oracle_cmd)
            if not oracle_res["ok"]:
                errors.append(
                    f"ORACLE-001 {oracle_res['reason']}: base_rc={oracle_res['base_rc']} head_rc={oracle_res['head_rc']} "
                    f"for `{oracle_cmd}`\n{oracle_res['detail']}"
                )
        except ValueError as exc:
            errors.append(f"ORACLE-001 invalid command: {exc}")

    authored_lines = None
    try:
        authored_lines = diff_authored_lines(root, args.base)
        if args.max_lines > 0 and authored_lines > args.max_lines:
            errors.append(f"SCOPE-001 authored diff has {authored_lines} lines (> {args.max_lines})")
    except subprocess.CalledProcessError:
        pass

    tree_sha = ""
    try:
        tree_sha = subprocess.check_output(["git", "rev-parse", "HEAD^{tree}"], cwd=root, text=True).strip()
    except subprocess.CalledProcessError:
        pass

    payload = {
        "schema": 1,
        "ok": len(errors) == 0,
        "base": args.base,
        "tree": tree_sha,
        "authored_lines": authored_lines,
        "duration_ms": round((time.perf_counter() - t0) * 1000.0, 2),
        "gates": results,
        "consumers": consumer_results,
        "oracle": oracle_res,
        "errors": errors,
    }
    if not args.oracle_only or args.out is not None:
        out_path = args.out or (root / "build" / "preflight.json")
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    for err in errors:
        print(f"FAIL {err}", file=sys.stderr)
    status = "PASS" if payload["ok"] else "FAIL"
    print(f"{status} PREFLIGHT | errors={len(errors)} duration_ms={payload['duration_ms']} oracle={oracle_res['reason'] if oracle_res else 'none'}")
    return 0 if payload["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
