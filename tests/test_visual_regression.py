"""Unit and live headless Vulkan regression tests for scripts/visual_diff.py."""

from __future__ import annotations

import base64
import json
import math
import os
import random
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS_DIR))
sys.path.insert(0, str(ROOT / "tests"))

from live_requirements import unavailable  # noqa: E402
from new_project import create_project  # noqa: E402
from visual_diff import (  # noqa: E402
    GOLDEN_SCALE,
    PpmImage,
    analyze_frame,
    build_diff_heatmap,
    compare_images,
    downsample,
    read_png,
    read_ppm,
    write_png,
    write_ppm,
)


NOT_BUILT = "build/verify/pal_posix, host-player core, shaders, or showcase.mpak not built"


def _make_gradient_image(width: int = 32, height: int = 24) -> PpmImage:
    buf = bytearray(width * height * 3)
    idx = 0
    for y in range(height):
        for x in range(width):
            buf[idx] = (x * 255) // max(1, width - 1)
            buf[idx + 1] = (y * 255) // max(1, height - 1)
            buf[idx + 2] = ((x + y) * 127) // max(1, width + height - 2)
            idx += 3
    return PpmImage(width=width, height=height, maxval=255, data=bytes(buf))


def _make_solid_image(rgb: tuple[int, int, int], width: int = 32, height: int = 24) -> PpmImage:
    return PpmImage(width=width, height=height, maxval=255, data=bytes(rgb) * (width * height))


def _run_cli(*cli_args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPTS_DIR / "visual_diff.py"), *cli_args],
        capture_output=True,
        text=True,
        check=False,
    )


def _lit_floor(emitter_normal: float, mirrored: bool, emission: float = 1.0) -> str:
    """glTF of a floor under a panel that shines down. A mirrored node draws the same panel: its mesh is mirrored too."""
    side = -1.0 if mirrored else 1.0
    quads = [
        [(-3, 0, -3), (-3, 0, 3), (3, 0, 3), (3, 0, -3)],
        [(-side, 1, -1), (side, 1, -1), (side, 1, 1), (-side, 1, 1)],
    ]
    corners = [[0, 1, 2, 0, 2, 3], [0, 2, 1, 0, 3, 2] if mirrored else [0, 1, 2, 0, 2, 3]]
    data = b"".join(struct.pack("<3f", *p) for quad in quads for p in quad)
    data += struct.pack("<3f", 0, 1, 0) * 4 + struct.pack("<3f", 0, emitter_normal, 0) * 4
    data += struct.pack("<12H", *corners[0], *corners[1])
    views = [(48 * i, 48) for i in range(4)] + [(192, 12), (204, 12)]
    meshes = [
        {"primitives": [{"attributes": {"POSITION": m, "NORMAL": 2 + m}, "indices": 4 + m, "material": m}]} for m in (0, 1)
    ]
    return json.dumps({
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0, 1]}],
        "nodes": [{"mesh": 0}, {"mesh": 1, "scale": [side, 1, 1]}], "meshes": meshes,
        "materials": [
            {"pbrMetallicRoughness": {"baseColorFactor": [0.7, 0.7, 0.7, 1], "metallicFactor": 0}},
            {"pbrMetallicRoughness": {"baseColorFactor": [0, 0, 0, 1], "metallicFactor": 0}, "emissiveFactor": [emission] * 3},
        ],
        "accessors": [
            {"bufferView": i, "componentType": 5126, "count": 4, "type": "VEC3", "min": lo, "max": hi}
            for i, (lo, hi) in enumerate([([-3, 0, -3], [3, 0, 3]), ([-1, 1, -1], [1, 1, 1])] + [([-1] * 3, [1] * 3)] * 2)
        ] + [{"bufferView": i, "componentType": 5123, "count": 6, "type": "SCALAR"} for i in (4, 5)],
        "bufferViews": [{"buffer": 0, "byteOffset": at, "byteLength": size} for at, size in views],
        "buffers": [{"byteLength": len(data), "uri": "data:application/octet-stream;base64," + base64.b64encode(data).decode()}],
    })


def _red_wall_behind_a_lamp() -> str:
    """glTF of a lamp that faces a red wall. The floor behind the lamp gets only the light that the wall sends back."""
    quads = [
        ([(-1, 0, 2), (-1, 0, -2), (-1, 3, -2), (-1, 3, 2)], (1, 0, 0), [0.8, 0.04, 0.04], 0),
        ([(-1, 0, 2), (2, 0, 2), (2, 0, -2), (-1, 0, -2)], (0, 1, 0), [0.8, 0.8, 0.8], 0),
        ([(0, 0, -1), (0, 0, 1), (0, 1, 1), (0, 1, -1)], (-1, 0, 0), [0, 0, 0], 80),
    ]
    data = b"".join(struct.pack("<3f", *p) for corners, *_ in quads for p in corners)
    data += b"".join(struct.pack("<3f", *normal) * 4 for _, normal, *_ in quads) + struct.pack("<6H", 0, 1, 2, 0, 2, 3)
    return json.dumps({
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0, 1, 2]}], "nodes": [{"mesh": i} for i in range(3)],
        "meshes": [{"primitives": [{"attributes": {"POSITION": i, "NORMAL": 3 + i}, "indices": 6, "material": i}]} for i in range(3)],
        "materials": [
            {"pbrMetallicRoughness": {"baseColorFactor": [*color, 1], "metallicFactor": 0}, "emissiveFactor": [min(light, 1)] * 3,
             "extensions": {"KHR_materials_emissive_strength": {"emissiveStrength": max(light, 1)}}}
            for _, _, color, light in quads
        ],
        "extensionsUsed": ["KHR_materials_emissive_strength"],
        "accessors": [
            {"bufferView": i, "componentType": 5126, "count": 4, "type": "VEC3",
             "min": [min(p[k] for p in q[0]) for k in range(3)], "max": [max(p[k] for p in q[0]) for k in range(3)]}
            for i, q in enumerate(quads)
        ] + [{"bufferView": 3 + i, "componentType": 5126, "count": 4, "type": "VEC3"} for i in range(3)]
        + [{"bufferView": 6, "componentType": 5123, "count": 6, "type": "SCALAR"}],
        "bufferViews": [{"buffer": 0, "byteOffset": 48 * i, "byteLength": 48} for i in range(6)]
        + [{"buffer": 0, "byteOffset": 288, "byteLength": 12}],
        "buffers": [{"byteLength": len(data), "uri": "data:application/octet-stream;base64," + base64.b64encode(data).decode()}],
    })


