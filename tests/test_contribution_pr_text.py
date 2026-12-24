"""Unit tests for PR, commit, and hook text hygiene checks."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import check_pr_text


class PrTextHygieneTests(unittest.TestCase):
    def test_clean_pr_title_commit_and_diff_pass(self):
        self.assertEqual(
            check_pr_text.check_text("perf(physics): optimize single-point contact solver", mode="title"),
            [],
        )
        pr = (
            "## Change\n\n"
            "Solve single-point contact tiles in world axes and assemble contacts in registers.\n\n"
            "## Verification\n\n"
            "- Linux x86-64: physics tests pass at -O0 and -O3.\n\n"
            "AI: Claude Opus 5.6\n"
        )
        self.assertEqual(check_pr_text.check_text(pr, mode="pr"), [])

        commit = (
            "fix(win32): support non-ASCII project paths\n\n"
            "Convert UTF-8 paths to UTF-16 before CreateFileW.\n\n"
            "Signed-off-by: Calin Rus <calin@example.com>\n"
        )
        self.assertEqual(check_pr_text.check_text(commit, mode="commit"), [])

        diff = (
            "+++ b/example.py\n"
            '+label = "non-ascii in string literal \u2014 allowed"\n'
            "+# Plain ASCII comment -> ok\n"
        )
        self.assertEqual(check_pr_text.check_text(diff, mode="diff"), [])

    def test_catches_trailers_unicode_headings_and_filler(self):
        bad_pr = (
            "## Key Changes\n\n"
            "1. **Solver fix:** Updated contacts \u2014 this ensures that spheres settle.\n"
            "2. **Layout fix:** Compact storage\u2026\n\n"
            "Hopefully this helps! It is worth noting this is "
            + "produc" + "tion-gr" + "ade.\n"
            "Written by an AI agent.\n"
            "https://claude.ai/code/session_42\n"
            "AI: Claude\n"
            "Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>\n"
        )
        joined = "\n".join(check_pr_text.check_text(bad_pr, mode="pr"))
        self.assertIn("generic LLM heading", joined)
        self.assertIn("U+2014", joined)
        self.assertIn("U+2026", joined)
        self.assertIn("bold-lead-in bullet stack", joined)
        self.assertIn("LLM filler or buzzword", joined)
        self.assertIn("boilerplate AI disclosure", joined)
        self.assertIn("vague AI disclosure", joined)
        self.assertIn("forbidden AI trailer", joined)

        bad_title = check_pr_text.check_text("feat(physics): comprehensive contact overhaul.", mode="title")
        self.assertEqual(len(bad_title), 2)
        self.assertIn("trailing period", bad_title[0])
        self.assertIn("vague title buzzword", bad_title[1])

        bad_diff = "+++ b/a.c\n+// Bad comment \u2192 arrow\n"
        diff_issues = check_pr_text.check_text(bad_diff, mode="diff")
        self.assertEqual(len(diff_issues), 1)
        self.assertIn("U+2192", diff_issues[0])

    def test_ci_event_checks_title_and_body(self):
        clean_event = {
            "pull_request": {
                "title": "fix(android): survive surface loss and report runtime errors",
                "body": "## Change\n\nRecreate swapchain after surface loss.\n\nAI: Gemini 4 Neon\n",
                "base": {"sha": ""},
                "head": {"sha": ""},
            }
        }
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(check_pr_text.check_ci_event(clean_event, cwd=Path(tmp)), [])

            bad_event = {
                "pull_request": {
                    "title": "fix(android): robust surface fix.",
                    "body": "## Change\n\nAI: Gemini\nCo-Authored-By: Claude <noreply@anthropic.com>\n",
                    "base": {"sha": ""},
                    "head": {"sha": ""},
                }
            }
            issues = "\n".join(check_pr_text.check_ci_event(bad_event, cwd=Path(tmp)))
            self.assertIn("PR title:", issues)
            self.assertIn("PR body:", issues)
            self.assertIn("vague AI disclosure", issues)
            self.assertIn("forbidden AI trailer", issues)

    def test_commit_gate_blocks_dirty_gh_pr_commands(self):
        hook = ROOT / ".claude/hooks/commit_gate.py"
        bad_payload = json.dumps({
            "tool_input": {
                "command": (
                    'gh pr create --title "fix(ecs): robust fix." '
                    '--body "Updated cache.\n\nAI: Claude\nCo-Authored-By: Claude <noreply@anthropic.com>"'
                )
            }
        })
        res = subprocess.run(
            [sys.executable, str(hook)],
            input=bad_payload,
            text=True,
            capture_output=True,
            cwd=ROOT,
        )
        self.assertEqual(res.returncode, 2)
        self.assertIn("PR command blocked", res.stderr)
        self.assertIn("trailing period", res.stderr)
        self.assertIn("vague AI disclosure", res.stderr)
        self.assertIn("forbidden AI trailer", res.stderr)

        good_payload = json.dumps({
            "tool_input": {
                "command": (
                    'gh pr create --title "fix(ecs): propagate world transforms" '
                    '--body "## Change\n\nPropagate transforms.\n\nAI: Claude Opus 5.6"'
                )
            }
        })
        res_ok = subprocess.run(
            [sys.executable, str(hook)],
            input=good_payload,
            text=True,
            capture_output=True,
            cwd=ROOT,
        )
        self.assertEqual(res_ok.returncode, 0, res_ok.stderr)


if __name__ == "__main__":
    unittest.main()
