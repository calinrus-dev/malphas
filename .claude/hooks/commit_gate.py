#!/usr/bin/env python3
"""Claude Code PreToolUse hook: block `git commit` or `gh pr` commands that leak data or fail hygiene gates."""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(os.environ.get("CLAUDE_PROJECT_DIR") or Path(__file__).resolve().parents[2])
sys.path.insert(0, str(ROOT / "scripts"))
from check_pr_text import check_text

COMMIT_RE = re.compile(r"\bgit\b(?:\s+-{1,2}\S+(?:\s+[^\s-]\S*)?)*\s+commit\b")
GH_PR_RE = re.compile(r"\bgh\b(?:\s+-{1,2}\S+(?:\s+[^\s-]\S*)?)*\s+pr\s+(?:create|edit)\b")
STAGE_RE = re.compile(r"\bgit\b[^;&|\n]*\s(?:add|stage)\b")
STAGE_ALL_RE = re.compile(r"(?:^|\s)(?:--all\b|-[b-zA-Z]*a)")
ATTRIBUTION_RE = re.compile(r"co-authored-by:|generated with\b.*claude|claude-session:", re.I)


def run(*cmd: str) -> tuple[int, str]:
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, errors="replace")
    return res.returncode, (res.stdout + res.stderr).strip()


def _extract_flag_values(command: str, flags: tuple[str, ...]) -> list[str]:
    try:
        tokens = shlex.split(command)
    except ValueError:
        return []
    values: list[str] = []
    i = 0
    while i < len(tokens):
        tok = tokens[i]
        matched = False
        for flag in flags:
            if tok == flag and i + 1 < len(tokens):
                values.append(tokens[i + 1])
                i += 2
                matched = True
                break
            if flag.startswith("--") and tok.startswith(flag + "="):
                values.append(tok.split("=", 1)[1])
                i += 1
                matched = True
                break
        if not matched:
            i += 1
    return values


def _check_gh_pr(command: str) -> int:
    problems: list[str] = []
    for title in _extract_flag_values(command, ("-t", "--title")):
        for item in check_text(title, mode="title"):
            problems.append(f"PR title: {item}")
    for body in _extract_flag_values(command, ("-b", "--body")):
        for item in check_text(body, mode="pr"):
            problems.append(f"PR body: {item}")
    for body_file in _extract_flag_values(command, ("-F", "--body-file")):
        if body_file == "-":
            continue
        p = Path(body_file)
        if not p.is_absolute():
            p = ROOT / p
        if p.is_file():
            for item in check_text(p.read_text(encoding="utf-8", errors="replace"), mode="pr"):
                problems.append(f"PR body ({body_file}): {item}")
    if ATTRIBUTION_RE.search(command):
        problems.append("Remove `Co-Authored-By:` or Claude attribution trailers from the PR command.")
    if problems:
        print("PR command blocked.\n\n" + "\n".join(problems), file=sys.stderr)
        return 2
    return 0


def main() -> int:
    command = json.load(sys.stdin).get("tool_input", {}).get("command", "")
    if GH_PR_RE.search(command):
        rc = _check_gh_pr(command)
        if rc != 0:
            return rc

    match = COMMIT_RE.search(command)
    if match is None:
        return 0
    if STAGE_RE.search(command[: match.start()]):
        print("Commit blocked. Run `git add` as its own command so this gate can inspect what is staged.", file=sys.stderr)
        return 2
    problems: list[str] = []
    notes: list[str] = []
    tail = command[match.end() :]
    if ATTRIBUTION_RE.search(tail):
        problems.append("Remove `Co-Authored-By:` or Claude attribution trailers from the commit message.")

    commit_msgs = _extract_flag_values(tail, ("-m", "--message"))
    if commit_msgs:
        full_msg = "\n\n".join(commit_msgs)
        for item in check_text(full_msg, mode="commit"):
            problems.append(f"commit message: {item}")
    for msg_file in _extract_flag_values(tail, ("-F", "--file")):
        if msg_file == "-":
            continue
        p = Path(msg_file)
        if not p.is_absolute():
            p = ROOT / p
        if p.is_file():
            for item in check_text(p.read_text(encoding="utf-8", errors="replace"), mode="commit"):
                problems.append(f"commit message ({msg_file}): {item}")

    # `git commit -a` stages at commit time, so its changes are only visible in the diff against HEAD.
    diff_args = ["HEAD"] if STAGE_ALL_RE.search(tail) else ["--cached"]

    if shutil.which("gitleaks"):
        scans = [["--staged"]] + ([["--pre-commit"]] if diff_args == ["HEAD"] else [])
        for scan in scans:
            code, out = run("gitleaks", "git", *scan, "--redact", "--no-banner", "--verbose")
            if code:
                problems.append(f"gitleaks {scan[0]}:\n{out[-2000:]}")
    else:
        notes.append("gitleaks is not installed, so staged changes were not scanned for secrets.")

    code, out = run("git", "diff", *diff_args, "--check")
    if code:
        problems.append(f"git diff --check:\n{out[-1500:]}")

    diff_text = run("git", "diff", *diff_args, "-U0", "--no-color")[1]
    added = [ln for ln in diff_text.splitlines() if ln.startswith("+")]
    if any(str(Path.home()) in ln for ln in added):
        problems.append("Added lines contain your home directory path. Use a relative path or an environment variable.")

    for item in check_text(diff_text, mode="diff"):
        problems.append(f"diff comments: {item}")

    for script, args in (("check_hygiene.py", []), ("check_invariants.py", []), ("repo_footprint.py", ["--check"]), ("update_status_charts.py", ["--check"])):
        code, out = run(sys.executable, f"scripts/{script}", *args)
        if code:
            failures = [ln for ln in out.splitlines() if "FAIL" in ln or "drift" in ln.lower()] or out.splitlines()[-8:]
            problems.append(f"scripts/{script}:\n" + "\n".join(failures[:12]))

    if problems:
        print("Commit blocked.\n\n" + "\n\n".join(problems), file=sys.stderr)
        return 2
    if notes:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": " ".join(notes)}}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
