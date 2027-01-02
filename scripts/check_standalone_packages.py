#!/usr/bin/env python3
"""Physical isolated-compilation gate for Malphas standalone Mojo libraries."""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from itertools import product
from pathlib import Path

from build_core import resolve_mojo_executable
from run_workbench_tests import shards_in_memory

ROOT = Path(__file__).resolve().parent.parent
# Release builds use -O3. Lifetime and rounding defects can show at only one level.
OPT_LEVELS = ("-O0", "-O3")
# Peak memory of the largest suite at -O0 on Linux x86-64.
SUITE_MIB = 2500

MATH_SMOKE_MOJO = """\"\"\"Standalone smoke test for malphas_math (compiles with ONLY math/).\"\"\"

from std.testing import assert_almost_equal, assert_equal, assert_true, TestSuite
from math import (
    FOUR_PI,
    HALF_PI,
    INV_FOUR_PI,
    PI,
    QUARTER_PI,
    TILE_WIDTH,
    AabbTile,
    FrustumSIMD,
    Mat3x4,
    Mat4f,
    Quat,
    QuatTile,
    TileF32,
    Vec2f,
    Vec3f,
    aabb_overlap_tile,
    clarberg_oct_decode,
    clarberg_oct_encode,
    frustum_test_aabb_tile,
    pack_rgb9e5,
    quat_mul_tile,
    quat_nlerp_tile,
    sincos_tile_fast,
    smoothstep_f32,
    verify_xform_layouts,
)


def test_math_vec_and_oct_roundtrip() raises:
    verify_xform_layouts()
    assert_equal(TILE_WIDTH, 8)
    assert_almost_equal(FOUR_PI * INV_FOUR_PI, Float32(1.0), atol=1e-6)

    var dirs = [
        Vec3f(1.0, 0.0, 0.0),
        Vec3f(0.0, 1.0, 0.0),
        Vec3f(0.0, 0.0, -1.0),
        Vec3f(0.3, -0.7, 0.65).normalized(),
        Vec3f(-0.5, 0.5, -0.7).normalized(),
    ]
    for i in range(len(dirs)):
        var d = dirs[i]
        var uv = clarberg_oct_encode(d)
        var dec = clarberg_oct_decode(uv)
        assert_true(d.dot(dec) > Float32(0.9999))

    assert_equal(pack_rgb9e5(0.0, 0.0, 0.0), UInt32(0))
    assert_true(pack_rgb9e5(1.0, 0.5, 0.25) != UInt32(0))
    var a = Vec3f(1.0, 0.0, 0.0)
    var b = Vec3f(0.0, 1.0, 0.0)
    assert_almost_equal(a.cross(b).z, Float32(1.0), atol=1e-5)
    assert_almost_equal((a + b).length(), Float32(1.4142135), atol=1e-4)
    var q = Quat.from_yaw(HALF_PI)
    var m = q.to_mat3x4(Vec3f(2.0, 0.0, 0.0))
    var tp = m.transform_point(Vec3f(1.0, 0.0, 0.0))
    assert_almost_equal(tp.x, Float32(2.0), atol=1e-4)
    assert_almost_equal(tp.z, Float32(-1.0), atol=1e-4)


def test_math_smoothstep_in_either_order() raises:
    assert_almost_equal(smoothstep_f32(1.0, 0.0, 0.25), Float32(0.84375), atol=1e-6)
    assert_equal(smoothstep_f32(2.0, 2.0, 1.5), Float32(0.0))
    assert_equal(smoothstep_f32(2.0, 2.0, 2.0), Float32(1.0))


def test_math_oct_near_a_pole_and_rgb9e5_words() raises:
    # sqrt(1 - |z|) drops the azimuth this close to a pole.
    var d = Vec3f(1e-4, 2e-4, 1.0).normalized()
    var dec = clarberg_oct_decode(clarberg_oct_encode(d))
    assert_almost_equal(dec.x, d.x, atol=1e-6)
    assert_almost_equal(dec.y, d.y, atol=1e-6)
    # EXT_texture_shared_exponent words: mantissa carry, small values, clamps and NaN.
    var nan = Float32(0.0) / Float32(0.0)
    var inf = Float32(1.0) / Float32(0.0)
    assert_equal(pack_rgb9e5(0.9999, 0.0, 0.0), UInt32(0x80000100))
    assert_equal(pack_rgb9e5(9.5367431640625e-7, 0.0, 0.0), UInt32(16))
    assert_equal(pack_rgb9e5(nan, -1.0, inf), UInt32(0xFFFC0000))


def test_math_matrix_edge_cases() raises:
    # A uniform scale of 1e-4 has a determinant of 1e-12.
    var small = Quat.identity().to_mat3x4(Vec3f(1.0, 2.0, 3.0), Vec3f(1e-4, 1e-4, 1e-4))
    assert_almost_equal(small.inverse_affine().c0x, Float32(1e4), atol=1e-2)
    var flat = Quat.from_yaw(0.3).to_mat3x4(Vec3f(1.0, 2.0, 3.0), Vec3f(0.0, 1.0, 1.0))
    assert_equal(flat.inverse_affine().c3x, Float32(0.0))
    # Straight down with up = +Y: right stays +X and up becomes -Z.
    var view = Mat4f.look_at(Vec3f(0.0, 5.0, 0.0), Vec3f(0.0, 0.0, 0.0))
    assert_almost_equal(view.c0.x, Float32(1.0), atol=1e-6)
    assert_almost_equal(view.c2.y, Float32(-1.0), atol=1e-6)


def test_math_xform_lanes_and_slerp() raises:
    var alone = sincos_tile_fast(TileF32(27.488935))
    var mixed = TileF32(27.488935)
    mixed[7] = 9000.0
    assert_equal(sincos_tile_fast(mixed)[0][0], alone[0][0])
    # Third reduction constant: cos(1991483648) = -0.50427378.
    assert_almost_equal(sincos_tile_fast(TileF32(1991483600.0))[1][0], Float32(-0.50427378), atol=1e-7)
    # 1/16 rad at t = 1/4, where nlerp is off by 1e-6 rad.
    var q = Quat.identity().slerp(Quat.from_yaw(0.0625), 0.25)
    assert_almost_equal(q.y, Float32(0.0078124205), atol=5e-8)


def test_math_xform_simd_kernels() raises:
    var angles = TileF32(-3.0, -1.5, -0.5, 0.0, 0.25, HALF_PI, PI, 5.0)
    var sc = sincos_tile_fast(angles)
    var unit_err = abs(sc[0] * sc[0] + sc[1] * sc[1] - TileF32(1.0))
    for i in range(TILE_WIDTH):
        assert_true(unit_err[i] < Float32(1e-5))

    var half_turn = sincos_tile_fast(TileF32(HALF_PI * 0.5))
    var q_yaw = QuatTile(TileF32(0.0), half_turn[0], TileF32(0.0), half_turn[1])
    var q_id = QuatTile.identity()
    var q_mid = quat_nlerp_tile(q_id, q_yaw, TileF32(0.5))
    var q_full = quat_mul_tile(q_mid, q_mid)
    assert_almost_equal(abs(q_full.y[0]), abs(q_yaw.y[0]), atol=1e-4)

    var box = AabbTile(
        TileF32(10.0), TileF32(1.0), TileF32(2.0),
        TileF32(14.0), TileF32(5.0), TileF32(6.0),
    )
    assert_true(aabb_overlap_tile(box, box)[0])
    # Planes of the box from (0, -5, -5) to (20, 10, 10), with normals of length 2 that `from_planes` scales to 1.
    var frustum = FrustumSIMD.from_planes(
        2.0, 0.0, 0.0, 0.0, -2.0, 0.0, 0.0, 40.0,
        0.0, 2.0, 0.0, 10.0, 0.0, -2.0, 0.0, 20.0,
        0.0, 0.0, 2.0, 10.0, 0.0, 0.0, -2.0, 20.0,
    )
    assert_almost_equal(frustum.d[1], Float32(20.0), atol=1e-5)
    assert_true(frustum_test_aabb_tile(frustum, box)[0])
    var far_box = AabbTile(
        TileF32(50.0), TileF32(50.0), TileF32(50.0),
        TileF32(52.0), TileF32(52.0), TileF32(52.0),
    )
    assert_true(not frustum_test_aabb_tile(frustum, far_box)[0])

    # Scalar Vec4f, Mat4f, Quat.slerp, and smoothstep_f32
    from math import Vec4f, verify_mat4_layout
    verify_mat4_layout()
    var v4 = (Vec4f(1.0, 2.0, 3.0, 4.0) + Vec4f(1.0, 0.0, -1.0, 0.0)) * Float32(0.5)
    assert_almost_equal(v4.x, Float32(1.0), atol=1e-5)
    assert_almost_equal(v4.z, Float32(1.0), atol=1e-5)
    var qs0 = Quat.identity()
    var qs1 = Quat.from_yaw(HALF_PI)
    var qmid = qs0.slerp(qs1, Float32(0.5))
    var rmid = qmid.rotate_vec3(Vec3f(1.0, 0.0, 0.0))
    assert_almost_equal(rmid.x, Float32(0.70710678), atol=1e-4)
    assert_almost_equal(rmid.z, Float32(-0.70710678), atol=1e-4)
    var trs = Quat.from_angles(0.2, 0.6, -0.1).to_mat3x4(Vec3f(3.0, -2.0, 5.0), Vec3f(2.0, 1.5, 0.5))
    var inv = trs.inverse_affine()
    var orig = Vec3f(1.25, -0.75, 2.5)
    var back = inv.transform_point(trs.transform_point(orig))
    assert_almost_equal(back.x, orig.x, atol=1e-4)
    assert_almost_equal(back.y, orig.y, atol=1e-4)
    assert_almost_equal(back.z, orig.z, atol=1e-4)
    # The target lies ahead on -Z, and the projection of a 90 degree lens keeps it in the middle.
    var view = Mat4f.look_at(Vec3f(0.0, 2.0, 5.0), Vec3f(0.0, 0.0, 0.0))
    var lens = Mat4f(Vec4f(1, 0, 0, 0), Vec4f(0, -1, 0, 0), Vec4f(0, 0, -1, -1), Vec4f(0, 0, -0.1, 0))
    var clip = lens.mul(view).transform_vec4(Vec4f(0.0, 0.0, 0.0, 1.0))
    assert_almost_equal(clip.x, Float32(0.0), atol=1e-5)
    assert_almost_equal(clip.y, Float32(0.0), atol=1e-5)
    assert_almost_equal(clip.w, Float32(5.3851648), atol=1e-5)
    assert_almost_equal(smoothstep_f32(0.0, 1.0, 0.5), Float32(0.5), atol=1e-5)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
"""


