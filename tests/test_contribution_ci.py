"""Contract tests for the CI scope and revision check."""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import check_ci
from check_ci import TARGETS, failures, scope


class ContributionCI(unittest.TestCase):
    revision = ("head", "base", "main")

    def test_only_standalone_guides_can_omit_builds(self):
        docs = ["CONTRIBUTING.md", "docs/WORKBENCH.md", "bench/checks/test.md", ".github/PULL_REQUEST_TEMPLATE.md"]
        self.assertEqual(scope(docs), "docs")
        self.assertEqual(scope([]), "full")
        for path in ["README.md", "sdk/README.md", ".github/workflows/ci.yml", "docs/code.py", "packages/main.mojo",
                     "tests/test.py", "docs/guide.md\nother", "pixi.lock", "scripts/check_docs.py"]:
            with self.subTest(path=path):
                self.assertEqual(scope([path, *docs]), "full")

    def test_event_uses_the_base_first_and_checks_both_parents(self):
        pr = {"head": {"sha": "feature"}, "base": {"sha": "base", "ref": "main"}}
        with tempfile.TemporaryDirectory() as directory:
            event = Path(directory) / "event.json"
            event.write_text(json.dumps({"pull_request": pr}))
            with patch.dict(os.environ, GITHUB_EVENT_PATH=str(event)), patch.object(sys, "argv", ["check_ci", "scope"]):
                with patch.object(subprocess, "check_output", side_effect=["base\nfeature\n", b"docs/CI.md\0"]) as git:
                    with patch("builtins.print") as output:
                        self.assertEqual(check_ci.main(), 0)
                    output.assert_called_once_with("scope=docs")
                    self.assertEqual(git.call_args.args[0][-2:], ["base", "HEAD"])
                with patch.object(subprocess, "check_output", return_value="base\nstale\n"):
                    with self.assertRaisesRegex(ValueError, "merge parents"):
                        check_ci.main()

    def test_docs_require_explicit_skips_and_successful_preflight(self):
        docs = dict.fromkeys(TARGETS, "skipped")
        docs["contributions"] = "success"
        self.assertFalse(failures("docs", docs, self.revision, self.revision))
        self.assertTrue(failures("full", docs, self.revision, self.revision))
        self.assertTrue(failures("", docs, self.revision, self.revision))
        docs["contributions"] = "failure"
        self.assertTrue(failures("docs", docs, self.revision, self.revision))

    def test_success_only_for_the_current_head_and_base(self):
        jobs = dict.fromkeys((*TARGETS, "contributions"), "success")
        self.assertFalse(failures("full", jobs, self.revision, self.revision))
        for index in range(3):
            current = list(self.revision)
            current[index] = "changed"
            self.assertTrue(failures("full", jobs, self.revision, tuple(current)))

    def test_read_the_destination_branch_even_when_the_pr_still_records_the_old_base(self):
        jobs = dict.fromkeys((*TARGETS, "contributions"), "success")
        pr = {"headRefOid": "head", "baseRefName": "main", "baseRefOid": "base"}
        for ref, rejected in [({"target": {"oid": "base"}}, False), ({"target": {"oid": "new"}}, True), (None, True)]:
            with self.subTest(ref=ref):
                current = check_ci.live_revision({**pr, "baseRef": ref})
                self.assertEqual(bool(failures("full", jobs, self.revision, current)), rejected)

    def test_incomplete_or_renamed_checks_block_promotion(self):
        jobs = dict.fromkeys((*TARGETS, "contributions"), "success")
        for name in list(jobs):
            for result in ["failure", "cancelled", "skipped", "pending"]:
                errors = failures("full", {**jobs, name: result}, self.revision, self.revision)
                self.assertIn(result, errors[0])
            renamed = jobs.copy()
            renamed["replacement"] = renamed.pop(name)
            self.assertIn("missing", failures("full", renamed, self.revision, self.revision)[0])
