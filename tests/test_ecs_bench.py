"""ECS benchmark protocol tests with synthetic records only."""

import contextlib
import hashlib
import io
import itertools
import json
import os
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT))
sys.path.insert(0, str(REPO_ROOT / "scripts"))
from bench import ecs_protocol as protocol, run_all as suite
from check_hygiene import strip_mojo_comments_and_strings

BENCH_SMOKE_UNSAFE_RULES: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("untracked/any origin", re.compile(r"\b(?:Mut|Imm|Immut)(?:Untracked|Any)Origin\b")),
    ("raw pointer escape", re.compile(r"\b(?:UnsafePointer|unsafe_from_address|unsafe_offset|unsafe_load|unsafe_store|unsafe_bitcast|unsafe_ptr)\b")),
)
BENCH_SMOKE_SHORTCUT_RULES: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("built-in COMP_* shortcut", re.compile(r"\bCOMP_(?:TRANSFORM|VELOCITY|WORLD|RENDER|HIERARCHY|DATA|PREFAB|DISABLED)\b")),
    ("built-in COL_* shortcut", re.compile(r"\bCOL_(?:LOCAL|VEL|WORLD|SCALE|YAW|PACKED_META|GPU_SLOT|DATA)[A-Z0-9_]*\b")),
    ("built-in tag_bit shortcut", re.compile(r"\btag_bit\b")),
    ("internal slab bypass", re.compile(r"\b(?:slab_(?:header|col_|mark_|ptrs_ptr)[A-Za-z0-9_]*|pop_next_dirty_tile|dirty_pos|clear_sim)\b")),
    ("internal ecs_* shortcut", re.compile(
        r"\becs_(?:spawn_batch_pos_vel|spawn_batch_from_buffers|spawn_archetype|"
        r"get_local_x_fast|get_pos_checked|set_local_pos|propagate_waves|"
        r"arch_planar_view|arch_cold_view|world_init|world_destroy)\b"
    )),
    ("hardcoded engine benchmark kernel", re.compile(
        r"\b(?:query_(?:integrate_pos_vel_simd|frag_data_scale|heavy_transform_simd|"
        r"changed_since_epoch|refresh_cache)|system_integrate_velocity_parallel|"
        r"renderer\.planner|rhi_pack_dirty_xform_packets)\b"
    )),
)


def find_benchmark_smoke_violations(text: str, *, allow_abi_unsafe: bool = False) -> list[str]:
    """Scan comment/string-stripped Mojo benchmark source for unsafe escapes or ECS shortcuts."""
    rules = BENCH_SMOKE_SHORTCUT_RULES if allow_abi_unsafe else (*BENCH_SMOKE_UNSAFE_RULES, *BENCH_SMOKE_SHORTCUT_RULES)
    cleaned = strip_mojo_comments_and_strings(text)
    hits: list[str] = []
    for lineno, line in enumerate(cleaned.splitlines(), start=1):
        for label, pattern in rules:
            match = pattern.search(line)
            if match:
                hits.append(f"L{lineno}: {label} ({match.group(0)})")
    return hits


