#!/usr/bin/env python3
"""Unified PR preflight runner, safe base-vs-head oracle verifier, and consumer chain checker."""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import symbol_reach  # noqa: E402

SAFE_TASK_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*$")
SAFE_UNITTEST_RE = re.compile(r"^tests/test_[A-Za-z0-9_]+\.py$")
SAFE_GATE_SCRIPTS = frozenset({
    "scripts/check_docs.py",
    "scripts/check_hygiene.py",
    "scripts/check_invariants.py",
    "scripts/audit_engine.py",
})
SHELL_META_RE = re.compile(r"[;&|`$<>\\(){}\[\]\n\r]")
ORACLE_LINE_RE = re.compile(r"^[ \t]*Oracle:[ \t]*([^\r\n]+?)[ \t]*$", re.MULTILINE)
CONSUMER_LINE_RE = re.compile(r"^[ \t]*Consumer:[ \t]*(\S+)[ \t]*$", re.MULTILINE)
SCOPE_EXCEPTION_RE = re.compile(r"^[ \t]*Scope-exception:[ \t]*([^\r\n]+?)[ \t]*$", re.MULTILINE)
FEAT_TITLE_RE = re.compile(r"^\s*feat(?:\([^)]+\))?!?:", re.IGNORECASE)
PRODUCT_MAX_ADDED_LINES = 600
NON_PRODUCT_PREFIXES = ("tests/", "docs/", "bench/")
NON_PRODUCT_FILES = frozenset({"README.md", "CHANGELOG.md", "AGENTS.md", "CLAUDE.md", "pixi.lock"})
MOJO_PRODUCT_PREFIXES = ("packages/", "modules/", "runtime/", "sdk/")
GENERATED_DIFF_PATHS = frozenset({
    "docs/REPO_FOOTPRINT.md",
    "docs/assets/repo_footprint.svg",
    "scripts/audit_baseline.json",
    "scripts/reach_exceptions.json",
})


def parse_safe_oracle_command(cmd_text: str, root: Path) -> list[str]:
    """Validates and parses a single-line Oracle command without shell execution.

    Allowed forms only:
    - `pixi run [--frozen] <task>` (where `<task>` exists in `pixi.toml`)
    - `python3 -m unittest [-v] tests/test_<name>.py`
    - `python3 scripts/<gate>.py` (closed set of read-only gate scripts)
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
        pixi_toml = root / "pixi.toml"
        if pixi_toml.is_file():
            tasks = tomllib.loads(pixi_toml.read_text(encoding="utf-8")).get("tasks", {})
            if rest[0] not in tasks:
                raise ValueError(f"Unknown pixi task {rest[0]!r} in oracle command")
        return ["pixi", "run", *(["--frozen"] if frozen else []), rest[0]]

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
        raise ValueError(f"Disallowed python oracle command: {raw!r}")

    raise ValueError(f"Oracle command must start with `pixi run` or `python3`: {raw!r}")


def extract_oracle_command(pr_body: str) -> str | None:
    """Extracts a single-line `Oracle: <cmd>` declaration from PR text, ignoring prose bullets."""
    for match in ORACLE_LINE_RE.finditer(pr_body):
        val = match[1].strip().strip("`")
        if val.startswith(("pixi run ", "python3 ", "python ")):
            return val
    return None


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
            kind, chain = prog.explain(target)
            touched = _symbol_touched_in_diff(root, base_ref, target)
            any_touched = any_touched or touched
            consumer_results.append({"target": target, "kind": kind, "touched": touched, "chain": chain})
            if kind != "product":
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


def run_oracle_check(root: Path, base_ref: str, cmd_text: str) -> dict:
    """Verifies that the oracle test fails on `base_ref` (with PR test files overlaid) and passes on HEAD."""
    argv = parse_safe_oracle_command(cmd_text, root)
    root = root.resolve()

    changed_tests = subprocess.check_output(
        ["git", "diff", "--name-only", base_ref, "HEAD", "--", "tests/"],
        cwd=root,
        text=True,
    ).splitlines()

    t0 = time.perf_counter()
    run_env = {**os.environ, "PYTHONDONTWRITEBYTECODE": "1"}
    with tempfile.TemporaryDirectory(prefix="malphas_oracle_") as td:
        wt = Path(td) / "base_wt"
        subprocess.run(
            ["git", "worktree", "add", "--detach", "--quiet", str(wt), base_ref],
            cwd=root,
            check=True,
            capture_output=True,
            text=True,
        )
        try:
            for rel in changed_tests:
                src = root / rel
                dst = wt / rel
                if src.is_file():
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(src, dst)
            base_res = subprocess.run(argv, cwd=wt, env=run_env, capture_output=True, text=True, timeout=300, check=False)
        finally:
            subprocess.run(
                ["git", "worktree", "remove", "--force", str(wt)],
                cwd=root,
                check=False,
                capture_output=True,
            )

    head_res = subprocess.run(argv, cwd=root, env=run_env, capture_output=True, text=True, timeout=300, check=False)
    elapsed_ms = round((time.perf_counter() - t0) * 1000.0, 2)

    ok = (base_res.returncode != 0) and (head_res.returncode == 0)
    reason = "ok"
    if base_res.returncode == 0:
        reason = "oracle_passed_on_base"
    elif head_res.returncode != 0:
        reason = "oracle_failed_on_head"

    return {
        "command": cmd_text,
        "ok": ok,
        "reason": reason,
        "base_rc": base_res.returncode,
        "head_rc": head_res.returncode,
        "overlaid_tests": changed_tests,
        "duration_ms": elapsed_ms,
        "head_stderr_tail": (head_res.stderr or head_res.stdout)[-500:],
    }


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
    parser.add_argument("--pr-governance", action="store_true", help="Check SCOPE-001 and Consumer: reachability from PR env")
    parser.add_argument("--pr-title-env", default="PR_TITLE", help="Env var holding PR title (used with --pr-governance)")
    parser.add_argument("--pr-body-env", default="PR_BODY", help="Env var holding PR body (used with --pr-governance)")
    parser.add_argument("--consumer", action="append", default=[], help="Verify `<path>:<symbol>` reaches a product")
    parser.add_argument("--max-lines", type=int, default=0, help="Fail if product added lines exceed this cap (0=info)")
    parser.add_argument("--out", type=Path, default=None, help="Output JSON path (default build/preflight.json)")
    args = parser.parse_args(argv)

    root = args.root.resolve()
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
            ("footprint", [py, str(root / "scripts/repo_footprint.py"), "--check"]),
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
                    f"for `{oracle_cmd}`"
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