def _closed_room(stretch: float = 1.0) -> str:
    """glTF of a room of 6 x 3 x 6 m with walls half a metre thick, no opening and a translucent panel on each wall.
    `stretch` multiplies its length along Z and leaves the panels out."""
    data, normals, indices = b"", b"", b""
    for axis in range(3):
        for sign in (-1, 1):
            corners = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
            for a, b in corners if sign > 0 else corners[::-1]:
                point = [0.0, 0.0, 0.0]
                point[axis], point[(axis + 1) % 3], point[(axis + 2) % 3] = 0.5 * sign, 0.5 * a, 0.5 * b
                data += struct.pack("<3f", *point)
                normals += struct.pack("<3f", *(float(sign) if i == axis else 0.0 for i in range(3)))
            first = 4 * (2 * axis + (sign > 0))
            indices += struct.pack("<6H", *(first + i for i in (0, 1, 2, 0, 2, 3)))
    walls = [((0, -0.25, 0), (7, 0.5, 7)), ((0, 3.25, 0), (7, 0.5, 7))]
    walls += [((3.25 * s, 1.5, 0), (0.5, 4, 7)) for s in (-1, 1)] + [((0, 1.5, 3.25 * s), (7, 4, 0.5)) for s in (-1, 1)]
    panels = [((2.95 * s, 1.5, 0), (0.02, 1, 1)) for s in (-1, 1)] + [((0, 1.5, 2.95 * s), (1, 1, 0.02)) for s in (-1, 1)]
    blob = data + normals + indices
    return json.dumps({
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": list(range(10 if stretch == 1.0 else 6))}],
        "nodes": [
            {"mesh": mesh, "translation": (*at[:2], at[2] * stretch), "scale": (*size[:2], size[2] * stretch)}
            for mesh, boxes in ((0, walls), (1, panels)) for at, size in boxes
        ],
        "meshes": [
            {"primitives": [{"attributes": {"POSITION": 0, "NORMAL": 1}, "indices": 2, "material": m}]} for m in (0, 1)
        ],
        "materials": [
            {"pbrMetallicRoughness": {"baseColorFactor": [0.8, 0.8, 0.8, 1], "metallicFactor": 0}},
            {"pbrMetallicRoughness": {"baseColorFactor": [0.8, 0.8, 0.8, 0.5], "metallicFactor": 0}, "alphaMode": "BLEND"},
        ],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": 24, "type": "VEC3", "min": [-0.5] * 3, "max": [0.5] * 3},
            {"bufferView": 1, "componentType": 5126, "count": 24, "type": "VEC3"},
            {"bufferView": 2, "componentType": 5123, "count": 36, "type": "SCALAR"},
        ],
        "bufferViews": [
            {"buffer": 0, "byteOffset": 0, "byteLength": 288}, {"buffer": 0, "byteOffset": 288, "byteLength": 288},
            {"buffer": 0, "byteOffset": 576, "byteLength": 72},
        ],
        "buffers": [{"byteLength": len(blob), "uri": "data:application/octet-stream;base64," + base64.b64encode(blob).decode()}],
    })


