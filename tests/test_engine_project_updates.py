"""Exercise engine updates against local Git fixtures without contacting GitHub."""

import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import update


def git(repo, *args):
    return subprocess.check_output(
        ["git", "-c", "user.name=Test", "-c", "user.email=test@example.org",
         "-c", "commit.gpgSign=false", "-c", "tag.gpgSign=false", *args],
        cwd=repo, text=True, stderr=subprocess.PIPE,
    ).strip()


class EngineUpdate(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.source = Path(temp.name) / "release source"
        self.root = Path(temp.name) / "local engine"
        self.source.mkdir()
        git(self.source, "init", "-b", "main")
        self.base = self.commit(self.source, "base")
        git(self.source, "clone", "--no-local", ".", str(self.root))
        self.tip = self.commit(self.source, "incoming")
        git(self.source, "tag", "-a", "v1.0.0", "-m", "stable")
        self.enterContext(patch.multiple(update, ROOT=self.root, UPSTREAM=str(self.source)))
        self.enterContext(patch.dict(os.environ, MALPHAS_OFFLINE="0"))
        self.release = self.enterContext(patch.object(update, "latest_release", return_value="v1.0.0"))

    def commit(self, repo, text):
        (repo / "file").write_text(text)
        git(repo, "add", "file")
        git(repo, "commit", "-m", text)
        return git(repo, "rev-parse", "HEAD")

    def test_release_plan_does_not_fetch_and_apply_is_idempotent(self):
        plan = update.engine("stable", False)
        self.assertEqual((plan["status"], plan["target"]), ("available", self.tip))
        self.assertFalse((self.root / ".git/FETCH_HEAD").exists())
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), self.base)
        self.assertEqual(update.engine("stable", True)["status"], "updated")
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), self.tip)
        self.assertEqual(update.engine("stable", True)["status"], "current")
        self.commit(self.root, "ahead")
        self.assertEqual(update.engine("stable", False)["status"], "current")
        self.assertEqual(update.engine("main", True)["status"], "manual")

    def test_absent_release_never_falls_back_to_main(self):
        self.release.return_value = None
        self.assertEqual(update.engine("stable", True)["status"], "manual")
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), self.base)
        self.assertEqual(update.engine("main", True)["status"], "updated")
        self.release.assert_called_once()

    def test_local_changes_and_topic_branch(self):
        for name in ("local", "file"):
            path = self.root / name
            path.write_text("custom")
            self.assertEqual(update.engine("main", True)["status"], "manual")
            self.assertEqual(path.read_text(), "custom")
            path.unlink()
        git(self.root, "restore", "file")
        git(self.root, "switch", "-c", "topic")
        self.assertEqual(update.engine("stable", True)["status"], "manual")
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), self.base)

    def test_divergence_and_changed_target(self):
        with patch.object(update, "remote_commit", return_value="a" * 40):
            self.assertEqual(update.engine("main", True)["status"], "manual")
        local = self.commit(self.root, "my work")
        self.assertEqual(update.engine("main", True)["status"], "manual")
        self.assertEqual(git(self.root, "rev-parse", "HEAD"), local)

    def test_offline_never_checks_release(self):
        with patch.dict(os.environ, MALPHAS_OFFLINE="1"), self.assertRaisesRegex(ValueError, "Offline"):
            update.engine("stable", False)
        self.release.assert_not_called()


class Publication(unittest.TestCase):
    def test_only_supported_release_names(self):
        for name in ("1.2.3", "v1.2.3", "v1.0.0-alpha", "main"):
            payload = io.BytesIO(json.dumps({"tag_name": name}).encode())
            with patch("urllib.request.urlopen", return_value=payload):
                if name.endswith("3"):
                    self.assertEqual(update.latest_release(), name)
                else:
                    with self.assertRaises(ValueError):
                        update.latest_release()

    def test_distinguish_missing_release_from_service_errors(self):
        for status in (404, 403, 503):
            error = HTTPError(update.RELEASE, status, "test", {}, None)
            with patch("urllib.request.urlopen", side_effect=error):
                if status == 404:
                    self.assertIsNone(update.latest_release())
                else:
                    with self.assertRaises(HTTPError):
                        update.latest_release()
