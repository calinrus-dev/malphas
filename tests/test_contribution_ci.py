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

    def test_only_standalone_guides_and_closed_gates_can_omit_builds(self):
        docs = ["CONTRIBUTING.md", "docs/WORKBENCH.md", "bench/checks/test.md", ".github/PULL_REQUEST_TEMPLATE.md"]
        self.assertEqual(scope(docs), "docs")
        self.assertEqual(scope([]), "full")
        for path in ["README.md", "CHANGELOG.md", "docs/maturity.json", "scripts/check_docs.py",
                     "scripts/symbol_reach.py", "scripts/reach_exceptions.json", "tests/test_check_invariants.py"]:
            with self.subTest(gate_path=path):
                self.assertEqual(scope([path, *docs]), "gates")
        for path in ["sdk/README.md", ".github/workflows/ci.yml", "docs/code.py", "packages/main.mojo",
                     "tests/test.py", "docs/guide.md\nother", "pixi.lock", "scripts/check_ci.py",
                     "scripts/build_core.py"]:
            with self.subTest(path=path):
                self.assertEqual(scope([path, *docs]), "full")

    def test_diff_uses_the_tested_parent_when_the_event_base_lags(self):
        pr = {"head": {"sha": "feature"}, "base": {"sha": "older", "ref": "main"}}
        with tempfile.TemporaryDirectory() as directory:
            event = Path(directory) / "event.json"
            event.write_text(json.dumps({"pull_request": pr}))
            with patch.dict(os.environ, GITHUB_EVENT_PATH=str(event), GITHUB_SHA="merge"), \
                    patch.object(sys, "argv", ["check_ci", "scope"]):
                with patch.object(subprocess, "check_output", side_effect=["merge base feature\n", b"docs/CI.md\0"]) as git:
                    with patch("builtins.print") as output:
                        self.assertEqual(check_ci.main(), 0)
                    output.assert_called_once_with("scope=docs")
                    self.assertEqual(git.call_args.args[0][-2:], ["base", "HEAD"])
                for checkout in ("merge base stale", "wrong base feature", "nonmerge base"):
                    with patch.object(subprocess, "check_output", return_value=checkout):
                        with self.assertRaises(ValueError):
                            check_ci.main()

    def test_docs_and_gates_require_explicit_skips_and_successful_preflight(self):
        skipped = dict.fromkeys(TARGETS, "skipped")
        skipped["contributions"] = "success"
        self.assertFalse(failures("docs", skipped, self.revision, self.revision))
        self.assertFalse(failures("gates", skipped, self.revision, self.revision))
        self.assertTrue(failures("full", skipped, self.revision, self.revision))
        self.assertTrue(failures("", skipped, self.revision, self.revision))
        skipped["contributions"] = "failure"
        self.assertTrue(failures("docs", skipped, self.revision, self.revision))
        self.assertTrue(failures("gates", skipped, self.revision, self.revision))

    def test_success_only_for_the_current_head_and_base(self):
        jobs = dict.fromkeys((*TARGETS, "contributions"), "success")
        self.assertFalse(failures("full", jobs, self.revision, self.revision))
        for index in range(3):
            current = list(self.revision)
            current[index] = "changed"
            self.assertTrue(failures("full", jobs, self.revision, tuple(current)))

    def test_a_native_oracle_must_succeed_in_any_scope(self):
        for kind, builds in (("full", "success"), ("gates", "skipped")):
            jobs = {**dict.fromkeys(TARGETS, builds), "contributions": "success", "pr-oracle": "skipped"}
            self.assertFalse(failures(kind, jobs, self.revision, self.revision, "none"))
            self.assertTrue(failures(kind, jobs, self.revision, self.revision, "native"))
            self.assertFalse(failures(kind, {**jobs, "pr-oracle": "success"}, self.revision, self.revision, "native"))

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
