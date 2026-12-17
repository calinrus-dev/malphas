"""Line classification fixtures independent of the current checkout."""

import unittest

from scripts.source_lines import count_lines, language


class SourceLinesTests(unittest.TestCase):
    def test_paths(self):
        for name, expected in {
            "pal/a.c": "C", "pal/a.h": "C Header", "core.mojo": "Mojo",
            "docs/example.py": "Python", "shader.slang": "Slang", "lib.rs": "Rust",
            "a.sh": "Shell", "a.toml": "TOML", "a.yml": "YAML", "a.yaml": "YAML",
            "bench/baseline.json": "JSON", "android/CMakeLists.txt": "CMake",
            "malphas.project": "Malphas Project", "pixi.lock": None, "assets/a.glb": None,
            "package-lock.json": None, "a.lock.json": None, "README.md": None,
        }.items():
            with self.subTest(path=name):
                self.assertEqual(language(name), expected)

    def test_c_family(self):
        text = (
            '#include "x.h"\r\n'
            'char *s = "\\"/*"; // tail\n'
            '// /*\n'
            '/* block\n'
            '    \n'
            '  */ /* another */ int x; /* open\n'
            '   "quotes"\n'
            '   */  // tail'
        )
        for name in ("C", "C Header", "Slang", "Rust"):
            with self.subTest(language=name):
                self.assertEqual(count_lines(text, name), (3, 4, 1))

    def test_rust_labels_lifetimes_and_characters(self):
        for prefix in ("'outer: loop {", "fn pick(s: &'static str) {", """let q = '"';""", r"let n = '\n';"):
            with self.subTest(prefix=prefix):
                self.assertEqual(count_lines(prefix + " /* open\nbody\n*/", "Rust"), (1, 2, 0))

    def test_continued_c_comment(self):
        text = 'int x; // note\\\nmore\nint y;'
        self.assertEqual(count_lines(text, "C"), (2, 1, 0))

    def test_docstrings_and_literals(self):
        text = (
            '"""Summary.\n\nDetails."""  # tail\n'
            'def run():\n'
            "    r'''Documentation.'''\n"
            '    source = """\n# embedded\n"""\n'
            '    print("#")  # tail\n'
            '    # """\n'
        )
        for name in ("Mojo", "Python"):
            with self.subTest(language=name):
                self.assertEqual(count_lines(text, name), (5, 4, 1))

    def test_configuration_and_boundaries(self):
        for name, text, expected in (
            ("Python", "", (0, 0, 0)),
            ("Python", "\fs = 1\nt = 'a\u2028b'\n", (2, 0, 0)),
            ("Mojo", " \r\n\t\n", (0, 0, 2)),
            ("JSON", '{"key": "//"}\n', (1, 0, 0)),
            ("CMake", "# note\nset(A 1) # tail", (1, 1, 0)),
            ("YAML", "# note\nvalue: '#'\n", (1, 1, 0)),
            ("TOML", 'value = """\n# value\n"""\n# note', (3, 1, 0)),
            ("Shell", "#!/bin/sh\necho 'line\n# data'\n", (2, 1, 0)),
            ("Rust", "fn get<'a>() {}\n// note", (1, 1, 0)),
        ):
            with self.subTest(language=name):
                self.assertEqual(count_lines(text, name), expected)
