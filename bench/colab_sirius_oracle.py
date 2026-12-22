#!/usr/bin/env python3
"""Sirius GI Ground-Truth Oracle (PSNR / RMSE / Energy Balance / NVIDIA FLIP).

Designed for both local regression checks (`--compare`, `--self-test`) and
Google Colab Plus (NVIDIA L4/A100) 2048-4096 spp Mitsuba 3 reference renders
(`--mitsuba-cornell`).
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path

import numpy as np


def _load_rgb_f32(path: Path) -> np.ndarray:
    ext = path.suffix.lower()
    if ext == ".ppm":
        raw = path.read_bytes()
        idx = 0
        tokens: list[bytes] = []
        while len(tokens) < 4:
            while idx < len(raw) and raw[idx] in b" \t\r\n":
                idx += 1
            if idx < len(raw) and raw[idx] == ord("#"):
                while idx < len(raw) and raw[idx] != ord("\n"):
                    idx += 1
                continue
            start = idx
            while idx < len(raw) and raw[idx] not in b" \t\r\n":
                idx += 1
            tokens.append(raw[start:idx])
        if tokens[0] != b"P6":
            raise ValueError(f"Unsupported PPM format {tokens[0]!r} in {path}")
        w, h, maxv = int(tokens[1]), int(tokens[2]), int(tokens[3])
        idx += 1  # single whitespace byte after maxval
        arr = np.frombuffer(raw, dtype=np.uint8, offset=idx, count=w * h * 3).reshape((h, w, 3))
        return arr.astype(np.float32) / float(maxv)

    from PIL import Image

    img = Image.open(path).convert("RGB")
    return np.asarray(img, dtype=np.float32) / 255.0


def _srgb_to_linear(img: np.ndarray) -> np.ndarray:
    return np.where(img <= 0.04045, img / 12.92, np.power(np.clip((img + 0.055) / 1.055, 0.0, 1.0), 2.4))


def _save_heatmap_png(err: np.ndarray, out_path: Path) -> None:
    from PIL import Image

    err = np.squeeze(np.asarray(err, dtype=np.float32))
    t = np.clip(err * 3.0, 0.0, 1.0)
    r = np.clip(1.5 - np.abs(4.0 * t - 3.0), 0.0, 1.0)
    g = np.clip(1.5 - np.abs(4.0 * t - 2.0), 0.0, 1.0)
    b = np.clip(1.5 - np.abs(4.0 * t - 1.0), 0.0, 1.0)
    rgb = (np.stack([r, g, b], axis=-1) * 255.0 + 0.5).astype(np.uint8)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    Image.fromarray(rgb, mode="RGB").save(out_path)


def evaluate_pair(ref: np.ndarray, test: np.ndarray, heatmap_out: Path | None = None) -> dict[str, float | None]:
    if ref.shape != test.shape:
        raise ValueError(f"Resolution mismatch: ref={ref.shape} vs test={test.shape}")
    diff = test - ref
    mse = float(np.mean(diff * diff))
    rmse = math.sqrt(mse)
    psnr = 99.0 if mse <= 1e-12 else float(-10.0 * math.log10(mse))

    ref_lin = _srgb_to_linear(np.clip(ref, 0.0, 1.0))
    tst_lin = _srgb_to_linear(np.clip(test, 0.0, 1.0))
    luma_w = np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)
    ref_l = np.tensordot(ref_lin, luma_w, axes=([-1], [0]))
    tst_l = np.tensordot(tst_lin, luma_w, axes=([-1], [0]))
    ref_mean = float(np.mean(ref_l))
    tst_mean = float(np.mean(tst_l))
    energy_ratio = tst_mean / max(ref_mean, 1e-6)

    per_px = np.sqrt(np.mean(diff * diff, axis=-1))
    p95_err = float(np.percentile(per_px, 95))
    p99_err = float(np.percentile(per_px, 99))

    flip_mean: float | None = None
    flip_p95: float | None = None
    flip_map = per_px
    try:
        import flip_evaluator  # type: ignore

        fmap, mean_val, _ = flip_evaluator.evaluate(ref, test, "LDR", applyMagma=False)
        fmap = np.squeeze(np.asarray(fmap, dtype=np.float32))
        flip_mean = float(mean_val)
        flip_p95 = float(np.percentile(fmap, 95))
        flip_map = fmap
    except ImportError:
        pass

    if heatmap_out is not None:
        _save_heatmap_png(flip_map, heatmap_out)

    return {
        "psnr_db": round(psnr, 3),
        "rmse": round(rmse, 6),
        "p95_err": round(p95_err, 6),
        "p99_err": round(p99_err, 6),
        "energy_ratio": round(energy_ratio, 4),
        "flip_mean": round(flip_mean, 5) if flip_mean is not None else None,
        "flip_p95": round(flip_p95, 5) if flip_p95 is not None else None,
    }


def render_mitsuba_cornell(out_png: Path, width: int, height: int, spp: int) -> None:
    """Renders an unbiased multi-bounce Cornell Box reference on Colab L4/A100 via Mitsuba 3."""
    import mitsuba as mi  # type: ignore

    for variant in ("cuda_ad_rgb", "llvm_ad_rgb", "scalar_rgb"):
        if variant in mi.variants():
            mi.set_variant(variant)
            print(f"MITSUBA ORACLE | variant={variant} res={width}x{height} spp={spp}")
            break

    scene_dict = {
        "type": "scene",
        "integrator": {"type": "path", "max_depth": 8, "rr_depth": 5},
        "sensor": {
            "type": "perspective",
            "fov": 45.0,
            "to_world": mi.ScalarTransform4f.look_at(origin=[0, 1.5, 4.2], target=[0, 1.5, 0], up=[0, 1, 0]),
            "sampler": {"type": "independent", "sample_count": spp},
            "film": {"type": "hdrfilm", "width": width, "height": height, "rfilter": {"type": "box"}},
        },
        "white": {"type": "diffuse", "reflectance": {"type": "rgb", "value": [0.73, 0.73, 0.73]}},
        "red": {"type": "diffuse", "reflectance": {"type": "rgb", "value": [0.65, 0.08, 0.08]}},
        "green": {"type": "diffuse", "reflectance": {"type": "rgb", "value": [0.12, 0.55, 0.14]}},
        "light_mat": {"type": "diffuse", "reflectance": {"type": "rgb", "value": [0.0, 0.0, 0.0]}},
        "floor": {
            "type": "rectangle",
            "to_world": mi.ScalarTransform4f.translate([0, 0, 0]).rotate([1, 0, 0], -90).scale(1.5),
            "bsdf": {"type": "ref", "id": "white"},
        },
        "ceiling": {
            "type": "rectangle",
            "to_world": mi.ScalarTransform4f.translate([0, 3, 0]).rotate([1, 0, 0], 90).scale(1.5),
            "bsdf": {"type": "ref", "id": "white"},
        },
        "back": {
            "type": "rectangle",
            "to_world": mi.ScalarTransform4f.translate([0, 1.5, -1.5]).scale(1.5),
            "bsdf": {"type": "ref", "id": "white"},
        },
        "left": {
            "type": "rectangle",
            "to_world": mi.ScalarTransform4f.translate([-1.5, 1.5, 0]).rotate([0, 1, 0], 90).scale(1.5),
            "bsdf": {"type": "ref", "id": "red"},
        },
        "right": {
            "type": "rectangle",
            "to_world": mi.ScalarTransform4f.translate([1.5, 1.5, 0]).rotate([0, 1, 0], -90).scale(1.5),
            "bsdf": {"type": "ref", "id": "green"},
        },
        "area_light": {
            "type": "rectangle",
            "to_world": mi.ScalarTransform4f.translate([0, 2.98, 0]).rotate([1, 0, 0], 90).scale(0.42),
            "bsdf": {"type": "ref", "id": "light_mat"},
            "emitter": {"type": "area", "radiance": {"type": "rgb", "value": [16.0, 14.5, 12.0]}},
        },
        "tall_box": {
            "type": "cube",
            "to_world": mi.ScalarTransform4f.translate([-0.48, 0.9, -0.35]).rotate([0, 1, 0], 20).scale([0.42, 0.9, 0.42]),
            "bsdf": {"type": "ref", "id": "white"},
        },
        "short_box": {
            "type": "cube",
            "to_world": mi.ScalarTransform4f.translate([0.52, 0.45, 0.35]).rotate([0, 1, 0], -18).scale([0.42, 0.45, 0.42]),
            "bsdf": {"type": "ref", "id": "white"},
        },
    }
    scene = mi.load_dict(scene_dict)
    bmp = mi.render(scene)
    out_png.parent.mkdir(parents=True, exist_ok=True)
    mi.util.write_bitmap(str(out_png), bmp)
    print(f"PASS MITSUBA ORACLE | wrote {out_png}")


def self_test() -> int:
    rng = np.random.default_rng(42)
    ref = np.clip(rng.uniform(0.1, 0.9, size=(64, 64, 3)).astype(np.float32), 0.0, 1.0)
    ident = evaluate_pair(ref, ref)
    assert ident["psnr_db"] == 99.0 and ident["rmse"] == 0.0 and ident["energy_ratio"] == 1.0, ident
    noisy = np.clip(ref + rng.normal(0.0, 0.02, size=ref.shape).astype(np.float32), 0.0, 1.0)
    res = evaluate_pair(ref, noisy)
    assert 30.0 < float(res["psnr_db"] or 0.0) < 38.0, res
    assert 0.97 < float(res["energy_ratio"] or 0.0) < 1.03, res
    print(f"PASS SIRIUS ORACLE SELF-TEST | ident_psnr={ident['psnr_db']} noisy_psnr={res['psnr_db']}dB energy={res['energy_ratio']}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--self-test", action="store_true", help="Run deterministic oracle metric self-test.")
    ap.add_argument("--compare", nargs=2, metavar=("REF", "TEST"), help="Compare reference vs Sirius image.")
    ap.add_argument("--heatmap", type=Path, help="Optional output PNG for error/FLIP heatmap.")
    ap.add_argument("--out-json", type=Path, help="Optional JSON metrics report path.")
    ap.add_argument("--mitsuba-cornell", type=Path, help="Render unbiased Mitsuba 3 Cornell Box reference PNG.")
    ap.add_argument("--width", type=int, default=1280)
    ap.add_argument("--height", type=int, default=720)
    ap.add_argument("--spp", type=int, default=2048)
    args = ap.parse_args()

    if args.self_test:
        return self_test()
    if args.mitsuba_cornell:
        render_mitsuba_cornell(args.mitsuba_cornell, args.width, args.height, args.spp)
    if args.compare:
        ref = _load_rgb_f32(Path(args.compare[0]))
        tst = _load_rgb_f32(Path(args.compare[1]))
        metrics = evaluate_pair(ref, tst, args.heatmap)
        print(json.dumps(metrics, indent=2))
        if args.out_json:
            args.out_json.parent.mkdir(parents=True, exist_ok=True)
            args.out_json.write_text(json.dumps(metrics, indent=2) + "\n", encoding="utf-8")
        return 0
    if not args.mitsuba_cornell:
        ap.print_help()
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
