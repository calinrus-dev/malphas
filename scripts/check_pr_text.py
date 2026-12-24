#!/usr/bin/env python3
"""Check PR titles, PR bodies, commit messages, and diff comments for prose and trailer hygiene."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

# Split words that scripts/check_hygiene.py scans across scripts/ so this file never trips it.
FORBIDDEN_TRAILERS = re.compile(
    r"^\s*(?:co-authored-by:|claude-session:|"
    r"signed-off-by:\s*.*(?:claude|anthropic|gemini|openai|chatgpt|codex))|"
    r"generated (?:with|by) \[?(?:claude(?: code)?|gemini|chatgpt|codex|openai|anthropic)\]?|"
    r"https?://claude\.(?:ai/code|com/claude-code)\b",
    re.I,
)
FANCY_UNICODE = re.compile(
    r"[\u2014\u2013\u2018\u2019\u201c\u201d\u2022\u2026\u2190-\u21ff\u2248\u2264\u2265"
    r"\u2705\u2728\u274c\U0001F300-\U0001FAFF]"
)
BOLD_BULLET = re.compile(r"^\s*(?:[-*]|\d+\.)\s+\*\*[^*]+\*\*[.:]?")
INVENTED_HEADING = re.compile(
    r"^\s*#{1,4}\s+(?:key changes|summary of changes|benefits|conclusion)\s*$",
    re.I,
)
VAGUE_AI = re.compile(
    r"^\s*(?:(?:ai(?:\s+disclosure)?|assisted-by)\s*:\s*)?"
    r"(?:gemini|claude|gpt|chatgpt|openai|anthropic|llm|ai)\s*\.?\s*$",
    re.I,
)
AI_BOILERPLATE = re.compile(
    r"\b(?:"
    r"written by an ai(?: agent)?|"
    r"reviewed every line manually|"
    r"used for benchmarks and reviewed"
    r")\b",
    re.I,
)
CANNED_PHRASES = re.compile(
    r"\b(?:"
    r"happy to iterate|hopefully this helps|hope this helps|"
    r"feel free to let me know|let me know if you'd like|i'd be happy to|"
    r"thanks? (?:you )?for the (?:great|thorough|awesome|detailed|thoughtful) review|"
    r"great (?:catch|refactor|work)!|"
    r"in summary,|overall, this|this ensures that|not only .{1,40} but also|"
    r"it(?:'s| is) worth noting|worth noting that|let's break down|delve into|"
    + r"bat" + r"tle-tes" + r"ted|"
    + r"produc" + r"tion-gr" + r"ade|"
    + r"enter" + r"prise-gr" + r"ade|"
    + r"world-cl" + r"ass|"
    + r"zero-compro" + r"mise|"
    + r"pro" + r"be-certi" + r"fied|"
    + r"evid" + r"ence-certi" + r"fied"
    + r")\b",
    re.I,
)
TITLE_BUZZWORDS = re.compile(r"\b(?:comprehensive|seamless|streamline|robust)\b", re.I)
DIFF_COMMENT_PREFIX = re.compile(r"^\+\s*(?://|#|/\*|\*|<!--|--)")


def check_text(text: str, *, mode: str = "pr") -> list[str]:
    issues: list[str] = []
    in_fence = False
    bold_bullets: list[int] = []

    for lineno, raw in enumerate(text.splitlines(), 1):
        stripped = raw.strip()
        if stripped.startswith("```") or stripped.startswith("~~~"):
            in_fence = not in_fence
            continue
        if in_fence:
            continue

        line = raw
        if mode == "diff":
            if not raw.startswith("+") or raw.startswith("+++"):
                continue
            if not DIFF_COMMENT_PREFIX.match(raw):
                continue
            line = raw[1:]

        if FORBIDDEN_TRAILERS.search(line):
            issues.append(f"L{lineno}: forbidden AI trailer, footer, or session URL")

        m_uni = FANCY_UNICODE.search(line)
        if m_uni:
            ch = m_uni.group(0)
            issues.append(f"L{lineno}: non-ASCII punctuation or emoji U+{ord(ch):04X}")

        if mode in ("pr", "review", "commit") and BOLD_BULLET.match(line):
            bold_bullets.append(lineno)

        if mode in ("pr", "review") and INVENTED_HEADING.match(line):
            issues.append(f"L{lineno}: generic LLM heading {stripped!r}")

        m_canned = CANNED_PHRASES.search(line)
        if m_canned:
            issues.append(f"L{lineno}: LLM filler or buzzword {m_canned.group(0)!r}")

        if mode in ("pr", "commit") and VAGUE_AI.match(line):
            issues.append(f"L{lineno}: vague AI disclosure (name the exact model)")

        if mode == "pr" and AI_BOILERPLATE.search(line):
            issues.append(f"L{lineno}: boilerplate AI disclosure (keep one line with exact model)")

        if (mode == "title" or (mode == "commit" and lineno == 1)) and stripped:
            if stripped.endswith("."):
                issues.append(f"L{lineno}: trailing period in title/subject")
            m_buzz = TITLE_BUZZWORDS.search(stripped)
            if m_buzz:
                issues.append(f"L{lineno}: vague title buzzword {m_buzz.group(0)!r}")

    if len(bold_bullets) >= 2:
        lines = ", ".join(f"L{n}" for n in bold_bullets)
        issues.append(f"{lines}: bold-lead-in bullet stack (use plain prose or unbolded bullets)")

    return issues


def _git(*args: str, cwd: Path | None = None) -> str:
    res = subprocess.run(
        ["git", *args],
        cwd=cwd,
        capture_output=True,
        text=True,
        errors="replace",
    )
    if res.returncode != 0:
        return ""
    return res.stdout


def check_ci_event(event: dict, *, cwd: Path | None = None) -> list[str]:
    issues: list[str] = []
    pr = event.get("pull_request")
    if not pr:
        head_msg = _git("log", "-1", "--format=%B", "HEAD", cwd=cwd)
        for item in check_text(head_msg, mode="commit"):
            issues.append(f"commit HEAD: {item}")
        return issues

    title = pr.get("title") or ""
    body = pr.get("body") or ""
    for item in check_text(title, mode="title"):
        issues.append(f"PR title: {item}")
    for item in check_text(body, mode="pr"):
        issues.append(f"PR body: {item}")

    parents = _git("rev-list", "--parents", "-1", "HEAD", cwd=cwd).split()
    if len(parents) >= 3:
        base_sha, head_sha = parents[1], parents[2]
        diff_target = "HEAD"
    else:
        base_sha = (pr.get("base") or {}).get("sha", "")
        head_sha = (pr.get("head") or {}).get("sha", "")
        diff_target = head_sha

    if base_sha and head_sha:
        raw_commits = _git("log", "--no-merges", "--format=%h%x1f%B%x1e", f"{base_sha}..{head_sha}", cwd=cwd)
        for rec in raw_commits.split("\x1e"):
            if "\x1f" not in rec:
                continue
            sha, msg = rec.split("\x1f", 1)
            for item in check_text(msg, mode="commit"):
                issues.append(f"commit {sha.strip()}: {item}")

        diff = _git("diff", "-U0", "--no-color", base_sha, diff_target, cwd=cwd)
        for item in check_text(diff, mode="diff"):
            issues.append(f"diff comments: {item}")

    return issues


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", nargs="?", help="File to inspect (reads stdin if omitted)")
    parser.add_argument(
        "--mode",
        choices=("pr", "commit", "review", "diff", "title"),
        default="pr",
    )
    parser.add_argument(
        "--ci",
        action="store_true",
        help="Validate pull request title, body, commits, and diff comments from GITHUB_EVENT_PATH",
    )
    args = parser.parse_args()

    if args.ci:
        event_path = os.environ.get("GITHUB_EVENT_PATH")
        if not event_path or not Path(event_path).is_file():
            print("GITHUB_EVENT_PATH is missing; nothing to inspect.", file=sys.stderr)
            return 1
        event = json.loads(Path(event_path).read_text(encoding="utf-8"))
        issues = check_ci_event(event)
    else:
        text = Path(args.path).read_text(encoding="utf-8") if args.path else sys.stdin.read()
        issues = check_text(text, mode=args.mode)

    for issue in issues:
        print(issue, file=sys.stderr)
    return 1 if issues else 0


if __name__ == "__main__":
    raise SystemExit(main())
