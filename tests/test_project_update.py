"""Update a generated project against an independent copy of the engine template."""

import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import new_project
from project_update import VOXEL_INIT, update_project


GAME = "systems/gameplay.mojo"
INIT = "systems/__init__.mojo"
BASELINE = ".malphas-template.json"


def snapshot(folder):
    return {path.relative_to(folder).as_posix(): path.read_bytes() if path.is_file() else None
            for path in folder.rglob("*")}


class ProjectUpdate(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.template = shutil.copytree(new_project.TEMPLATE, root / "template")
        self.enterContext(patch("project_update.TEMPLATE", self.template))
        self.game = root / "Arcade Café"
        new_project.create_project(self.game)

    def manual(self, reason):
        before = snapshot(self.game)
        for apply in (False, True):
            result = update_project(self.game, apply)
            self.assertEqual((result["status"], result["changes"]), ("manual", []))
            self.assertIn(reason, " ".join(result["warnings"]))
            self.assertEqual(snapshot(self.game), before)

    def test_preview_apply_and_restore(self):
        self.assertEqual(update_project(self.game), {"status": "current", "warnings": [], "changes": []})
        (self.game / "main.mscene").write_bytes(b"edited scene")
        (self.game / "assets/music.wav").write_bytes(b"music")
        (self.game / "systems/player.mojo").write_bytes(b"custom")
        manifest = self.game / "malphas.project"
        manifest.write_text("# custom\n" + manifest.read_text().replace("1280", "800"))
        (self.template / GAME).write_bytes(b"updated controls")
        before = snapshot(self.game)
        plan = update_project(self.game)
        self.assertEqual((plan["status"], plan["changes"]), ("available", [GAME, BASELINE]))
        self.assertEqual(snapshot(self.game), before)
        result = update_project(self.game, apply=True)
        self.assertEqual(result["status"], "updated")
        self.assertEqual((self.game / GAME).read_bytes(), b"updated controls")
        after = snapshot(self.game)
        for name in before.keys() - set(plan["changes"]):
            self.assertEqual(after[name], before[name])
        backup = Path(result["backup"])
        for name in plan["changes"]:
            self.assertEqual((backup / name).read_bytes(), before[name])
        self.assertEqual(update_project(self.game, apply=True)["status"], "current")
        self.assertEqual(snapshot(self.game), after)
        shutil.copytree(backup, self.game, dirs_exist_ok=True)
        self.assertEqual(update_project(self.game), plan)

    def test_local_edit_is_preserved_across_updates(self):
        (self.game / GAME).write_bytes(b"my controls")
        (self.template / INIT).write_bytes(b"updated exports")
        result = update_project(self.game, apply=True)
        self.assertEqual(result["changes"], [INIT, BASELINE])
        self.assertIn(GAME, " ".join(result["warnings"]))
        self.assertEqual((self.game / GAME).read_bytes(), b"my controls")
        (self.template / GAME).write_bytes(b"new controls")
        (self.template / INIT).write_bytes(b"another update")
        self.manual(GAME)

    def test_matching_manual_merge_advances_only_the_baseline(self):
        for root in (self.game, self.template):
            (root / GAME).write_bytes(b"merged")
        result = update_project(self.game, apply=True)
        self.assertEqual(result["changes"], [BASELINE])
        self.assertEqual(update_project(self.game)["status"], "current")

    def test_other_templates_update_from_their_own_files(self):
        self.game = self.game.with_name("third-person")
        new_project.create_project(self.game, "third-person")
        self.assertEqual(update_project(self.game)["status"], "current")
        record = self.game / BASELINE  # Older projects did not name their template.
        record.write_bytes(new_project.template_baseline(json.loads(record.read_bytes())["files"]))
        with patch.object(new_project, "THIRD_PERSON_GAMEPLAY", "updated controls"):
            self.assertEqual(update_project(self.game, apply=True)["changes"], [GAME, BASELINE])
            self.assertEqual((self.game / GAME).read_bytes(), b"updated controls")
            self.assertEqual(update_project(self.game)["status"], "current")

    def test_a_project_of_the_retired_voxel_template_keeps_its_systems(self):
        record = self.game / BASELINE
        hashes = json.loads(record.read_bytes())["files"] | {INIT: VOXEL_INIT}
        for template in ("voxel", "blank"):  # The records of v0.1 look like those of `blank`, without a name.
            with self.subTest(template=template):
                record.write_bytes(new_project.template_baseline(hashes, template))
                self.manual("voxel")

    def test_legacy_and_invalid_records(self):
        record = self.game / BASELINE
        record.unlink()
        self.manual(BASELINE)
        for data in ("{", '{"schema":2}', '{"schema":1,"files":{"main.mscene":"invalid"}}'):
            with self.subTest(data=data):
                record.write_text(data)
                self.manual(BASELINE)

    def test_layout_and_schema(self):
        manifest = self.game / "malphas.project"
        data = manifest.read_text()
        manifest.write_text(data.replace("schema=1", "schema=2"))
        self.manual("schema")
        manifest.write_text(data.replace("systems=systems", "systems=game"))
        self.manual("layout")
        for invalid in ("", data + "width=200\n", data.replace("720", "0"), data.replace("main", "CON")):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                manifest.write_text(invalid)
                update_project(self.game, apply=True)

    def test_missing_and_linked_sources(self):
        local = self.game / GAME
        local.unlink()
        self.manual(GAME)
        local.symlink_to(self.template / GAME)
        self.manual(GAME)
        local.unlink()
        systems = self.game / "systems"
        systems.rename(self.game / "other")
        systems.symlink_to(self.template / "systems", target_is_directory=True)
        self.manual("link")

    def test_edit_during_application_is_not_overwritten(self):
        before = snapshot(self.game)
        for name in (GAME, INIT):
            (self.template / name).write_bytes(b"incoming")
        replace = os.replace

        def edit_after_first_file(src, dst):
            replace(src, dst)
            if Path(dst) == self.game / INIT:
                (self.game / GAME).write_bytes(b"edited during apply")

        with patch("os.replace", edit_after_first_file), self.assertRaisesRegex(OSError, "changed"):
            update_project(self.game, apply=True)
        self.assertEqual((self.game / GAME).read_bytes(), b"edited during apply")
        for name in (INIT, BASELINE):
            self.assertEqual((self.game / name).read_bytes(), before[name])

    def test_failed_publication_restores_previous_files(self):
        before = snapshot(self.game)
        for name in (GAME, INIT):
            (self.template / name).write_bytes(b"incoming")
        replace = os.replace

        def fail_on_baseline(src, dst):
            if Path(dst) == self.game / BASELINE:
                raise OSError("write failed")
            replace(src, dst)

        with patch("os.replace", fail_on_baseline), self.assertRaisesRegex(OSError, "write failed"):
            update_project(self.game, apply=True)
        for name in (INIT, GAME, BASELINE):
            self.assertEqual((self.game / name).read_bytes(), before[name])
        self.assertEqual(update_project(self.game)["status"], "available")
