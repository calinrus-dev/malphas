#!/usr/bin/env python3
"""Select the verification scope and check a pull request's results at the tested revision."""

import json
import os
import subprocess
import sys
from pathlib import Path

TARGETS = (
    "verify-abi-and-gates",
    "verify-mojo-tests",
    "verify-mojo-shaders-and-dist",
    "verify-win64-pal",
)
GUIDES = {"AGENTS.md", "CONTRIBUTING.md", "SECURITY.md", ".github/PULL_REQUEST_TEMPLATE.md"}


def scope(paths: list[str]) -> str:
    # Both engine and SDK archives ship their respective README.
    if paths and all(p in GUIDES or (p.startswith(("docs/", "bench/")) and p.endswith(".md")) for p in paths):
        return "docs"
    return "full"


def changed_paths(base: str) -> list[str]:
    """Compare the synthetic merge to its first parent, including both sides of renames."""
    diff = subprocess.check_output(["git", "diff", "--no-renames", "--name-only", "-z", base, "HEAD"])
    return [os.fsdecode(p) for p in diff.split(b"\0") if p]


def tested_revision(pr: dict, merge: str) -> tuple[str, str, str]:
    """Use the actual parents of the Actions checkout, even when the event records an older base."""
    checkout, base, head = subprocess.check_output(
        ["git", "rev-list", "--parents", "-1", "HEAD"], text=True
    ).split()
    if checkout != merge or head != pr["head"]["sha"]:
        raise ValueError("Checked out merge or PR head differs from the event")
    return head, base, pr["base"]["ref"]


def live_revision(pr: dict) -> tuple[str, str, str]:
    # The PR's recorded baseRefOid can lag behind the branch after another merge.
    target = (pr["baseRef"] or {}).get("target")
    return pr["headRefOid"], target["oid"] if target else "", pr["baseRefName"]


def failures(kind: str, jobs: dict[str, str], expected: tuple, current: tuple) -> list[str]:
    errors = []
    if expected != current:
        errors.append("The PR head or base changed. Test the current merge before review.")
    if kind not in {"docs", "full"}:
        errors.append("Missing or unknown verification scope")
    required = {"contributions": "success"}
    required.update(dict.fromkeys(TARGETS, "skipped" if kind == "docs" else "success"))
    for job, result in required.items():
        actual = jobs.get(job, "missing")
        if actual != result:
            errors.append(f"{job} returned {actual}, expected {result}")
    return errors


def main() -> int:
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    pr = event.get("pull_request")
    merge = os.environ["GITHUB_SHA"]
    expected = tested_revision(pr, merge) if pr else (merge, "", "")
    if sys.argv[1:] == ["scope"]:
        kind = scope(changed_paths(expected[1])) if pr else "full"
        print(f"scope={kind}")
        return 0
    if sys.argv[1:] != ["report"]:
        raise SystemExit("Usage: check_ci.py scope | report")

    needs = json.loads(os.environ["JOB_RESULTS"])
    jobs = {key: value["result"] for key, value in needs.items()}
    kind = needs["contributions"]["outputs"].get("scope", "")
    current = live_revision(json.load(sys.stdin)) if pr else expected
    errors = failures(kind, jobs, expected, current)
    run = f"{os.environ['GITHUB_SERVER_URL']}/{os.environ['GITHUB_REPOSITORY']}/actions/runs/{os.environ['GITHUB_RUN_ID']}"
    lines = [
        f"## Revision check · {kind or 'unknown'}",
        f"Tested commit `{merge}`", "",
    ]
    if pr:
        lines.extend([f"PR head `{expected[0]}` · base `{expected[1]}`", ""])
        if expected[1] != pr["base"]["sha"]:
            lines.extend([f"Event recorded `{pr['base']['sha']}`. Checked the tested base against the live branch.", ""])
    lines += ["| Check | Result |", "| --- | --- |"]
    lines.extend(f"| [`{name}`]({run}) | {result} |" for name, result in jobs.items())
    lines.extend(["", *errors])
    report = "\n".join(lines)
    print(report)
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a", encoding="utf-8") as out:
        print(report, file=out)
    return int(bool(errors))


if __name__ == "__main__":
    sys.exit(main())
