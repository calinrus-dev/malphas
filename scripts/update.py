"""Check the upstream engine or update a project's starter systems from this checkout."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import urllib.error
import urllib.request

from project_update import update_project


ROOT = Path(__file__).resolve().parents[1]
UPSTREAM = "https://github.com/calinrus-dev/malphas-engine.git"
RELEASE = "https://api.github.com/repos/calinrus-dev/malphas-engine/releases/latest"


def latest_release() -> str | None:
    try:
        with urllib.request.urlopen(RELEASE, timeout=6) as response:
            data = json.load(response)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise
    label = data.get("tag_name") if isinstance(data, dict) else None
    if not isinstance(label, str) or not re.fullmatch(r"v?[0-9]+\.[0-9]+\.[0-9]+", label):
        raise ValueError("Check the published release manually. Expected an X.Y.Z or vX.Y.Z tag.")
    return label


def git(*args: str, timeout: int = 15) -> str:
    job = subprocess.run(["git", "--no-optional-locks", *args], cwd=ROOT, timeout=timeout,
                         env={**os.environ, "GIT_TERMINAL_PROMPT": "0"},
                         capture_output=True, text=True, errors="replace")
    if job.returncode:
        raise ValueError(f"Git {args[0]} failed. Check the checkout, network and upstream revision.")
    return job.stdout.strip()


def remote_commit(ref: str) -> str:
    # Annotated tags resolve to their peeled commit, lightweight tags directly to the target.
    rows = git("ls-remote", UPSTREAM, ref, ref + "^{}", timeout=8)
    refs = {name: oid for oid, name in (row.split("\t") for row in rows.splitlines())}
    oid = refs.get(ref + "^{}", refs.get(ref, ""))
    if not re.fullmatch(r"[a-f0-9]{40}", oid):
        raise ValueError(f"Missing commit for {ref}. Retry after publication finishes.")
    return oid


def blockers(head: str) -> list[str]:
    reasons = []
    if git("branch", "--show-current") != "main":
        reasons.append("Use a separate clean main checkout. Keep your PR or detached checkout intact.")
    if git("rev-parse", "HEAD") != head:
        reasons.append("The checkout moved. Check again before applying.")
    if git("status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none"):
        reasons.append("Local files or dependencies changed. Inspect git status and preserve your work first.")
    for name in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-apply", "rebase-merge", "BISECT_LOG"):
        if (ROOT / git("rev-parse", "--git-path", name)).exists():
            reasons.append("Finish the Git operation in progress, then check again.")
            break
    return reasons


def engine(channel: str, apply: bool) -> dict:
    if os.environ.get("MALPHAS_OFFLINE") == "1":
        raise ValueError("Offline mode. Unset MALPHAS_OFFLINE to check the engine.")
    if not (ROOT / ".git").exists() or Path(git("rev-parse", "--show-toplevel")) != ROOT:
        raise ValueError("Engine updates require a Git checkout. Use a fresh clone.")
    head = git("rev-parse", "HEAD")
    label = latest_release() if channel == "stable" else "main"
    result = {"current": head[:12], "latest": label, "status": "manual", "changes": [], "warnings": []}
    warnings = result["warnings"]
    if label is None:
        warnings.append("No stable release found. Use --channel main to check development builds.")
        return result

    ref = "refs/heads/main" if channel == "main" else "refs/tags/" + label
    target = remote_commit(ref)
    result["target"] = target
    if channel == "main":
        result["latest"] = target[:12]
    # A checkout ahead of the published release needs no downgrade.
    includes_target = subprocess.run(
        ["git", "merge-base", "--is-ancestor", target, head], cwd=ROOT, timeout=15,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ).returncode == 0
    if head == target or (channel == "stable" and includes_target):
        result["status"] = "current"
        return result
    if includes_target:
        warnings.append("Local main is ahead of upstream. Review the extra commits manually.")
        return result
    result["changes"] = [f"Engine {head[:12]} -> {label} ({target[:12]})"]
    warnings.extend(blockers(head))
    if warnings:
        return result

    # A check never fetches objects. An apply rechecks the selected target and local state.
    if not apply:
        result["status"] = "available"
        return result
    git("fetch", "--no-tags", "--no-recurse-submodules", UPSTREAM, ref, timeout=180)
    if git("rev-parse", "FETCH_HEAD^{commit}") != target:
        warnings.append("Upstream changed while fetching. Check again.")
        return result
    if git("rev-list", "--max-count=1", target + ".." + head):
        warnings.append("Local history is ahead or diverged. Compare commits or use a new clone.")
        return result
    if git("diff", "--name-only", head, target, "--", ".gitmodules"):
        warnings.append("Dependency sources changed. Review .gitmodules and use a fresh clone.")
        return result
    warnings.extend(blockers(head))
    if warnings:
        return result
    git("merge", "--ff-only", "--no-overwrite-ignore", target, timeout=120)
    result["current"] = target[:12]
    try:
        git("submodule", "update", "--init", "--recursive", "--checkout", timeout=300)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        warnings.append("Engine advanced. Check git submodule status and finish git submodule update --init --recursive.")
        return result
    result["status"] = "updated"
    warnings.append("Rebuild with the locked environment before reopening Workbench. See docs/UPDATE.md.")
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--channel", choices=("stable", "main"), help="engine source, default stable")
    source.add_argument("--project", type=Path, help="check a project against the local template, offline")
    parser.add_argument("--apply", action="store_true", help="apply safe changes, otherwise only print a plan")
    parser.add_argument("--json", action="store_true", help="emit one machine-readable result")
    args = parser.parse_args()
    try:
        if args.project is not None:
            result = update_project(args.project, args.apply)
        else:
            result = engine(args.channel or "stable", args.apply)
    except (ValueError, OSError, subprocess.TimeoutExpired) as error:
        result = {"status": "error", "warnings": [str(error)], "changes": []}
    if args.json:
        print(json.dumps(result))
    else:
        print(result["status"].upper(), result.get("current", ""), result.get("latest") or "")
        for change in result["changes"]:
            print("  " + change)
        for warning in result["warnings"]:
            print("  Warning: " + warning)
        if "backup" in result:
            print("  Backup:", result["backup"])
        if result["status"] == "available":
            print("Review the plan, then repeat with --apply.")
        if args.project is None:
            print("Engine updates require a fast-forward.")
    return int(result["status"] == "error" or (args.apply and result["status"] == "manual"))


if __name__ == "__main__":
    sys.exit(main())
