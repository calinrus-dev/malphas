"""Public diagnostics of the offline documentation check."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import check_docs


class Documentation(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.write("pixi.toml", '[tasks]\ntest = "true"\nbench-demo = { cmd = "true" }\n')

    def write(self, name, data):
        file = self.root / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(data, encoding="utf-8")

    def test_links_and_anchors(self):
        self.write("docs/Space here.md", "## API & **Usage**\n## API & Usage\n<a id='manual'></a>\n")
        self.write("sdk/README.md", """# Use `test`
[local](#use-test)
[other](<../docs/Space here.md#api--usage> "open")
[again](/docs/Space%20here.md?raw=1#api--usage-1)
[ref]: ../docs/Space%20here.md#manual
[source](../pixi.toml#L1)
<img src="../pixi.toml">
<picture>
    <source srcset="../pixi.toml 1x, ../pixi.toml 2x">
</picture>
""")
        self.assertEqual(check_docs.check_docs(self.root), (8, []))

    def test_removed_heading(self):
        self.write("README.md", "[launch](docs/start.md#first-run)")
        self.write("docs/start.md", "## Launch\n~~~text\n## First run\n~~~")
        count, errors = check_docs.check_docs(self.root)
        self.assertEqual(count, 1)
        self.assertEqual(errors, ["README.md:1: unknown heading or anchor 'docs/start.md#first-run'"])

    def test_examples(self):
        self.write("README.md", """Run `pixi run --frozen test` or `pixi run mojo --version`.
~~~sh
$ pixi run bench-demo && pixi run --locked python3 script.py
pixi run bash script.sh; pixi run -e default test
pixi run --manifest-path another/pixi.toml other-task
pixi run ./tools/local
echo 'pixi run imaginary'
# pixi run bogus
~~~
""")
        self.assertEqual(check_docs.check_docs(self.root), (6, []))

    def test_literals_and_external_links(self):
        self.write("README.md", """[url](https://example.org/a#b) [mail](mailto:a@example.org)
[cdn](//example.org/file.svg) ``[literal](absent) `quoted```
<!-- [hidden](missing)
`pixi run bogus` -->
````text
```
[example](missing)
pixi run bogus
````
```bash
echo '[literal](missing)'
```

    [literal](missing)
""")
        self.write("bench/.cache/README.md", "[generated](missing)")
        self.assertEqual(check_docs.check_docs(self.root), (0, []))

    def test_uninitialized_submodule(self):
        self.write(".gitmodules", '[submodule "deps/ui"]\n  path = deps/ui\n')
        self.write("README.md", "[ui](deps/ui/window.c)")
        self.assertEqual(check_docs.check_docs(self.root), (0, []))
        self.write("deps/ui/README.md", "")
        self.assertIn("window.c", check_docs.check_docs(self.root)[1][0])
        self.write("deps/ui/window.c", "")
        self.assertEqual(check_docs.check_docs(self.root), (1, []))

    def test_cli_reports_source_lines(self):
        doc = "bench/checks/demo.md"
        self.write(doc, """![icon](gone.png)
[page](#not-a-heading)
`pixi run --frozen test-typo`
~~~bash
pixi run bench-typo
~~~
""")
        result = subprocess.run([sys.executable, "-I", check_docs.__file__, "--root", self.root],
                                cwd=self.root, capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        lines = result.stderr.splitlines()
        self.assertEqual(len(lines), 4, result.stderr)
        for line, target in [(1, "gone.png"), (2, "#not-a-heading"), (3, "test-typo"), (5, "bench-typo")]:
            self.assertTrue(any(s.startswith(f"{doc}:{line}:") and target in s for s in lines),
                            result.stderr)

    def test_docs_truth_checks_counts_abi_cli_mcp_and_paths(self):
        self.write("scripts/package_dist.py", "STANDALONE_PACKAGES = (\n" + "".join(f"    ('p{i}', 'packages', ()),\n" for i in range(16)) + ")\n")
        self.write("pal/malphas_abi.h", "MALPHAS_STATIC_ASSERT(sizeof(MalphasHostIoTable) == 40, '');\n")
        self.write("scripts/malphas_cli.py", "def build_parser():\n    sub.add_parser('dev')\n    sub.add_parser('play')\n")
        self.write("scripts/malphas_mcp.py", "TOOLS = [{'name': 'malphas_status'}, {'name': 'malphas_inspect_scene'}]\n")
        self.write("packages/math/vec.mojo", "")
        self.write("docs/guide.md", (
            "Ships 17 standalone packages and a 32-byte I/O table (`MalphasHostIoTable` (32 B)).\n"
            "Exposes 9 MCP tools. Run `malphas bogus` or inspect `packages/gone/file.mojo`.\n"
        ))
        self.write("CHANGELOG.md", "Historically shipped 17 standalone packages and `packages/gone/old.mojo`.\n")
        _, errors = check_docs.check_docs(self.root)
        self.assertEqual(len(errors), 6, errors)
        for token in ("17", "32 bytes", "`MalphasHostIoTable`", "9", "`malphas bogus`", "`packages/gone/file.mojo`"):
            self.assertTrue(any(token in err for err in errors), (token, errors))

        self.write("docs/guide.md", (
            "Ships 16 standalone packages and a 40-byte I/O table (`MalphasHostIoTable` (40 B)).\n"
            "Exposes 2 MCP tools. Run `malphas dev` or inspect `packages/math/vec.mojo`.\n"
        ))
        _, clean_errors = check_docs.check_docs(self.root)
        self.assertEqual(clean_errors, [])