def _yard_in_one_mesh(stretch: float) -> str:
    """glTF of a yard of 6 x 6 m with walls of 3 m, open to the sky. Its one mesh has a box that covers the inside.
    The mesh is `stretch` times lower than the yard, and its node makes up for it."""
    data, normals, indices = b"", b"", b""
    boxes = [((0, -0.25, 0), (7, 0.5, 7))]
    boxes += [((3.25 * s, 1.5, 0), (0.5, 3, 7)) for s in (-1, 1)] + [((0, 1.5, 3.25 * s), (6, 3, 0.5)) for s in (-1, 1)]
    count = 0
    for at, size in boxes:
        for axis in range(3):
            for sign in (-1, 1):
                corners = [(-1, -1), (1, -1), (1, 1), (-1, 1)]
                for a, b in corners if sign > 0 else corners[::-1]:
                    unit = [0.0, 0.0, 0.0]
                    unit[axis], unit[(axis + 1) % 3], unit[(axis + 2) % 3] = 0.5 * sign, 0.5 * a, 0.5 * b
                    data += struct.pack("<3f", *((c + u * s) / k for c, u, s, k in zip(at, unit, size, (1, stretch, 1))))
                    normals += struct.pack("<3f", *(float(sign) if i == axis else 0.0 for i in range(3)))
                indices += struct.pack("<6H", *(count + i for i in (0, 1, 2, 0, 2, 3)))
                count += 4
    blob = data + normals + indices
    return json.dumps({
        "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0, "scale": [1, stretch, 1]}],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "NORMAL": 1}, "indices": 2, "material": 0}]}],
        "materials": [{"pbrMetallicRoughness": {"baseColorFactor": [0.8, 0.8, 0.8, 1], "metallicFactor": 0}}],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": count, "type": "VEC3",
             "min": [-3.5, -0.5 / stretch, -3.5], "max": [3.5, 3 / stretch, 3.5]},
            {"bufferView": 1, "componentType": 5126, "count": count, "type": "VEC3"},
            {"bufferView": 2, "componentType": 5123, "count": len(indices) // 2, "type": "SCALAR"},
        ],
        "bufferViews": [
            {"buffer": 0, "byteOffset": 0, "byteLength": len(data)},
            {"buffer": 0, "byteOffset": len(data), "byteLength": len(normals)},
            {"buffer": 0, "byteOffset": len(data) + len(normals), "byteLength": len(indices)},
        ],
        "buffers": [{"byteLength": len(blob), "uri": "data:application/octet-stream;base64," + base64.b64encode(blob).decode()}],
    })


def _with_camera(scene: bytes, back: float = 0.0, **lens: float) -> bytes:
    """The starter scene with other values in the `SceneCamera`, and its entity moved back along the view."""
    data = bytearray(scene)
    at = data.index(struct.pack("<I3f", 0, 45.0, 0.1, 1000.0))  # The component: 12 fields, one after the other.
    for name, value in lens.items():
        field = ("proj_kind", "fov_deg", "near_z", "far_z", "ortho_height").index(name)
        struct.pack_into("<I" if name == "proj_kind" else "<f", data, at + 4 * field, value)
    eye, target = struct.unpack_from("<3f", data, 16), struct.unpack_from("<3f", data, 28)  # Of the saved orbit.
    payload, size = struct.unpack_from("<2Q", data, 72)
    for word in range(payload, payload + size, 4):  # The local and the world position of the entity.
        for axis in range(3):
            if back and abs(struct.unpack_from("<f", data, word)[0] - eye[axis]) < 2e-5:
                struct.pack_into("<f", data, word, eye[axis] + back * (eye[axis] - target[axis]) / math.dist(eye, target))
    checksum = 0xCBF29CE484222325
    for byte in data[96:payload + size]:
        checksum = (checksum ^ byte) * 0x100000001B3 % 2**64
    struct.pack_into("<Q", data, 88, checksum)
    return bytes(data)


def _find_lavapipe_icd() -> Path | None:
    for icd_dir in (Path("/usr/share/vulkan/icd.d"), Path("/etc/vulkan/icd.d")):
        if not icd_dir.is_dir():
            continue
        matches = sorted(icd_dir.glob("lvp_icd*.json"))
        if matches:
            return matches[0]
    return None


def _live_render_assets() -> tuple[Path, Path, Path, Path] | None:
    pal = ROOT / "build" / "verify" / "pal_posix"
    core = ROOT / "build" / "host-player" / "libmalphas_core.so"
    shaders = ROOT / "build" / "shaders"
    pak = ROOT / "build" / "assets" / "showcase.mpak"
    if pal.is_file() and core.is_file() and shaders.is_dir() and pak.is_file():
        return pal, core, shaders, pak
    return None


