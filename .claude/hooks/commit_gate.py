#!/usr/bin/env python3
"""Claude Code PreToolUse hook: block a `git commit` that would leak data or fail the static CI gates."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(os.environ.get("CLAUDE_PROJECT_DIR") or Path(__file__).resolve().parents[2])
COMMIT_RE = re.compile(r"\bgit\b(?:\s+-{1,2}\S+(?:\s+[^\s-]\S*)?)*\s+commit\b")
STAGE_RE = re.compile(r"\bgit\b[^;&|\n]*\s(?:add|stage)\b")
STAGE_ALL_RE = re.compile(r"(?:^|\s)(?:--all\b|-[b-zA-Z]*a)")
ATTRIBUTION_RE = re.compile(r"co-authored-by:|generated with\b.*claude|claude-session:", re.I)


def run(*cmd: str) -> tuple[int, str]:
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, errors="replace")
    return res.returncode, (res.stdout + res.stderr).strip()


def main() -> int:
    command = json.load(sys.stdin).get("tool_input", {}).get("command", "")
    match = COMMIT_RE.search(command)
    if match is None:
        return 0
    if STAGE_RE.search(command[: match.start()]):
        print("Commit blocked. Run `git add` as its own command so this gate can inspect what is staged.", file=sys.stderr)
        return 2
    problems: list[str] = []
    notes: list[str] = []
    if ATTRIBUTION_RE.search(command[match.end() :]):
        problems.append("Remove `Co-Authored-By:` or Claude attribution trailers from the commit message.")
    # `git commit -a` stages at commit time, so its changes are only visible in the diff against HEAD.
    diff_args = ["HEAD"] if STAGE_ALL_RE.search(command[match.end() :]) else ["--cached"]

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

    added = [ln for ln in run("git", "diff", *diff_args, "-U0", "--no-color")[1].splitlines() if ln.startswith("+")]
    if any(str(Path.home()) in ln for ln in added):
        problems.append("Added lines contain your home directory path. Use a relative path or an environment variable.")

    for script, args in (("check_hygiene.py", []), ("repo_footprint.py", ["--check"]), ("update_status_charts.py", ["--check"])):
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
