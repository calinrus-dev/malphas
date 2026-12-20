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
        result = subprocess.run(
            [
                sys.executable,
                check_hygiene.__file__,
                "--root",
                str(self.root),
                "--metrics-json",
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
        self.assertEqual(payload["schema"], 1)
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


if __name__ == "__main__":
    unittest.main()
