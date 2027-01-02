"""Public diagnostics of the offline documentation check."""

import contextlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import check_docs
import update_status_charts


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
        self.write("scripts/package_dist.py", "STANDALONE_PACKAGES = (\n" + "".join(f"    ('p{i}', 'packages', ()),\n" for i in range(15)) + ")\n")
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
            "Ships 15 standalone packages and a 40-byte I/O table (`MalphasHostIoTable` (40 B)).\n"
            "Exposes 2 MCP tools. Run `malphas dev` or inspect `packages/math/vec.mojo`.\n"
        ))
        _, clean_errors = check_docs.check_docs(self.root)
        self.assertEqual(clean_errors, [])

    def test_changelog_fragments_can_be_joined(self):
        folder = "docs/changelog.d"
        self.write(f"{folder}/_TEMPLATE.md", "<text>\n")
        self.write(f"{folder}/hud-focus.added.md", "- HUD: buttons take focus.\n  Gamepads too, see `packages/gone/`.\n- HUD: more.\n")
        self.assertEqual(check_docs.check_docs(self.root), (0, []))
        for name, text, error in [
            ("hud-focus.md", "- HUD.\n", "hud-focus.md:1: name it"),
            ("hud.news.md", "- HUD.\n", "hud.news.md:1: name it"),
            ("hud.fixed.md", "", "hud.fixed.md:1: start with"),
            ("hud.fixed.md", "- \n", "hud.fixed.md:1: start with"),
            ("hud.fixed.md", "- <Area>: <what changed>.\n", "hud.fixed.md:1: start with"),
            ("hud.fixed.md", "- HUD.", "hud.fixed.md:1: start with"),
            ("hud.fixed.md", "- HUD.\n### Added\n- More.\n", "hud.fixed.md:2: only list items"),
        ]:
            with self.subTest(name=name, text=text):
                self.write(f"{folder}/{name}", text)
                errors = check_docs.check_docs(self.root)[1]
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(error, errors[0])
                (self.root / folder / name).unlink()

    def sync_readme(self, *args):
        with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(out):
            code = update_status_charts.main(["--root", str(self.root), "--skip-probes", *args])
        return code, out.getvalue()

    def test_readme_benchmark_table_follows_the_report(self):
        def case(name, ours, other, wins, **flags):
            results = {key: {"median_us": value} for key, value in (("malphas", ours), ("flecs", other), ("bevy", 9.0))}
            return {"id": name, "shared": True, "subsystem": False, "checksum_status": "PASS", "results": results,
                    "paired_wins": {"flecs": wins, "bevy": 4}} | flags

        git = ["git", "-C", str(self.root), "-c", "user.name=t", "-c", "user.email=t@example.org"]
        self.write("packages/ecs/a.mojo", "")
        subprocess.run([*git, "init", "-q"], check=True)
        subprocess.run([*git, "add", "."], check=True)
        subprocess.run([*git, "commit", "-qm", "measured"], check=True)
        head = subprocess.run([*git, "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()
        report = {
            "generated_at_utc": "2026-12-26T17:21:46Z", "git_commit": head, "git_dirty": True,
            "hardware": {"cpu_model": "CPU", "os": "Linux"},
            "toolchains": {"mojo": "Mojo 1.3.0", "flecs": "v4", "bevy_ecs": "0.20"},
            "config": {"mode": "full", "trials": 4, "seed": 0, "pin_cores": "0"},
            "benchmarks": [case("fast", 1.0, 2.0, 4), case("slow", 3.0, 2.0, 0), case("level", 1.0, 1.1, 2),
                           case("rigs", 1.0, 2.0, 4, subsystem=True), case("snapshot", 1.0, None, 0, shared=False)],
        }
        path = "bench/baseline_linux_x86_64.json"
        self.write("docs/maturity.json", json.dumps({"subsystems": [{
            "id": "ecs", "subsystem": "ECS", "status": "Experimental", "known_limit": "None.", "checks": {},
            "evidence": [{"label": "a", "path": "pixi.toml"}]}]}))
        self.write("README.md", "<!-- AUTO:STATUS_TABLE:START -->\n<!-- AUTO:STATUS_TABLE:END -->\n"
                                "<!-- AUTO:BENCH_ECS:START -->\n<!-- AUTO:BENCH_ECS:END -->\n")
        self.write(path, json.dumps(report))
        self.assertEqual(self.sync_readme()[0], 0)
        readme = (self.root / "README.md").read_text(encoding="utf-8")
        self.assertIn("| Flecs `v4` | `2/3` | `6/12` | `slow` 3.00 / 2.00, `level` 1.00 / 1.10 |", readme)
        self.assertIn("Slower, or faster in under 3/4 of rounds (Malphas / other, us)", readme)
        self.assertIn("| Bevy ECS `0.20` | `3/3` | `12/12` | None |", readme)
        self.assertIn(f"`2026-12-26` at commit `{head[:8]}` (modified working tree) on `CPU`", readme)
        code, out = self.sync_readme("--check")
        self.assertEqual(code, 0, out)
        self.assertNotIn("WARN BENCH", out)

        self.write("packages/ecs/a.mojo", "# later\n")
        subprocess.run([*git, "commit", "-qam", "later"], check=True)
        code, out = self.sync_readme("--check")
        self.assertEqual(code, 0, out)
        self.assertIn("WARN BENCH | 1 commits touched packages/ecs", out)

        report["benchmarks"][0]["results"]["malphas"]["median_us"] = 2.5
        self.write(path, json.dumps(report))
        code, out = self.sync_readme("--check")
        self.assertEqual(code, 1)
        self.assertIn("Out-of-date generated table", out)
        report["benchmarks"][0]["checksum_status"] = "FAIL"
        self.write(path, json.dumps(report))
        self.assertIn("checksum failures in fast", self.sync_readme()[1])

        report["benchmarks"][0]["checksum_status"] = "PASS"
        report["git_commit"] = "f" * 40
        self.write(path, json.dumps(report))
        self.assertEqual(self.sync_readme()[0], 0)
        code, out = self.sync_readme("--check")
        self.assertEqual(code, 0, out)
        self.assertIn("WARN BENCH | cannot count commits since ffffffff: not in this clone", out)

        (self.root / path).unlink()
        code, out = self.sync_readme("--check")
        self.assertEqual(code, 1)
        self.assertIn(f"missing {path}", out)

    def test_reachability_exceptions_expire_in_stages(self):
        """A version bump has to use or delete the symbols due by then, so no release can hold most of them."""
        entries = json.loads((ROOT / "scripts/reach_exceptions.json").read_text(encoding="utf-8"))
        due = Counter()
        for owner, entry in entries.items():
            self.assertTrue(owner.startswith("stable:"), f"{owner}: give its symbols a product or retire them")
            due[entry["until"]] += len(entry["symbols"])
            self.assertNotRegex(entry["reason"], r"\d+\.\d+\.\d+", "`until` holds the release")
        self.assertLessEqual(max(due.values()), 150, due)
