"""Unit tests for non-blocking code line & density metrics in scripts/check_hygiene.py."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import check_hygiene


class HygieneMetrics(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.write("pixi.toml", '[tasks]\ntest = "true"\n')

    def write(self, rel_path: str, content: str) -> Path:
        path = self.root / rel_path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        return path

    def test_count_code_lines_mojo_and_c_like(self):
        cases = [
            (".mojo", "", (0, 0)),
            (".mojo", "   \n# comment only\n\n", (3, 0)),
            (
                ".mojo",
                '"""Module doc\ncontinued.\n"""\n\n# comment\nfn add(a: Int) -> Int:\n    var s = "keep # hash"  # inline\n    return a\n',
                (8, 3),
            ),
            (
                ".c",
                "/* header\n * block\n */\n\n// line comment\nint x = 1; // trailing\nconst char *u = \"https://a/*b*/\";\n/* inline */ int y = 2;\n",
                (8, 3),
            ),
            (
                ".slang",
                "// shader\nstruct S { float v; /* inline */\n/* multi\nend */ float w;\n};\n",
                (5, 3),
            ),
            (".c", 'const char *s = "a\\\n', (1, 1)),
            (".c", 'const char *s = "a\\\n   \\\nb";\n', (3, 2)),
            (".mojo", 'var s = "a\\\n', (1, 1)),
        ]
        for suffix, text, expected in cases:
            with self.subTest(suffix=suffix, expected=expected):
                self.assertEqual(check_hygiene.count_code_lines(text, suffix), expected)

    def test_cli_metrics_section_and_json_schema(self):
        self.write(
            "packages/math/vec.mojo",
            '"""Vec doc."""\n\nstruct Vec:\n    var x: Float32\n',
        )
        self.write("packages/math/mat.mojo", "# comment\nstruct Mat:\n    pass\n")
        self.write("modules/scene/world.mojo", "from math import Vec\nstruct World:\n    pass\n")
        self.write("runtime/abi/host.mojo", "struct Host:\n    pass\n")
        self.write("pal/pal_stub.c", "// stub\nint pal_init(void) {\n    return 0;\n}\n")
        self.write("shaders/pass.slang", "/* pass */\nfloat shade() {\n    return 1.0;\n}\n")

        metrics_path = self.root / "out" / "metrics.json"
        runner = (
            "import sys; sys.path.insert(0, sys.argv[1]); import check_hygiene; "
            "check_hygiene.RAW_ADDRESS_BUDGETS.clear(); "
            "sys.argv = ['check_hygiene.py', '--root', sys.argv[2], '--metrics-json', sys.argv[3]]; "
            "raise SystemExit(check_hygiene.main())"
        )
        result = subprocess.run(
            [
                sys.executable,
                "-c",
                runner,
                str(Path(check_hygiene.__file__).parent),
                str(self.root),
                str(metrics_path),
            ],
            cwd=self.root,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("=== [6/6] Code Line & Density Metrics (Non-Blocking) ===", result.stdout)
        self.assertIn("packages/math", result.stdout)
        self.assertIn("modules/scene", result.stdout)
        self.assertIn("runtime/abi", result.stdout)
        self.assertIn("pal", result.stdout)
        self.assertIn("shaders", result.stdout)
        self.assertIn("PASS HYGIENE GATE", result.stdout)

        payload = json.loads(metrics_path.read_text(encoding="utf-8"))
        self.assertNotIn("schema", payload)
        self.assertEqual(
            [m["module"] for m in payload["modules"]],
            ["packages/math", "modules/scene", "runtime/abi", "pal", "shaders"],
        )

        expected_keys = {
            "module",
            "files",
            "total_lines",
            "code_lines",
            "mean_lines_per_file",
            "code_density_pct",
        }
        for entry in payload["modules"]:
            self.assertEqual(set(entry.keys()), expected_keys)
            self.assertGreaterEqual(entry["total_lines"], entry["code_lines"])
            self.assertGreaterEqual(entry["code_density_pct"], 0.0)
            self.assertLessEqual(entry["code_density_pct"], 100.0)

        math_entry = payload["modules"][0]
        self.assertEqual(math_entry["files"], 2)
        self.assertEqual(math_entry["total_lines"], 7)
        self.assertEqual(math_entry["code_lines"], 4)
        self.assertEqual(math_entry["mean_lines_per_file"], 3.5)
        self.assertEqual(math_entry["code_density_pct"], 57.1)

        totals = payload["totals"]
        self.assertEqual(
            set(totals.keys()),
            {"files", "total_lines", "code_lines", "mean_lines_per_file", "code_density_pct"},
        )
        self.assertEqual(totals["files"], sum(m["files"] for m in payload["modules"]))
        self.assertEqual(totals["total_lines"], sum(m["total_lines"] for m in payload["modules"]))
        self.assertEqual(totals["code_lines"], sum(m["code_lines"] for m in payload["modules"]))

    def test_empty_and_comment_only_files_are_non_blocking(self):
        self.write("packages/math/empty.mojo", "")
        self.write("pal/comments.h", "/* only comments */\n// nothing else\n")
        result = subprocess.run(
            [sys.executable, check_hygiene.__file__, "--root", str(self.root)],
            cwd=self.root,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("0.0%", result.stdout)

    def test_nomenclature_rejects_slop_and_opaque_symbols(self):
        self.write(
            "docs/notes.md",
            "\n".join([
                "2-phase Hi-Z culling and cs_cull_phase1 stay valid.",
                "Tracking " + "pha" + "se 1 milestone.",
                "Using " + "sche" + "ma v2 format.",
                "Marked " + "pro" + "be-certified.",
            ]) + "\n",
        )
        self.write(
            "packages/math/bad.mojo",
            "\n".join([
                "# Allowed comment mentioning helpers and manager.",
                "def utilization_pct() -> Int:",
                "    return 1",
                "struct Entity" + "Helper:",
                "    pass",
                "def ecs_" + "util():",
                "    pass",
            ]) + "\n",
        )
        _, failures = check_hygiene.check_clean_nomenclature(self.root)
        joined = "\n".join(failures)
        self.assertEqual(len(failures), 5, joined)
        self.assertIn("devlog milestone label", joined)
        self.assertIn("internal version label", joined)
        self.assertIn("marketing buzzword", joined)
        self.assertIn("Entity" + "Helper", joined)
        self.assertIn("ecs_" + "util", joined)

    def test_examples_reject_unsafe_escapes(self):
        self.write(
            "examples/demo/main.mojo",
            "\n".join([
                "# Comment mentioning " + "MutUntracked" + "Origin is ignored.",
                "def f(p: Pointer[Int, " + "MutUntracked" + "Origin]):",
                "    var q = Pointer[Int, MutAnyOrigin](" + "unsafe_from_" + "address=1)",
            ]) + "\n",
        )
        checked, failures = check_hygiene.check_safe_user_boundaries(self.root)
        self.assertEqual(checked, 1)
        self.assertEqual(len(failures), 2, "\n".join(failures))

    def test_projects_cannot_import_host_code(self):
        self.write("samples/game/systems/arena.mojo", "from hud import HudText\nfrom .ui import Menu\nfrom ui.ui import UiRect\n")
        self.write("examples/game/main.mojo", "import math, workbench.state\n# import player\n")
        failures = check_hygiene.check_project_imports(self.root)
        self.assertEqual([failure.split(": ")[0] for failure in failures],
                         ["examples/game/main.mojo:1", "samples/game/systems/arena.mojo:3"])

    def test_windows_packs_reject_heap_types_and_tan(self):
        self.write("samples/game/systems/arena.mojo", "# List\nvar text: StringSpan = 'Dict'\nvar foes = List[Entity]()\n")
        self.write("modules/scene/lens.mojo", "from std.math import atan2, tan\n")
        self.write("samples/game/main.mojo", "var name = String()\n")  # A console program
        self.write("modules/audio/bank.mojo", "var clips: Dict[Int, Int]\n")
        failures = check_hygiene.check_windows_pack_sources(self.root)
        self.assertEqual([failure.split(": ")[0] for failure in failures],
                         ["samples/game/systems/arena.mojo:3", "modules/scene/lens.mojo:1"])

    def test_public_ecs_api_and_purity_guards(self):
        self.write(
            "packages/ecs/api.mojo",
            "\n".join([
                "def ok_body(x: Int) -> Int:",
                "    var p = Pointer[Int, " + "MutUntracked" + "Origin](unsafe_from_address=1)",
                "    return x",
                "def bad_sig(",
                "    p: Pointer[Int, " + "MutUntracked" + "Origin],",
                ") -> Int:",
                "    return 0",
                "def ok_inline(x: Int) -> Int: return Int(Pointer[Int, " + "MutUntracked" + "Origin](unsafe_from_address=1))",
            ]) + "\n",
        )
        self.write(
            "packages/ecs/world_core.mojo",
            "\n".join([
                "# Comment mentioning " + "cam_" + "yaw is ignored.",
                "var " + "cam_" + "yaw: Float32 = 0.0",
                "comptime X = " + "PREFAB_" + "MONOLITH",
                "var y = " + "synced_" + "entities_ptr",
            ]) + "\n",
        )
        self.write(
            "tests/test_ecs_api.mojo",
            "\n".join([
                "comptime _P = OpaquePointer[" + "MutUntracked" + "Origin]",
                "def t():",
                "    var a = p[" + "unsafe_" + "offset=0]",
                "    var b = p." + "unsafe_" + "load(0)",
                "    p." + "unsafe_" + "store(0, b)",
                "    var q = Pointer[Int, MutAnyOrigin](" + "unsafe_from_" + "address=1)",
            ]) + "\n",
        )
        checked, failures = check_hygiene.check_safe_user_boundaries(self.root)
        joined = "\n".join(failures)
        self.assertEqual(checked, 4)
        self.assertEqual(len(failures), 9, joined)
        self.assertIn("packages/ecs/api.mojo:5: public ECS API violation", joined)
        self.assertIn("tests/test_ecs_api.mojo:1: safe API test violation", joined)
        self.assertIn("tests/test_ecs_api.mojo:3: safe API test violation", joined)
        self.assertIn("tests/test_ecs_api.mojo:4: safe API test violation", joined)
        self.assertIn("tests/test_ecs_api.mojo:5: safe API test violation", joined)
        self.assertIn("tests/test_ecs_api.mojo:6: safe API test violation", joined)
        self.assertIn("pure ECS violation (engine/demo identifier '" + "cam_" + "yaw')", joined)
        self.assertIn("pure ECS violation (engine/demo identifier '" + "PREFAB_" + "MONOLITH')", joined)
        self.assertIn("pure ECS violation (engine/demo identifier '" + "synced_" + "entities_ptr')", joined)

    def test_ecs_raw_address_budget_only_goes_down(self):
        site = "var p = Pointer[Int, ImmAnyOrigin](" + "unsafe_from_" + "address=1)\n"
        self.assertEqual(check_hygiene.check_ecs_raw_addresses(self.root, 5), [])
        self.write("packages/ecs/slab.mojo", site + "# " + site)
        self.write("packages/ecs/storage/pool.mojo", site)
        self.assertEqual(check_hygiene.check_ecs_raw_addresses(self.root, 2), [])
        self.assertIn("2 pointers made from a raw address, budget 1", check_hygiene.check_ecs_raw_addresses(self.root, 1)[0])
        self.assertIn("lower ECS_RAW_ADDRESS_BUDGET to 2", check_hygiene.check_ecs_raw_addresses(self.root, 3)[0])

    def test_workbench_raw_address_budget_only_goes_down(self):
        site = "var p = Pointer[Int, ImmAnyOrigin](" + "unsafe_from_" + "address=1)\n"
        self.write("packages/ecs/slab.mojo", site)
        self.assertEqual(check_hygiene.check_workbench_raw_addresses(self.root, 0), [])
        self.write("runtime/workbench/state.mojo", site + "# " + site)
        self.assertEqual(check_hygiene.check_workbench_raw_addresses(self.root, 1), [])
        self.assertIn("runtime/workbench: 1 pointers", check_hygiene.check_workbench_raw_addresses(self.root, 0)[0])
        self.assertIn("lower WORKBENCH_RAW_ADDRESS_BUDGET to 1", check_hygiene.check_workbench_raw_addresses(self.root, 2)[0])

    def test_workbench_import_cycle_names_the_closing_import(self):
        self.write("runtime/workbench/state.mojo", "from workbench.types import Log\n")
        self.write("runtime/workbench/undo.mojo", "from workbench.state import State\n")
        self.write("runtime/workbench/types.mojo", "# from workbench.undo import push\nfrom ecs.undo import X\n")
        self.assertEqual(check_hygiene.check_workbench_import_cycles(self.root), [])
        for line in (
            "from workbench.undo import push", "from undo import push", "from .undo import push",
            "import std.math, workbench.undo as history", "from workbench import docking, undo",
            "from . import (\n    docking,  # panels\n    undo as history,\n)",
        ):
            with self.subTest(line):
                self.write("runtime/workbench/types.mojo", line + "\n")
                self.assertIn("types -> undo", "".join(check_hygiene.check_workbench_import_cycles(self.root)))

    def test_repo_wide_raw_address_and_cycle_budgets(self):
        site = "var p = Pointer[Int, ImmAnyOrigin](" + "unsafe_from_" + "address=1)\n"
        self.write("packages/nav/path.mojo", site)
        self.assertIn("packages/nav: 1 pointers made from a raw address, budget 0", check_hygiene.check_raw_address_budgets(self.root)[0])
        self.write("packages/physics/a.mojo", "from physics.b import b\n")
        self.write("packages/physics/b.mojo", "from physics.a import a\n")
        self.assertIn("packages/physics: 1 import cycle(s), budget 0", check_hygiene.check_import_cycles(self.root, {})[0])
        self.assertIn("lower IMPORT_CYCLE_ALLOWED", check_hygiene.check_import_cycles(self.root, {"packages/physics": 2})[0])

    def test_bench_malphas_anti_smoke_guard(self):
        self.write(
            "bench/malphas/bench_malphas_lib.mojo",
            "\n".join([
                "# Comment with " + "MutUntracked" + "Origin and COMP_TRANSFORM is ignored.",
                "var p = Pointer[Int, " + "MutUntracked" + "Origin](" + "unsafe_from_" + "address=1)",
                "var m = COMP_TRANSFORM",
                "var c = COL_LOCAL_X",
                "var h = slab_header(0)",
            ]) + "\n",
        )
        checked, failures = check_hygiene.check_safe_user_boundaries(self.root)
        joined = "\n".join(failures)
        self.assertEqual(checked, 1)
        self.assertEqual(len(failures), 5, joined)
        self.assertIn("untracked/any origin", joined)
        self.assertIn("raw pointer escape", joined)
        self.assertIn("built-in COMP_* shortcut", joined)
        self.assertIn("built-in COL_* shortcut", joined)
        self.assertIn("internal slab bypass", joined)

    def test_engine_code_rejects_host_io_python_unknown_packages_and_versioned_files(self):
        clean = self.write("packages/vfs/archive.mojo", "def archive_open(a: Int): pass\n# open(x)\n")
        opened = self.write("packages/vfs/bad.mojo", 'def f():\n    var h = open("a", "r")\n')
        unknown = self.write("packages/extra/api.mojo", "from math import Vec\n")
        for name in ("tool.py", "solver_" + "new.mojo", "solver_" + "old.mojo"):
            self.write(f"packages/math/{name}", "\n")

        failures = check_hygiene.check_freestanding_core(self.root, [clean, opened])
        self.assertEqual(len(failures), 1, failures)
        self.assertIn("bad.mojo:2", failures[0])
        _, failures = check_hygiene.check_import_layering(self.root, [clean, unknown])
        self.assertEqual(len(failures), 1, failures)
        self.assertIn("unregistered Mojo layer 'extra'", failures[0])
        rooted = self.write("packages/ecs/rooted.mojo", "".join(
            f"{line}\n" for line in (
                "from modules.scene import A", "import runtime.abi", "from pal import B", "from ...modules.scene import C",
                "from ..scene import D", "from scene.state import E", "from .slab import F", "from math import G",
            )
        ))
        self.write("modules/scene/state.mojo", "\n")
        _, failures = check_hygiene.check_import_layering(self.root, [rooted])
        self.assertEqual([f.split(":")[1] for f in failures], ["1", "2", "3", "4", "5", "6"], failures)
        _, failures = check_hygiene.check_clean_nomenclature(self.root)
        self.assertEqual(len(failures), 3, failures)


if __name__ == "__main__":
    unittest.main()