class VisualDiffUnitTests(unittest.TestCase):
    def test_identical_frames_psnr_inf_and_ssim_one(self) -> None:
        img = _make_gradient_image(40, 32)
        metrics = compare_images(img, img)
        self.assertEqual(metrics.mae, 0.0)
        self.assertEqual(metrics.rmse, 0.0)
        self.assertTrue(math.isinf(metrics.psnr))
        self.assertAlmostEqual(metrics.ssim, 1.0, places=9)
        self.assertEqual(metrics.max_abs_diff, 0)

        with tempfile.TemporaryDirectory() as tmp:
            p_a = Path(tmp) / "a.ppm"
            p_b = Path(tmp) / "b.ppm"
            write_ppm(p_a, img)
            write_ppm(p_b, img)
            res = _run_cli(
                "--compare", str(p_a), str(p_b),
                "--min-psnr", "50", "--min-ssim", "0.999", "--max-mae", "0.0", "--json",
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            report = json.loads(res.stdout)
            self.assertTrue(report["passed"])
            self.assertEqual(report["metrics"]["psnr_db"], "inf")
            self.assertAlmostEqual(report["metrics"]["ssim"], 1.0, places=6)

    def test_imperceptible_one_lsb_jitter_passes(self) -> None:
        ref = _make_gradient_image(48, 32)
        jittered = bytearray(ref.data)
        for i in range(0, len(jittered), 2):
            jittered[i] = min(255, jittered[i] + 1) if jittered[i] < 255 else jittered[i] - 1
        actual = PpmImage(ref.width, ref.height, 255, bytes(jittered))

        metrics = compare_images(actual, ref)
        self.assertGreater(metrics.psnr, 48.0)
        self.assertGreater(metrics.ssim, 0.995)
        self.assertLessEqual(metrics.mae, 0.51)
        self.assertEqual(metrics.max_abs_diff, 1)

        with tempfile.TemporaryDirectory() as tmp:
            p_act = Path(tmp) / "actual.ppm"
            p_ref = Path(tmp) / "ref.ppm"
            write_ppm(p_act, actual)
            write_ppm(p_ref, ref)
            res = _run_cli(
                "--compare", str(p_act), str(p_ref),
                "--min-psnr", "35.0", "--min-ssim", "0.98", "--max-mae", "2.0",
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("PASS COMPARE", res.stdout)

    def test_major_visual_regression_fails_with_clear_diagnostics(self) -> None:
        ref = _make_gradient_image(48, 32)
        corrupted = bytearray(ref.data)
        # Invert top half of the image to simulate a major shader/lighting regression.
        half = (ref.width * (ref.height // 2)) * 3
        for i in range(half):
            corrupted[i] = 255 - corrupted[i]
        actual = PpmImage(ref.width, ref.height, 255, bytes(corrupted))

        with tempfile.TemporaryDirectory() as tmp:
            p_act = Path(tmp) / "actual.ppm"
            p_ref = Path(tmp) / "ref.ppm"
            write_ppm(p_act, actual)
            write_ppm(p_ref, ref)
            res = _run_cli(
                "--compare", str(p_act), str(p_ref),
                "--min-psnr", "35.0", "--min-ssim", "0.98", "--max-mae", "5.0", "--json",
            )
            self.assertNotEqual(res.returncode, 0)
            report = json.loads(res.stdout)
            self.assertFalse(report["passed"])
            joined = " | ".join(report["errors"])
            self.assertIn("PSNR", joined)
            self.assertIn("SSIM", joined)
            self.assertIn("MAE", joined)

    def test_blank_black_and_solid_frames_fail_non_uniformity(self) -> None:
        for label, rgb in (("black", (0, 0, 0)), ("solid-red", (255, 0, 0)), ("white", (255, 255, 255))):
            with self.subTest(case=label):
                solid = _make_solid_image(rgb, 32, 24)
                stats = analyze_frame(solid)
                self.assertEqual(stats.stddev, 0.0)
                self.assertEqual(stats.distinct_colors, 1)

                with tempfile.TemporaryDirectory() as tmp:
                    path = Path(tmp) / f"{label}.ppm"
                    write_ppm(path, solid)
                    res = _run_cli(
                        "--check-frame", str(path),
                        "--width", "32", "--height", "24", "--min-stddev", "5.0", "--json",
                    )
                    self.assertNotEqual(res.returncode, 0)
                    report = json.loads(res.stdout)
                    self.assertFalse(report["passed"])
                    self.assertTrue(any("uniform/blank" in e for e in report["errors"]))

    def test_wrong_dimensions_rejected_in_check_and_compare(self) -> None:
        img_a = _make_gradient_image(32, 24)
        img_b = _make_gradient_image(40, 24)
        with tempfile.TemporaryDirectory() as tmp:
            p_a = Path(tmp) / "a.ppm"
            p_b = Path(tmp) / "b.ppm"
            write_ppm(p_a, img_a)
            write_ppm(p_b, img_b)

            res_check = _run_cli("--check-frame", str(p_a), "--width", "64", "--height", "24")
            self.assertNotEqual(res_check.returncode, 0)
            self.assertIn("width mismatch", res_check.stdout)

            res_cmp = _run_cli("--compare", str(p_a), str(p_b))
            self.assertNotEqual(res_cmp.returncode, 0)
            self.assertIn("dimension mismatch", res_cmp.stdout)

    def test_corrupt_and_commented_ppm_handling(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            # Valid P6 with header comments must parse cleanly.
            commented = Path(tmp) / "commented.ppm"
            commented.write_bytes(b"P6\n# synthetic test\n2 2\n# max\n255\n" + bytes(range(12)))
            parsed = read_ppm(commented)
            self.assertEqual((parsed.width, parsed.height), (2, 2))
            self.assertEqual(parsed.data, bytes(range(12)))

            corrupt_cases = {
                "bad-magic": b"P3\n2 2\n255\n" + bytes(12),
                "truncated": b"P6\n4 4\n255\n" + bytes(10),
                "trailing-bytes": b"P6\n2 2\n255\n" + bytes(15),
                "bad-maxval": b"P6\n2 2\n65535\n" + bytes(12),
                "zero-dim": b"P6\n0 2\n255\n",
                "too-short": b"P6\n",
            }
            for name, raw in corrupt_cases.items():
                with self.subTest(case=name):
                    bad = Path(tmp) / f"{name}.ppm"
                    bad.write_bytes(raw)
                    with self.assertRaises(ValueError):
                        read_ppm(bad)
                    res = _run_cli("--check-frame", str(bad))
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn("FAIL CHECK-FRAME", res.stdout)

    def test_diff_heatmap_and_png_export(self) -> None:
        ref = _make_gradient_image(30, 18)  # Non-multiple of 8 exercises partial SSIM blocks too.
        modified = bytearray(ref.data)
        # Modify a single 4x4 patch in the top-left corner.
        for y in range(4):
            for x in range(4):
                off = (y * ref.width + x) * 3
                modified[off] = 255 - modified[off]
        actual = PpmImage(ref.width, ref.height, 255, bytes(modified))

        same_heat = build_diff_heatmap(ref, ref)
        self.assertEqual(set(same_heat.data), {0})

        with tempfile.TemporaryDirectory() as tmp:
            p_act = Path(tmp) / "act.ppm"
            p_ref = Path(tmp) / "ref.ppm"
            p_diff = Path(tmp) / "diff.ppm"
            p_png = Path(tmp) / "act.png"
            write_ppm(p_act, actual)
            write_ppm(p_ref, ref)

            res = _run_cli("--compare", str(p_act), str(p_ref), "--diff-out", str(p_diff))
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            diff_img = read_ppm(p_diff)
            self.assertEqual((diff_img.width, diff_img.height), (ref.width, ref.height))
            # Corner pixel (0, 0) differs strongly; bottom-right pixel is identical (0, 0, 0).
            self.assertNotEqual(diff_img.data[0:3], b"\x00\x00\x00")
            self.assertEqual(diff_img.data[-3:], b"\x00\x00\x00")

            res_png = _run_cli("--to-png", str(p_act), str(p_png))
            self.assertEqual(res_png.returncode, 0, res_png.stdout + res_png.stderr)
            raw_png = p_png.read_bytes()
            self.assertTrue(raw_png.startswith(b"\x89PNG\r\n\x1a\n"))
            self.assertIn(b"IHDR", raw_png)
            self.assertIn(b"IEND", raw_png)
            # Also verify direct API write_png produces identical bytes.
            p_png_api = Path(tmp) / "api.png"
            write_png(p_png_api, actual)
            self.assertEqual(p_png_api.read_bytes(), raw_png)

    def test_luma_clipping_and_min_diff_gates(self) -> None:
        grad = _make_gradient_image(32, 24)
        bright = _make_solid_image((255, 255, 255), 32, 24)
        with tempfile.TemporaryDirectory() as tmp:
            p_grad = Path(tmp) / "grad.ppm"
            p_bright = Path(tmp) / "bright.ppm"
            write_ppm(p_grad, grad)
            write_ppm(p_bright, bright)

            ok = _run_cli(
                "--check-frame", str(p_grad), "--min-stddev", "5.0",
                "--min-mean-luma", "20.0", "--max-mean-luma", "220.0", "--max-clipped-pct", "5.0", "--json",
            )
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)

            bad = _run_cli(
                "--check-frame", str(p_bright), "--min-stddev", "0.0", "--min-distinct", "1",
                "--max-mean-luma", "220.0", "--max-clipped-pct", "10.0", "--json",
            )
            self.assertNotEqual(bad.returncode, 0)
            rep = json.loads(bad.stdout)
            joined = " | ".join(rep["errors"])
            self.assertIn("overexposed", joined)
            self.assertIn("white clipping", joined)

            same_fail = _run_cli("--compare", str(p_grad), str(p_grad), "--min-diff-mae", "2.0", "--json")
            self.assertNotEqual(same_fail.returncode, 0)
            diff_ok = _run_cli("--compare", str(p_grad), str(p_bright), "--min-diff-mae", "2.0", "--json")
            self.assertEqual(diff_ok.returncode, 0, diff_ok.stdout + diff_ok.stderr)

    def test_swapped_or_inverted_colors_fail_the_warm_frame_gate(self) -> None:
        warm = (49, 44, 33)
        cases = {"warm": (warm, 0), "swapped": (warm[::-1], 1), "inverted": (tuple(255 - c for c in warm), 1)}
        with tempfile.TemporaryDirectory() as tmp:
            for name, (color, rc) in cases.items():
                path = Path(tmp) / f"{name}.ppm"
                write_ppm(path, _make_solid_image(color, 16, 16))
                res = _run_cli(
                    "--check-frame", str(path), "--min-stddev", "0.0", "--min-distinct", "1",
                    "--min-red-minus-blue", "8.0",
                )
                self.assertEqual(res.returncode, rc, f"{name}: {res.stdout}{res.stderr}")

    def test_golden_passes_grain_and_fails_small_or_global_regressions(self) -> None:
        base = _make_gradient_image(640, 360)
        rng = random.Random(7)
        grain = bytes(min(255, max(0, v + rng.randint(-8, 8))) for v in base.data)
        dimmed = bytes(v * 98 // 100 for v in base.data)
        lost_object = bytearray(base.data)
        for y in range(160, 200):
            lost_object[(y * 640 + 320) * 3 : (y * 640 + 360) * 3] = bytes(40 * 3)
        cases = {"grain": (grain, []), "dimmed": (dimmed, ["MAE"]), "lost_object": (bytes(lost_object), ["worst"])}
        with tempfile.TemporaryDirectory() as tmp:
            source, golden = Path(tmp) / "base.ppm", Path(tmp) / "golden.png"
            write_ppm(source, base)
            updated = _run_cli("--update-golden", str(source), str(golden))
            self.assertEqual(updated.returncode, 0, updated.stdout + updated.stderr)
            self.assertEqual(read_png(golden), downsample(base, GOLDEN_SCALE))
            for name, (data, failures) in cases.items():
                actual = Path(tmp) / f"{name}.ppm"
                write_ppm(actual, PpmImage(640, 360, 255, data))
                res = _run_cli("--golden", str(actual), str(golden), "--json")
                errors = json.loads(res.stdout)["errors"]
                self.assertEqual([error.split()[0] for error in errors], failures, name)
                self.assertEqual(res.returncode, int(bool(failures)), name)

            write_ppm(source, _make_gradient_image(320, 180))
            self.assertIn("dimension mismatch", _run_cli("--golden", str(source), str(golden)).stdout)
            golden.write_bytes(golden.read_bytes()[:60])
            self.assertIn("corrupt PNG", _run_cli("--golden", str(actual), str(golden)).stdout)


class LiveHeadlessVulkanTests(unittest.TestCase):
    def _render(self, out_ppm: Path, env: dict[str, str], *args: str) -> PpmImage:
        pal, core, shaders, _ = _live_render_assets()
        cmd = [
            str(pal), "--core", str(core), "--shaders", str(shaders), "--headless-render",
            "--width", "640", "--height", "360", "--max-frames", "3", "--swarm", "0", "--hide-ui",
            "--screenshot", str(out_ppm), *args,
        ]
        proc = subprocess.run(
            cmd, env={**os.environ, **env}, capture_output=True, text=True, timeout=180, check=False
        )
        if proc.returncode != 0 and "requires Vulkan" in proc.stdout + proc.stderr:
            unavailable("no Vulkan 1.3 device")
        self.assertEqual(proc.returncode, 0, f"{out_ppm.stem} render failed:\n{proc.stdout}\n{proc.stderr}")
        self.assertTrue(out_ppm.is_file(), f"no {out_ppm.name}")
        self.log = proc.stdout + proc.stderr
        return read_ppm(out_ppm)

    def _run_headless_consistency(self, extra_env: dict[str, str], label: str) -> None:
        assets = _live_render_assets()
        if assets is None:
            unavailable(NOT_BUILT)
        with tempfile.TemporaryDirectory() as tmp:
            img_a, img_b = (
                self._render(Path(tmp) / f"{label}_{run}.ppm", extra_env, "--pak", str(assets[3])) for run in "ab"
            )
            self.assertEqual((img_a.width, img_a.height), (640, 360))
            self.assertEqual((img_b.width, img_b.height), (640, 360))

            stats_a = analyze_frame(img_a)
            self.assertGreaterEqual(
                stats_a.mean_rgb[0] - stats_a.mean_rgb[2], 8.0, f"{label} swapped or inverted the showcase colors"
            )
            self.assertGreaterEqual(stats_a.stddev, 5.0, f"{label} rendered a blank/uniform frame")
            self.assertGreaterEqual(stats_a.distinct_colors, 32, f"{label} rendered too few colors")

            metrics = compare_images(img_a, img_b)
            self.assertGreaterEqual(
                metrics.psnr,
                35.0,
                f"{label} temporal drift: PSNR={metrics.psnr:.2f} dB, SSIM={metrics.ssim:.5f}",
            )
            self.assertGreaterEqual(
                metrics.ssim,
                0.98,
                f"{label} structural drift: PSNR={metrics.psnr:.2f} dB, SSIM={metrics.ssim:.5f}",
            )

    def test_live_headless_vulkan_hardware_or_default(self) -> None:
        if _live_render_assets() is None:
            unavailable(NOT_BUILT)
        self._run_headless_consistency({}, "default_vk")

    def test_live_project_without_built_systems_shows_its_scene_through_its_camera(self) -> None:
        """The field of view and the projection of the `SceneCamera` reach the frame."""
        if _live_render_assets() is None:
            unavailable(NOT_BUILT)
        flat = {"proj_kind": 1, "ortho_height": 5.8}
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp) / "game"
            create_project(project)
            scene = (project / "main.mscene").read_bytes()
            orbit = ",".join(map(str, struct.unpack_from("<6f", scene, 16)))

            def view(name: str, camera: dict[str, float], *args: str) -> PpmImage:
                (project / "main.mscene").write_bytes(_with_camera(scene, **camera))
                return self._render(Path(tmp) / f"{name}.ppm", {}, "--pak", "@builtin", "--project", str(project), *args)

            demo = self._render(Path(tmp) / "demo.ppm", {}, "--pak", "@builtin")
            views = {"45": view("45", {}), "90": view("90", {"fov_deg": 90.0}), "flat": view("flat", flat)}
            self.assertLess(compare_images(demo, views["45"]).psnr, 30.0, "the Player drew its own scene")
            for degrees in ("45", "90"):
                same = view(f"reference_{degrees}", {}, "--cam-lookat", f"{orbit},{degrees}")
                self.assertGreater(compare_images(views[degrees], same).psnr, 40.0, f"{degrees} degrees")
            for one, other in (("45", "90"), ("45", "flat"), ("90", "flat")):
                self.assertLess(compare_images(views[one], views[other]).psnr, 20.0, f"{one} and {other} look alike")
            # From farther away, an orthographic view shows the same and a perspective one does not.
            self.assertGreater(compare_images(views["flat"], view("flat_far", {"back": 5.0, **flat})).psnr, 32.0)
            self.assertLess(compare_images(views["45"], view("45_far", {"back": 5.0})).psnr, 20.0)

    def test_live_project_without_its_scene_stops_the_player(self) -> None:
        assets = _live_render_assets()
        if assets is None:
            unavailable(NOT_BUILT)
        pal, core, shaders, _ = assets
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp) / "game"
            create_project(project)
            (project / "main.mscene").unlink()
            proc = subprocess.run([
                str(pal), "--core", str(core), "--shaders", str(shaders), "--headless-render",
                "--pak", "@builtin", "--project", str(project),
            ], capture_output=True, text=True, timeout=180, check=False)
        self.assertEqual(proc.returncode, 3, proc.stdout + proc.stderr)
        self.assertIn("Cannot load the first scene of malphas.project", proc.stdout)

    def test_live_emitter_lights_the_side_of_its_winding(self) -> None:
        """Vertex normals that point to the back, or a mirrored instance, do not turn a light around."""
        if _live_render_assets() is None:
            unavailable(NOT_BUILT)
        panels = {"plain": (-1.0, False), "normals": (1.0, False), "mirrored": (-1.0, True)}
        with tempfile.TemporaryDirectory() as tmp:
            night = Path(tmp) / "night.hdr"
            night.write_bytes(b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" + bytes(4 * 8 * 4))
            for name, panel in panels.items():
                (Path(tmp) / f"{name}.gltf").write_text(_lit_floor(*panel), encoding="utf-8")
                subprocess.run([
                    sys.executable, str(SCRIPTS_DIR / "malphas_baker.py"), "--instanced",
                    "--in", f"{tmp}/{name}.gltf", "--out", f"{tmp}/{name}.mpak",
                ], check=True, capture_output=True)
            for env in [{}] if "MALPHAS_DISABLE_RT" in os.environ else [{}, {"MALPHAS_DISABLE_RT": "1"}]:
                plain, *others = (
                    self._render(
                        Path(tmp) / f"{name}.ppm", env, "--pak", f"{tmp}/{name}.mpak", "--no-sun", "--no-local-lights",
                        "--hdri", str(night), "--fixed-ev100", "0", "--cam-lookat", "0,2.2,4.5,0,0,0,50",
                    ) for name in panels
                )
                for name, image in zip(list(panels)[1:], others):
                    self.assertGreater(compare_images(plain, image).psnr, 40.0, f"{name} {env}")

    def test_live_bounced_light_takes_the_color_of_the_wall(self) -> None:
        if _live_render_assets() is None:
            unavailable(NOT_BUILT)
        with tempfile.TemporaryDirectory() as tmp:
            night = Path(tmp) / "night.hdr"
            night.write_bytes(b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" + bytes(4 * 8 * 4))
            (Path(tmp) / "red.gltf").write_text(_red_wall_behind_a_lamp(), encoding="utf-8")
            subprocess.run([
                sys.executable, str(SCRIPTS_DIR / "malphas_baker.py"), "--instanced",
                "--in", f"{tmp}/red.gltf", "--out", f"{tmp}/red.mpak",
            ], check=True, capture_output=True)
            for env in [{}] if "MALPHAS_DISABLE_RT" in os.environ else [{}, {"MALPHAS_DISABLE_RT": "1"}]:
                floor = self._render(
                    Path(tmp) / "red.ppm", env, "--pak", f"{tmp}/red.mpak", "--no-sun", "--no-local-lights", "--hdri", str(night),
                    "--fixed-ev100", "0", "--cam-lookat", "1.2,1.5,0.01,1.2,0,0,40", "--width", "160", "--height", "90",
                    "--max-frames", "16",
                ).data
                red, green = sum(floor[0::3]) / len(floor[0::3]), sum(floor[1::3]) / len(floor[1::3])
                self.assertGreater(red, 16.0, str(env))
                self.assertGreater(red, 2.0 * green, str(env))

    def test_live_dim_scene_is_shown_dimmer_and_visible(self) -> None:
        if _live_render_assets() is None:
            unavailable(NOT_BUILT)
        luma = {}
        with tempfile.TemporaryDirectory() as tmp:
            night = Path(tmp) / "night.hdr"
            night.write_bytes(b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" + bytes(4 * 8 * 4))
            for light in (1.0, 1 / 16):
                (Path(tmp) / "floor.gltf").write_text(_lit_floor(-1.0, False, light), encoding="utf-8")
                subprocess.run([
                    sys.executable, str(SCRIPTS_DIR / "malphas_baker.py"), "--instanced",
                    "--in", f"{tmp}/floor.gltf", "--out", f"{tmp}/floor.mpak",
                ], check=True, capture_output=True)
                image = self._render(
                    Path(tmp) / "floor.ppm", {}, "--pak", f"{tmp}/floor.mpak", "--no-sun", "--no-local-lights",
                    "--hdri", str(night), "--cam-lookat", "0,2.2,4.5,0,0,0,50",
                    "--width", "160", "--height", "90", "--max-frames", "120",
                )
                luma[light] = analyze_frame(image).mean_luma
        self.assertGreater(luma[1 / 16], 0.3 * luma[1.0])
        self.assertLess(luma[1 / 16], 0.9 * luma[1.0])

    def test_live_closed_room_stays_dark_under_a_bright_sky(self) -> None:
        """Nothing lets the sky or the sun in, whichever way a wall faces, at every edge and on translucent panels."""
        if _live_render_assets() is None:
            unavailable(NOT_BUILT)
        with tempfile.TemporaryDirectory() as tmp:
            day = Path(tmp) / "day.hdr"
            day.write_bytes(b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" + bytes([128, 128, 128, 129]) * 32)
            for name, stretch in {"room": 1.0, "hall": 15.0}.items():
                (Path(tmp) / f"{name}.gltf").write_text(_closed_room(stretch), encoding="utf-8")
                subprocess.run([
                    sys.executable, str(SCRIPTS_DIR / "malphas_baker.py"), "--instanced",
                    "--in", f"{tmp}/{name}.gltf", "--out", f"{tmp}/{name}.mpak",
                ], check=True, capture_output=True)
            for env in [{}] if "MALPHAS_DISABLE_RT" in os.environ else [{}, {"MALPHAS_DISABLE_RT": "1"}]:
                # The far half of the hall lies beyond the 30 m that the distance field covers.
                for name, pack, view in (
                    ("+z", "room", "0,1.6,0,0.4,1.2,3,80"), ("-z", "room", "0,1.6,0,0.4,1.2,-3,80"),
                    ("+x", "room", "0,1.6,0,3,1.2,0.4,80"), ("-x", "room", "0,1.6,0,-3,1.2,0.4,80"),
                    ("the end of the hall", "hall", "0,1.6,40,0,1.5,-40,30"),
                ):
                    image = self._render(
                        Path(tmp) / "room.ppm", env, "--pak", f"{tmp}/{pack}.mpak", "--sun", "0.5,0.7,0.5", "--no-local-lights",
                        "--hdri", str(day), "--fixed-ev100", "0", "--cam-lookat", view,
                    )
                    self.assertLess(sum(image.data) / len(image.data), 1.0, f"looking to {name} {env}")
                    if pack == "room":  # a pixel of the far edges can fall outside the hall
                        self.assertLess(max(image.data), 64, f"looking to {name} {env}")

    def test_live_yard_in_one_mesh_is_lit_without_ray_tracing(self) -> None:
        """The box of the mesh covers the yard, and only its distance volume says that the sky gets in."""
        if _live_render_assets() is None:
            unavailable(NOT_BUILT)
        with tempfile.TemporaryDirectory() as tmp:
            day = Path(tmp) / "day.hdr"
            day.write_bytes(b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" + bytes([128, 128, 128, 129]) * 32)
            for stretch in (1.0, 10.0):
                (Path(tmp) / "yard.gltf").write_text(_yard_in_one_mesh(stretch), encoding="utf-8")
                subprocess.run([
                    sys.executable, str(SCRIPTS_DIR / "malphas_baker.py"), "--instanced",
                    "--in", f"{tmp}/yard.gltf", "--out", f"{tmp}/yard.mpak",
                ], check=True, capture_output=True)
                image = self._render(
                    Path(tmp) / "yard.ppm", {"MALPHAS_DISABLE_RT": "1"}, "--pak", f"{tmp}/yard.mpak", "--no-sun",
                    "--no-local-lights", "--hdri", str(day), "--fixed-ev100", "0", "--cam-lookat", "0,2.2,2.5,0,0,-2,60",
                    "--width", "160", "--height", "90", "--max-frames", "24",
                )
                self.assertGreater(analyze_frame(image).mean_luma, 60.0, f"stretched {stretch} times")

    def test_live_headless_vulkan_lavapipe(self) -> None:
        if _live_render_assets() is None:
            unavailable(NOT_BUILT)
        icd = _find_lavapipe_icd()
        if icd is None:
            unavailable("Lavapipe ICD (/usr/share/vulkan/icd.d/lvp_icd*.json) not installed")
        self._run_headless_consistency(
            {"VK_ICD_FILENAMES": str(icd), "MALPHAS_DISABLE_RT": "1"},
            "lavapipe",
        )

    def test_live_lavapipe_renders_with_ray_query_and_no_validation_errors(self) -> None:
        assets = _live_render_assets()
        if assets is None:
            unavailable(NOT_BUILT)
        icd = _find_lavapipe_icd()
        if icd is None:
            unavailable("Lavapipe ICD (/usr/share/vulkan/icd.d/lvp_icd*.json) not installed")
        sys.path.insert(0, str(ROOT / "bench"))
        from run_golden_master import RE_RT, RE_VALIDATION, SYNC_VALIDATION_ENV, VALIDATION_LAYER, has_validation_layer

        if not has_validation_layer():
            unavailable(f"{VALIDATION_LAYER} not installed")
        env = {"VK_ICD_FILENAMES": str(icd), "MALPHAS_GPU_TELEMETRY": "1", **SYNC_VALIDATION_ENV}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ):
            os.environ.pop("MALPHAS_DISABLE_RT", None)  # the workflow sets it for every other test
            stats = analyze_frame(self._render(
                Path(tmp) / "lavapipe_rt.ppm", env, "--pak", str(assets[3]), "--fixed-ev100", "0", "--width", "320", "--height", "180",
            ))
        self.assertIn("llvmpipe", self.log)
        used = [(rt, int(blas) > 0) for rt, blas in RE_RT.findall(self.log)]
        self.assertEqual(used, [("1", True)], f"not rendered with ray query and a BLAS:\n{self.log}")
        self.assertEqual(RE_VALIDATION.findall(self.log), [])
        self.assertGreaterEqual(stats.stddev, 5.0)
        self.assertGreaterEqual(stats.mean_rgb[0] - stats.mean_rgb[2], 8.0)


if __name__ == "__main__":
    unittest.main()