class BenchmarkProtocolTests(unittest.TestCase):
    def test_round_balance(self):
        for engines in (["flecs", "bevy"], list(protocol.ENGINES)):
            block = set(itertools.permutations(engines))
            orders = protocol.round_orders(engines, 18, 19)
            self.assertEqual(orders, protocol.round_orders(engines, 18, 19))
            self.assertNotEqual(orders, protocol.round_orders(engines, 18, 20))
            for i in range(0, len(orders), len(block)):
                self.assertEqual(set(map(tuple, orders[i:i + len(block)])), block)
        for selection in ([], ["bevy", "bevy"], ["other"]):
            with self.assertRaises(ValueError):
                protocol.round_orders(selection, 1, 0)

    @patch.object(protocol.shutil, "which", return_value="/usr/bin/taskset")
    @patch.object(os, "sched_getaffinity", return_value={1, 2, 4}, create=True)
    @patch.object(protocol.subprocess, "run")
    def test_affinity(self, probe, allowed, taskset):
        probe.return_value.stdout = "1 2 4\n"
        self.assertEqual(protocol.verified_affinity("1-2,4"), "1,2,4")
        self.assertEqual(probe.call_args.args[0][:3], ["taskset", "-c", "1-2,4"])
        with self.assertRaises(ValueError):
            protocol.verified_affinity("1-4")
        with self.assertRaises(RuntimeError):
            protocol.verified_affinity("1")
        taskset.return_value = None
        self.assertIsNone(protocol.verified_affinity(None))
        with self.assertRaises(RuntimeError):
            protocol.verified_affinity("1")

    def test_reject_bad_output(self):
        for text in ("a 0 1", "a -1 2", "a nan 1", "a 1 inf", "a 1 -inf", "a 2 3 x=nan",
                     "a 2 3 x=1 x=1", "a 1 1\nBENCH a 2 1", "a 1", "a 1 1 malformed"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                protocol.parse_results("BENCH " + text)

    def test_checksums_and_exact_counters(self):
        cases = [
            (protocol.RELATIONS, "19290.000000", ["19290.1", "19289"]),
            (protocol.SPATIAL, "3256555432 overlaps=81152 id_sum=2020520488 xor_sum=1235953792", [
                "3256555432", "3256555432 overlaps=81153 id_sum=2020520487 xor_sum=1235953792",
                "3256555433 overlaps=81152 id_sum=2020520488 xor_sum=1235953792",
                "3256555432 overlaps=81152 id_sum=2020520488.0 xor_sum=1235953792",
            ]),
            (protocol.MIRROR, "600864.5 packets=2100 bytes=168000", [
                "600864.5 packets=2099 bytes=168000", "600864.5 packets=2100",
                "600864.5 packets=2100 bytes=168001",
            ]),
            ("ordinary", "123", ["123.02"]),
        ]
        for bid, good, invalid in cases:
            meta = [{"id": bid, "shared": True}]
            record = protocol.parse_results(f"BENCH {bid} 1 {good}")
            raw = {"flecs": [record, record], "malphas": [record, record]}
            self.assertEqual(protocol.validate_checksums(list(raw), raw, meta)[bid]["status"], "PASS")
            for bad in invalid:
                raw["malphas"][-1] = protocol.parse_results(f"BENCH {bid} 1 {bad}")
                with self.subTest(bid=bid, bad=bad), self.assertRaises(ValueError):
                    protocol.validate_checksums(list(raw), raw, meta)
        raw["malphas"][-1] = protocol.parse_results("BENCH ordinary 1 123.009")
        protocol.validate_checksums(list(raw), raw, meta)

    def test_failed_or_missing_round(self):
        meta = [{"id": "test", "shared": True}]
        for samples in ([], [{}], [protocol.parse_results(f"BENCH test 1 {v}") for v in (1, 0.991, 1.009)]):
            with self.assertRaises(ValueError):
                protocol.validate_checksums(["bevy"], {"bevy": samples}, meta)

    def test_check_both_cached_sources(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(suite, "FLECS_CACHE", Path(tmp)):
            files = {f: Path(tmp) / f for f in suite.FLECS_URLS}
            for name, path in files.items():
                path.write_text(name)
            hashes = {name: hashlib.sha256(path.read_bytes()).hexdigest() for name, path in files.items()}
            with patch.object(suite, "FLECS_SHA256", hashes):
                suite.ensure_flecs_sources()
                for name, path in files.items():
                    path.write_text("changed")
                    with self.assertRaisesRegex(RuntimeError, "digest mismatch"):
                        suite.ensure_flecs_sources()
                    path.write_text(name)

    def test_artifact_hashes(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(suite, "REPO_ROOT", Path(tmp)), \
                patch.object(suite, "BENCH_DIR", Path(tmp)):
            (Path(tmp) / "bevy").mkdir()
            (Path(tmp) / "bevy/Cargo.lock").write_bytes(b"lock")
            (Path(tmp) / "test.bin").write_bytes(b"bin")
            self.assertEqual(suite.artifact_hashes({"example": [str(Path(tmp) / "test.bin")]}), {
                "test.bin": hashlib.sha256(b"bin").hexdigest(),
                "bevy/Cargo.lock": hashlib.sha256(b"lock").hexdigest(),
            })

    def test_report_and_partial_run_protection(self):
        bid = "01_simple_insert_10k"
        metadata = {
            "hardware": dict(cpu_model="cpu", logical_cpus=2, memory_gib=1, os="Linux", arch="x86_64"),
            "toolchains": dict(gcc="gcc", rustc="rustc", mojo="mojo", flecs="4.2.0", bevy_ecs="0.20.1"),
            "git_commit": "abc", "git_dirty": True, "generated_at_utc": "sample", "sha256": {},
        }
        calls = []

        def fake_engine(cmd, affinity, only):
            name = Path(cmd[0]).name
            calls.append(name)
            us = 2 if name == "bench_malphas" else 3 if name == "bevy_ecs_bench" else 2
            return protocol.parse_results(f"BENCH {bid} {us} 123")

        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(suite, "REPO_ROOT", Path(tmp)),
            patch.object(suite, "BENCH_DIR", Path(tmp)),
            patch.object(suite, "BENCHMARK_META", [suite.BENCHMARK_META[0]]),
            patch.object(suite, "run_engine_once", side_effect=fake_engine),
            patch.object(suite, "collect_machine_metadata", return_value=metadata),
            patch.object(suite, "artifact_hashes", return_value={}),
            patch.object(protocol, "verified_affinity", return_value=None),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            report = Path(tmp) / "RESULTS.md"
            report.write_text("original")
            for args in (["--quick"], ["--trials", "6"], ["--trials", "19"],
                         ["--engines", "flecs,bevy"], ["--only", bid], ["--no-write"]):
                with patch.object(sys, "argv", ["run_all.py", "--skip-build", *args]):
                    self.assertEqual(suite.main(), 0)
                self.assertEqual(report.read_text(), "original")
                self.assertFalse(list(Path(tmp).glob("*.json")))
            calls.clear()
            with patch.object(sys, "argv", ["run_all.py", "--skip-build", "--seed", "23"]):
                self.assertEqual(suite.main(), 0)
            data = json.loads(next(Path(tmp).glob("*.json")).read_text())
            self.assertEqual(data["config"]["trials"], 18)
            self.assertEqual(data["config"]["seed"], 23)
            names = {"malphas": "bench_malphas", "flecs": "bench_flecs", "bevy": "bevy_ecs_bench"}
            self.assertEqual(calls, [names[e] for order in data["config"]["round_orders"] for e in order])
            self.assertEqual(data["benchmarks"][0]["paired_wins"], {"flecs": 0, "bevy": 18})
            self.assertNotIn("schema_version", data)
            self.assertIn("0/18 | 18/18", report.read_text())
            self.assertIn("no verified CPU pinning", report.read_text())

    def test_malphas_benchmarks_have_zero_smoke_shortcuts(self):
        # Verify detector catches real escapes/shortcuts and ignores comments/strings.
        self.assertEqual(
            find_benchmark_smoke_violations('# MutUntrackedOrigin COMP_TRANSFORM\nvar s = "query_integrate_pos_vel_simd"\n'),
            [],
        )
        for bad_snippet in (
            "var p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=0)",
            "var m = COMP_TRANSFORM | COMP_VELOCITY",
            "query_integrate_pos_vel_simd(qc, w)",
            "from renderer.planner import rhi_pack_dirty_xform_packets",
        ):
            self.assertTrue(find_benchmark_smoke_violations(bad_snippet), msg=bad_snippet)

        malphas_dir = REPO_ROOT / "bench" / "malphas"
        # The C-ABI shim, and the grid and rig pool that cases 22 and 23 time, own raw storage. None may hold a benchmark.
        storage_files = ("bench_abi.mojo", "rig_pool.mojo", "spatial.mojo")
        kernel_files = sorted(p for p in malphas_dir.glob("*.mojo") if p.name not in storage_files)
        self.assertTrue(kernel_files, "Expected bench/malphas/bench_malphas_lib.mojo")
        for path in kernel_files:
            hits = find_benchmark_smoke_violations(path.read_text(encoding="utf-8"))
            self.assertEqual(hits, [], f"Anti-smoke violation(s) in {path.name}: {hits[:10]}")

        for name in storage_files:
            text = (malphas_dir / name).read_text(encoding="utf-8")
            if name == "bench_abi.mojo":
                self.assertLessEqual(len(text.splitlines()), 220, "bench_abi.mojo must stay a thin C-ABI shim")
            self.assertNotIn("@export", strip_mojo_comments_and_strings(text), f"{name} must not define @export benchmarks")
            self.assertEqual(
                find_benchmark_smoke_violations(text, allow_abi_unsafe=True),
                [],
                f"{name} must not import built-in ECS or renderer shortcuts",
            )


if __name__ == "__main__":
    unittest.main()