@dataclass(frozen=True)
class StandalonePackage:
    pkg_name: str
    short_name: str
    allowed_pkgs: tuple[str, ...]
    test_relpath: str | None  # None -> use MATH_SMOKE_MOJO
    src_root: str = "packages"
    more_tests: tuple[str, ...] = ()


PACKAGES: tuple[StandalonePackage, ...] = (
    StandalonePackage("malphas_math", "math", ("math",), None),
    StandalonePackage("malphas_vfs", "vfs", ("vfs",), "tests/test_vfs_standalone.mojo"),
    StandalonePackage("malphas_input", "input", ("input",), "tests/test_input_standalone.mojo"),
    StandalonePackage("stolas_ui", "ui", ("ui",), "deps/stolas/tests/test_ui_standalone.mojo", "deps/stolas/src"),
    StandalonePackage("phoenix_audio", "phx_audio", ("phx_audio",), "deps/phoenix/tests/test_audio.mojo", "deps/phoenix/src"),
    StandalonePackage("malphas_sirius", "sirius", ("math", "sirius"), "tests/test_sirius_standalone.mojo"),
    StandalonePackage("malphas_ecs", "ecs", ("math", "ecs"), "tests/test_ecs_standalone.mojo"),
    StandalonePackage(
        "malphas_physics", "physics", ("math", "physics"), "tests/test_physics_standalone.mojo",
        more_tests=(
            "tests/test_physics_solver.mojo", "tests/test_physics_joints.mojo", "tests/test_physics_drives.mojo",
            "tests/test_physics_queries.mojo", "tests/test_physics_hull.mojo", "tests/test_physics_mesh.mojo",
            "tests/test_physics_snapshot.mojo", "tests/test_physics_threads.mojo", "tests/test_physics_character.mojo",
            "tests/test_physics_batch.mojo", "tests/test_physics_stress.mojo",
        ),
    ),
    StandalonePackage(
        "malphas_animation", "animation", ("math", "animation"), "tests/test_animation_standalone.mojo",
        more_tests=("tests/test_animation_blend_tree.mojo", "tests/test_animation_ragdoll.mojo"),
    ),
    StandalonePackage("malphas_nav", "nav", ("math", "nav"), "tests/test_nav_standalone.mojo"),
    StandalonePackage("malphas_hud", "hud", ("math", "hud"), "tests/test_hud_standalone.mojo"),
    StandalonePackage("malphas_tween", "tween", ("math", "tween"), "tests/test_tween_standalone.mojo"),
    StandalonePackage("malphas_foley", "foley", ("math", "foley"), "tests/test_foley_standalone.mojo"),
    StandalonePackage("malphas_behavior", "behavior", ("math", "behavior"), "tests/test_behavior_standalone.mojo"),
    StandalonePackage("malphas_procgen", "procgen", ("math", "procgen"), "tests/test_procgen_standalone.mojo"),
)


def verify_package(root: Path, mojo_cmd: list[str], pkg_spec: StandalonePackage, pool: ThreadPoolExecutor) -> tuple[bool, float, str]:
    t0 = time.perf_counter()
    with tempfile.TemporaryDirectory(prefix=f"malphas_isolated_{pkg_spec.short_name}_") as tmp_str:
        tmp_root = Path(tmp_str)
        inc_dir = tmp_root / "inc"
        run_dir = tmp_root / "runner"
        inc_dir.mkdir(parents=True, exist_ok=True)
        run_dir.mkdir(parents=True, exist_ok=True)

        for pkg in pkg_spec.allowed_pkgs:
            src_pkg = root / pkg_spec.src_root / pkg
            if not src_pkg.is_dir():
                return False, 0.0, f"missing source package directory: {src_pkg}"
            shutil.copytree(
                src_pkg,
                inc_dir / pkg,
                ignore=shutil.ignore_patterns("__pycache__", "*.pyc"),
            )

        if pkg_spec.test_relpath is None:
            entry_path = run_dir / "test_math_standalone.mojo"
            entry_path.write_text(MATH_SMOKE_MOJO, encoding="utf-8")
            entries = [entry_path]
        else:
            entries = []
            for relpath in (pkg_spec.test_relpath, *pkg_spec.more_tests):
                src_test = root / relpath
                if not src_test.is_file():
                    return False, 0.0, f"missing standalone test file: {src_test}"
                entries.append(run_dir / src_test.name)
                shutil.copy2(src_test, entries[-1])

        def run_entry(job: tuple[Path, str]) -> subprocess.CompletedProcess[str]:
            entry, level = job
            return subprocess.run(
                [*mojo_cmd, "run", level, "--Werror", "-I", str(inc_dir), str(entry)],
                cwd=str(tmp_root),
                capture_output=True,
                text=True,
                check=False,
            )

        output = []
        for res in list(pool.map(run_entry, product(entries, OPT_LEVELS))):  # No run may outlive its directory
            if res.returncode != 0:
                detail = "\n".join((" ".join(res.args), res.stdout, res.stderr)).strip()
                return False, time.perf_counter() - t0, detail
            output.append(res.stdout.strip())
        return True, time.perf_counter() - t0, ("\n".join(output).strip() or "ok")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Verify that every Malphas standalone Mojo library compiles and passes tests in isolation."
    )
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root directory")
    args = parser.parse_args()

    root = args.root.resolve()
    try:
        mojo_cmd = resolve_mojo_executable(root)
    except FileNotFoundError as exc:
        print(f"FAIL STANDALONE PACKAGES | {exc}", file=sys.stderr)
        return 1

    print("=== Standalone Isolated Mojo Package Verification ===")
    passed = 0
    failed_names: list[str] = []

    # Each package has a thread that waits for its runs. The runs share one slot per CPU, limited by free memory.
    cpus = getattr(os, "process_cpu_count", os.cpu_count)()
    runs = ThreadPoolExecutor(shards_in_memory(cpus, mib=SUITE_MIB))
    results = ThreadPoolExecutor(len(PACKAGES)).map(lambda spec: verify_package(root, mojo_cmd, spec, runs), PACKAGES)
    for idx, (pkg_spec, (ok, elapsed, detail)) in enumerate(zip(PACKAGES, results), start=1):
        deps_str = ", ".join(pkg_spec.allowed_pkgs)
        if ok:
            passed += 1
            print(f"  [{idx}/{len(PACKAGES)}] {pkg_spec.pkg_name:<15} (isolated -I: {deps_str:<13}) PASS ({elapsed:.2f}s)")
        else:
            failed_names.append(pkg_spec.pkg_name)
            print(
                f"  [{idx}/{len(PACKAGES)}] {pkg_spec.pkg_name:<15} (isolated -I: {deps_str:<13}) FAIL ({elapsed:.2f}s)",
                file=sys.stderr,
            )
            print(f"--- {pkg_spec.pkg_name} failure output ---\n{detail}\n---", file=sys.stderr)

    names_csv = ", ".join(c.short_name for c in PACKAGES)
    if failed_names:
        print(
            f"\nFAIL STANDALONE PACKAGES | {passed}/{len(PACKAGES)} isolated Mojo packages verified "
            f"(failed: {', '.join(failed_names)})",
            file=sys.stderr,
        )
        return 1

    print(
        f"\nPASS STANDALONE PACKAGES | {passed}/{len(PACKAGES)} isolated Mojo packages verified ({names_csv})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
