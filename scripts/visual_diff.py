#!/usr/bin/env python3
"""Stdlib-only P6 PPM visual regression checker and perceptual diff tool."""

from __future__ import annotations

import argparse
import json
import math
import operator
import struct
import sys
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

SSIM_C1 = (0.01 * 255.0) ** 2
SSIM_C2 = (0.03 * 255.0) ** 2
_ASCII_WS = frozenset(b" \t\r\n\v\f")

# Golden limits sit between the drift across Mesa 25.2 and 26.3, vector widths and core counts
# (MAE 0.75, tile 4.8, SSIM 0.985) and the mildest shading fault they must catch (MAE 1.27).
GOLDEN_SCALE = 4
GOLDEN_TILE = 10
GOLDEN_MAX_MAE = 1.1
GOLDEN_MAX_TILE_MAE = 8.0
GOLDEN_MIN_SSIM = 0.975


@dataclass(frozen=True)
class PpmImage:
    """Decoded 8-bit binary RGB P6 PPM image."""

    width: int
    height: int
    maxval: int
    data: bytes


@dataclass(frozen=True)
class FrameStats:
    """Per-frame intensity and spatial non-uniformity statistics."""

    width: int
    height: int
    mean_rgb: tuple[float, float, float]
    stddev_rgb: tuple[float, float, float]
    stddev: float
    min_val: int
    max_val: int
    distinct_colors: int
    mean_luma: float = 0.0
    clipped_white_pct: float = 0.0

    def to_dict(self) -> dict[str, Any]:
        return {
            "width": self.width,
            "height": self.height,
            "mean_rgb": [round(v, 4) for v in self.mean_rgb],
            "mean_luma": round(self.mean_luma, 4),
            "stddev_rgb": [round(v, 4) for v in self.stddev_rgb],
            "stddev": round(self.stddev, 4),
            "min_val": self.min_val,
            "max_val": self.max_val,
            "distinct_colors": self.distinct_colors,
            "clipped_white_pct": round(self.clipped_white_pct, 4),
        }


@dataclass(frozen=True)
class CompareMetrics:
    """Pixel and perceptual similarity metrics between two RGB frames."""

    width: int
    height: int
    mae: float
    rmse: float
    psnr: float
    ssim: float
    ssim_rgb: tuple[float, float, float]
    max_abs_diff: int
    actual_stats: FrameStats
    reference_stats: FrameStats

    def to_dict(self) -> dict[str, Any]:
        psnr_json: float | str = "inf" if math.isinf(self.psnr) else round(self.psnr, 4)
        return {
            "width": self.width,
            "height": self.height,
            "mae": round(self.mae, 6),
            "rmse": round(self.rmse, 6),
            "psnr_db": psnr_json,
            "ssim": round(self.ssim, 6),
            "ssim_rgb": [round(v, 6) for v in self.ssim_rgb],
            "max_abs_diff": self.max_abs_diff,
            "actual": self.actual_stats.to_dict(),
            "reference": self.reference_stats.to_dict(),
        }


def _next_header_token(raw: bytes, pos: int) -> tuple[bytes, int]:
    """Read one Netpbm ASCII header token, skipping whitespace and # comments."""
    n = len(raw)
    while pos < n:
        b = raw[pos]
        if b in _ASCII_WS:
            pos += 1
        elif b == ord("#"):
            nl = raw.find(b"\n", pos)
            if nl == -1:
                raise ValueError("Unterminated comment in PPM header")
            pos = nl + 1
        else:
            break
    if pos >= n:
        raise ValueError("Unexpected EOF while parsing PPM header")
    start = pos
    while pos < n and raw[pos] not in _ASCII_WS and raw[pos] != ord("#"):
        pos += 1
    return raw[start:pos], pos


def read_ppm(path: Path) -> PpmImage:
    """Parse an 8-bit binary P6 PPM image with strict header and payload validation."""
    raw = path.read_bytes()
    if len(raw) < 11:
        raise ValueError(f"{path}: file too small to be a valid P6 PPM ({len(raw)} bytes)")

    magic, pos = _next_header_token(raw, 0)
    if magic != b"P6":
        raise ValueError(f"{path}: unsupported PPM magic {magic!r} (expected b'P6')")

    w_tok, pos = _next_header_token(raw, pos)
    h_tok, pos = _next_header_token(raw, pos)
    m_tok, pos = _next_header_token(raw, pos)

    try:
        width = int(w_tok)
        height = int(h_tok)
        maxval = int(m_tok)
    except ValueError as exc:
        raise ValueError(
            f"{path}: non-integer PPM header values ({w_tok!r}, {h_tok!r}, {m_tok!r})"
        ) from exc

    if width <= 0 or height <= 0:
        raise ValueError(f"{path}: invalid PPM dimensions {width}x{height}")
    if maxval != 255:
        raise ValueError(f"{path}: unsupported PPM maxval {maxval} (expected 255)")

    if pos >= len(raw) or raw[pos] not in _ASCII_WS:
        raise ValueError(f"{path}: missing single whitespace delimiter after maxval")
    pos += 1

    payload = raw[pos:]
    expected = width * height * 3
    if len(payload) != expected:
        raise ValueError(
            f"{path}: corrupt PPM payload size {len(payload)} bytes "
            f"(expected {expected} for {width}x{height} RGB)"
        )
    return PpmImage(width=width, height=height, maxval=maxval, data=payload)


def write_ppm(path: Path, image: PpmImage) -> None:
    """Write an 8-bit binary P6 PPM image."""
    expected = image.width * image.height * 3
    if len(image.data) != expected:
        raise ValueError(f"Pixel buffer size {len(image.data)} != {expected}")
    path.parent.mkdir(parents=True, exist_ok=True)
    header = f"P6\n{image.width} {image.height}\n{image.maxval}\n".encode("ascii")
    path.write_bytes(header + image.data)


def _png_chunk(tag: bytes, payload: bytes) -> bytes:
    crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
    return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", crc)


def write_png(path: Path, image: PpmImage) -> None:
    """Write an 8-bit RGB PNG using only Python stdlib zlib/struct."""
    stride = image.width * 3
    rows = bytearray((stride + 1) * image.height)
    mv = memoryview(image.data)
    dst = 0
    for y in range(image.height):
        rows[dst] = 0
        src = y * stride
        rows[dst + 1 : dst + 1 + stride] = mv[src : src + stride]
        dst += stride + 1

    ihdr = struct.pack(">IIBBBBB", image.width, image.height, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(rows), level=6)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", idat)
        + _png_chunk(b"IEND", b"")
    )
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(png)


def read_png(path: Path) -> PpmImage:
    """Read back the unfiltered 8-bit RGB PNG that write_png produces."""
    raw = path.read_bytes()
    if raw[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"{path}: not a PNG file")
    chunks: dict[bytes, bytes] = {}
    pos = 8
    while pos + 12 <= len(raw):
        size = struct.unpack_from(">I", raw, pos)[0]
        tag = raw[pos + 4 : pos + 8]
        chunks[tag] = chunks.get(tag, b"") + raw[pos + 8 : pos + 8 + size]
        pos += size + 12
    try:
        width, height, *fmt = struct.unpack(">IIBBBBB", chunks[b"IHDR"])
        rows = zlib.decompress(chunks[b"IDAT"])
    except (KeyError, struct.error, zlib.error) as exc:
        raise ValueError(f"{path}: corrupt PNG ({exc!r})") from exc
    stride = width * 3 + 1
    if fmt != [8, 2, 0, 0, 0] or len(rows) != stride * height or any(rows[::stride]):
        raise ValueError(f"{path}: not an unfiltered 8-bit RGB PNG, write it with --update-golden")
    data = b"".join(rows[y * stride + 1 : (y + 1) * stride] for y in range(height))
    return PpmImage(width=width, height=height, maxval=255, data=data)


def downsample(image: PpmImage, scale: int) -> PpmImage:
    """Average scale x scale pixel boxes, which removes most of the per-pixel GI noise."""
    if image.width % scale or image.height % scale:
        raise ValueError(f"{image.width}x{image.height} is not a multiple of {scale}")
    width, height = image.width // scale, image.height // scale
    stride = image.width * 3
    area = scale * scale
    out = bytearray(width * height * 3)
    for y in range(height):
        rows = [image.data[(y * scale + dy) * stride :][:stride] for dy in range(scale)]
        columns = list(map(sum, zip(*rows)))
        for ch in range(3):
            line = columns[ch::3]
            start = y * width * 3
            out[start + ch : start + width * 3 : 3] = bytes(
                (sum(line[x : x + scale]) + area // 2) // area for x in range(0, image.width, scale)
            )
    return PpmImage(width=width, height=height, maxval=255, data=bytes(out))


def worst_tile_mae(actual: PpmImage, reference: PpmImage, tile: int = GOLDEN_TILE) -> float:
    """Return the MAE of the worst tile, so that a small missing object is not averaged away."""
    diffs = list(map(abs, map(operator.sub, actual.data, reference.data)))
    stride = actual.width * 3
    worst = 0.0
    for y in range(0, actual.height, tile):
        rows = [diffs[row * stride : (row + 1) * stride] for row in range(y, min(y + tile, actual.height))]
        for x in range(0, stride, tile * 3):
            block = [value for row in rows for value in row[x : x + tile * 3]]
            worst = max(worst, sum(block) / len(block))
    return worst


def analyze_frame(image: PpmImage) -> FrameStats:
    """Compute per-channel stats, spatial RMS stddev, and distinct RGB count."""
    data = image.data
    pixel_count = image.width * image.height
    ch_r = data[0::3]
    ch_g = data[1::3]
    ch_b = data[2::3]

    means: list[float] = []
    stds: list[float] = []
    variances: list[float] = []
    mul = operator.mul
    for ch in (ch_r, ch_g, ch_b):
        mean = sum(ch) / pixel_count
        mean_sq = sum(map(mul, ch, ch)) / pixel_count
        var = max(0.0, mean_sq - mean * mean)
        means.append(mean)
        variances.append(var)
        stds.append(math.sqrt(var))

    rms_stddev = math.sqrt((variances[0] + variances[1] + variances[2]) / 3.0)
    distinct = len(set(zip(ch_r, ch_g, ch_b)))
    mean_luma = 0.2126 * means[0] + 0.7152 * means[1] + 0.0722 * means[2]
    clipped = sum(1 for r, g, b in zip(ch_r, ch_g, ch_b) if r >= 254 and g >= 254 and b >= 254)
    clipped_pct = (100.0 * clipped) / pixel_count
    return FrameStats(
        width=image.width,
        height=image.height,
        mean_rgb=(means[0], means[1], means[2]),
        stddev_rgb=(stds[0], stds[1], stds[2]),
        stddev=rms_stddev,
        min_val=min(data),
        max_val=max(data),
        distinct_colors=distinct,
        mean_luma=mean_luma,
        clipped_white_pct=clipped_pct,
    )


def compute_channel_ssim(
    ch_a: bytes,
    ch_b: bytes,
    width: int,
    height: int,
    block_size: int = 8,
) -> float:
    """Compute area-weighted mean SSIM over non-overlapping 8x8 blocks."""
    mul = operator.mul
    weighted_sum = 0.0
    total_pixels = width * height

    for by in range(0, height, block_size):
        bh = min(block_size, height - by)
        row_offsets = [((by + dy) * width) for dy in range(bh)]
        for bx in range(0, width, block_size):
            bw = min(block_size, width - bx)
            n = bw * bh
            sum_a = 0
            sum_b = 0
            sum_aa = 0
            sum_bb = 0
            sum_ab = 0
            for base in row_offsets:
                start = base + bx
                end = start + bw
                ra = ch_a[start:end]
                rb = ch_b[start:end]
                sum_a += sum(ra)
                sum_b += sum(rb)
                sum_aa += sum(map(mul, ra, ra))
                sum_bb += sum(map(mul, rb, rb))
                sum_ab += sum(map(mul, ra, rb))

            inv_n = 1.0 / n
            mu_a = sum_a * inv_n
            mu_b = sum_b * inv_n
            var_a = max(0.0, sum_aa * inv_n - mu_a * mu_a)
            var_b = max(0.0, sum_bb * inv_n - mu_b * mu_b)
            cov_ab = sum_ab * inv_n - mu_a * mu_b

            num = (2.0 * mu_a * mu_b + SSIM_C1) * (2.0 * cov_ab + SSIM_C2)
            den = (mu_a * mu_a + mu_b * mu_b + SSIM_C1) * (var_a + var_b + SSIM_C2)
            weighted_sum += (num / den) * n

    return weighted_sum / total_pixels


def compare_images(actual: PpmImage, reference: PpmImage) -> CompareMetrics:
    """Compute MAE, RMSE, PSNR, and channel-wise 8x8 SSIM between two frames."""
    if actual.width != reference.width or actual.height != reference.height:
        raise ValueError(
            f"Image dimension mismatch: actual={actual.width}x{actual.height}, "
            f"reference={reference.width}x{reference.height}"
        )

    a = actual.data
    b = reference.data
    n_samples = len(a)
    diffs = list(map(abs, map(operator.sub, a, b)))
    mae = sum(diffs) / n_samples
    mse = sum(map(operator.mul, diffs, diffs)) / n_samples
    rmse = math.sqrt(mse)
    psnr = math.inf if mse == 0.0 else 10.0 * math.log10((255.0 * 255.0) / mse)
    max_abs_diff = max(diffs)

    ssim_r = compute_channel_ssim(a[0::3], b[0::3], actual.width, actual.height)
    ssim_g = compute_channel_ssim(a[1::3], b[1::3], actual.width, actual.height)
    ssim_b = compute_channel_ssim(a[2::3], b[2::3], actual.width, actual.height)
    ssim = (ssim_r + ssim_g + ssim_b) / 3.0

    return CompareMetrics(
        width=actual.width,
        height=actual.height,
        mae=mae,
        rmse=rmse,
        psnr=psnr,
        ssim=ssim,
        ssim_rgb=(ssim_r, ssim_g, ssim_b),
        max_abs_diff=max_abs_diff,
        actual_stats=analyze_frame(actual),
        reference_stats=analyze_frame(reference),
    )


def _heatmap_lut(gain: float) -> list[tuple[int, int, int]]:
    """Build a 256-entry RGB lookup table mapping pixel error to a thermal ramp."""
    lut: list[tuple[int, int, int]] = [(0, 0, 0)]
    for diff in range(1, 256):
        t = min(1.0, (diff * gain) / 255.0)
        if t < 0.33:
            u = t / 0.33
            rgb = (0, int(round(u * 255.0)), 255)
        elif t < 0.66:
            u = (t - 0.33) / 0.33
            rgb = (int(round(u * 255.0)), 255, int(round((1.0 - u) * 255.0)))
        else:
            u = (t - 0.66) / 0.34
            rgb = (255, int(round((1.0 - u) * 255.0)), 0)
        lut.append(rgb)
    return lut


def build_diff_heatmap(actual: PpmImage, reference: PpmImage, gain: float = 4.0) -> PpmImage:
    """Create an amplified RGB heatmap highlighting per-pixel channel differences."""
    if actual.width != reference.width or actual.height != reference.height:
        raise ValueError(
            f"Image dimension mismatch: actual={actual.width}x{actual.height}, "
            f"reference={reference.width}x{reference.height}"
        )
    lut = _heatmap_lut(gain)
    a = actual.data
    b = reference.data
    out = bytearray(len(a))
    for i in range(0, len(a), 3):
        dr = abs(a[i] - b[i])
        dg = abs(a[i + 1] - b[i + 1])
        db = abs(a[i + 2] - b[i + 2])
        d = dr if dr >= dg else dg
        if db > d:
            d = db
        r, g, bl = lut[d]
        out[i] = r
        out[i + 1] = g
        out[i + 2] = bl
    return PpmImage(width=actual.width, height=actual.height, maxval=255, data=bytes(out))


def _emit(payload: dict[str, Any], as_json: bool, summary: str) -> None:
    if as_json:
        print(json.dumps(payload, indent=2, allow_nan=False))
    else:
        print(summary)


def run_check_frame(args: argparse.Namespace) -> int:
    """Validate single-frame PPM integrity, dimensions, and non-uniformity."""
    path = Path(args.check_frame)
    try:
        img = read_ppm(path)
    except (OSError, ValueError) as exc:
        payload = {"mode": "check-frame", "passed": False, "path": str(path), "errors": [str(exc)]}
        _emit(payload, args.json, f"FAIL CHECK-FRAME | {exc}")
        return 1

    stats = analyze_frame(img)
    errors: list[str] = []
    if args.width is not None and img.width != args.width:
        errors.append(f"width mismatch: got {img.width}, expected {args.width}")
    if args.height is not None and img.height != args.height:
        errors.append(f"height mismatch: got {img.height}, expected {args.height}")
    if stats.stddev < args.min_stddev:
        errors.append(
            f"frame appears uniform/blank: stddev={stats.stddev:.4f} < min_stddev={args.min_stddev:.4f}"
        )
    if stats.distinct_colors < args.min_distinct:
        errors.append(
            f"too few distinct colors: {stats.distinct_colors} < min_distinct={args.min_distinct}"
        )
    if args.min_mean_luma is not None and stats.mean_luma < args.min_mean_luma:
        errors.append(
            f"frame too dark: mean_luma={stats.mean_luma:.4f} < min_mean_luma={args.min_mean_luma:.4f}"
        )
    if args.max_mean_luma is not None and stats.mean_luma > args.max_mean_luma:
        errors.append(
            f"frame overexposed: mean_luma={stats.mean_luma:.4f} > max_mean_luma={args.max_mean_luma:.4f}"
        )
    if args.max_clipped_pct is not None and stats.clipped_white_pct > args.max_clipped_pct:
        errors.append(
            f"excessive white clipping: clipped_white_pct={stats.clipped_white_pct:.3f}% > max_clipped_pct={args.max_clipped_pct:.3f}%"
        )

    red_minus_blue = stats.mean_rgb[0] - stats.mean_rgb[2]
    if args.min_red_minus_blue is not None and red_minus_blue < args.min_red_minus_blue:
        errors.append(
            f"swapped or inverted colors: mean red - blue={red_minus_blue:.4f} < {args.min_red_minus_blue:.4f}"
        )

    passed = len(errors) == 0
    payload = {
        "mode": "check-frame",
        "passed": passed,
        "path": str(path),
        "stats": stats.to_dict(),
        "thresholds": {
            "width": args.width,
            "height": args.height,
            "min_stddev": args.min_stddev,
            "min_distinct": args.min_distinct,
        },
        "errors": errors,
    }
    status = "PASS" if passed else "FAIL"
    summary = (
        f"{status} CHECK-FRAME | {path} {img.width}x{img.height} "
        f"stddev={stats.stddev:.3f} distinct={stats.distinct_colors} "
        f"range=[{stats.min_val},{stats.max_val}]"
    )
    if errors:
        summary += " | " + "; ".join(errors)
    _emit(payload, args.json, summary)
    return 0 if passed else 1


def run_compare(args: argparse.Namespace) -> int:
    """Compare a PPM frame with another one, or with a golden PNG, against PSNR/SSIM/MAE thresholds."""
    mode = "golden" if args.golden else "compare"
    actual_path, ref_path = map(Path, args.golden or args.compare)
    try:
        actual = read_ppm(actual_path)
        if args.golden:
            actual = downsample(actual, GOLDEN_SCALE)
            reference = read_png(ref_path)
        else:
            reference = read_ppm(ref_path)
        metrics = compare_images(actual, reference)
    except (OSError, ValueError) as exc:
        payload = {
            "mode": mode,
            "passed": False,
            "actual_path": str(actual_path),
            "reference_path": str(ref_path),
            "errors": [str(exc)],
        }
        _emit(payload, args.json, f"FAIL {mode.upper()} | {exc}")
        return 1

    diff_out_str: str | None = None
    if args.diff_out is not None:
        diff_path = Path(args.diff_out)
        heatmap = build_diff_heatmap(actual, reference)
        write_ppm(diff_path, heatmap)
        diff_out_str = str(diff_path)

    errors: list[str] = []
    if args.width is not None and metrics.width != args.width:
        errors.append(f"width mismatch: got {metrics.width}, expected {args.width}")
    if args.height is not None and metrics.height != args.height:
        errors.append(f"height mismatch: got {metrics.height}, expected {args.height}")
    if args.min_psnr is not None and metrics.psnr < args.min_psnr:
        errors.append(f"PSNR {metrics.psnr:.3f} dB < min_psnr {args.min_psnr:.3f} dB")
    if args.min_ssim is not None and metrics.ssim < args.min_ssim:
        errors.append(f"SSIM {metrics.ssim:.5f} < min_ssim {args.min_ssim:.5f}")
    if args.max_mae is not None and metrics.mae > args.max_mae:
        errors.append(f"MAE {metrics.mae:.4f} > max_mae {args.max_mae:.4f}")
    tile_mae = worst_tile_mae(actual, reference)
    if args.max_tile_mae is not None and tile_mae > args.max_tile_mae:
        errors.append(f"worst tile MAE {tile_mae:.4f} > max_tile_mae {args.max_tile_mae:.4f}")
    if args.min_diff_mae is not None and metrics.mae < args.min_diff_mae:
        errors.append(f"frames unexpectedly identical: MAE {metrics.mae:.4f} < min_diff_mae {args.min_diff_mae:.4f}")
    if args.min_stddev is not None and metrics.actual_stats.stddev < args.min_stddev:
        errors.append(
            f"actual frame stddev {metrics.actual_stats.stddev:.4f} < min_stddev {args.min_stddev:.4f}"
        )

    passed = len(errors) == 0
    payload = {
        "mode": mode,
        "passed": passed,
        "actual_path": str(actual_path),
        "reference_path": str(ref_path),
        "diff_out": diff_out_str,
        "metrics": {**metrics.to_dict(), "worst_tile_mae": round(tile_mae, 4)},
        "thresholds": {
            "min_psnr": args.min_psnr,
            "min_ssim": args.min_ssim,
            "max_mae": args.max_mae,
            "max_tile_mae": args.max_tile_mae,
            "min_stddev": args.min_stddev,
        },
        "errors": errors,
    }
    status = "PASS" if passed else "FAIL"
    psnr_str = "inf" if math.isinf(metrics.psnr) else f"{metrics.psnr:.2f}"
    summary = (
        f"{status} {mode.upper()} | {metrics.width}x{metrics.height} "
        f"PSNR={psnr_str}dB SSIM={metrics.ssim:.5f} MAE={metrics.mae:.4f} tile={tile_mae:.4f} "
        f"RMSE={metrics.rmse:.4f} max_diff={metrics.max_abs_diff}"
    )
    if errors:
        summary += " | " + "; ".join(errors)
    _emit(payload, args.json, summary)
    return 0 if passed else 1


def run_to_png(args: argparse.Namespace) -> int:
    """Convert a P6 PPM frame into a lossless 8-bit RGB PNG."""
    src_path = Path(args.to_png[0])
    dst_path = Path(args.to_png[1])
    try:
        img = read_ppm(src_path)
        write_png(dst_path, img)
    except (OSError, ValueError) as exc:
        payload = {"mode": "to-png", "passed": False, "source": str(src_path), "errors": [str(exc)]}
        _emit(payload, args.json, f"FAIL TO-PNG | {exc}")
        return 1
    payload = {
        "mode": "to-png",
        "passed": True,
        "source": str(src_path),
        "output": str(dst_path),
        "width": img.width,
        "height": img.height,
    }
    _emit(payload, args.json, f"PASS TO-PNG | {src_path} -> {dst_path} ({img.width}x{img.height})")
    return 0


def run_update_golden(args: argparse.Namespace) -> int:
    """Replace a golden PNG with a reduced P6 PPM frame."""
    src_path, dst_path = map(Path, args.update_golden)
    try:
        img = downsample(read_ppm(src_path), GOLDEN_SCALE)
        write_png(dst_path, img)
    except (OSError, ValueError) as exc:
        payload = {"mode": "update-golden", "passed": False, "source": str(src_path), "errors": [str(exc)]}
        _emit(payload, args.json, f"FAIL UPDATE-GOLDEN | {exc}")
        return 1
    size = dst_path.stat().st_size
    payload = {
        "mode": "update-golden",
        "passed": True,
        "source": str(src_path),
        "output": str(dst_path),
        "width": img.width,
        "height": img.height,
        "bytes": size,
    }
    _emit(payload, args.json, f"PASS UPDATE-GOLDEN | {src_path} -> {dst_path} ({img.width}x{img.height}, {size} bytes)")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Stdlib-only P6 PPM visual sanity checker and perceptual regression gate."
    )
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check-frame", metavar="PPM", help="Validate one P6 PPM frame for non-uniformity")
    mode.add_argument(
        "--compare",
        nargs=2,
        metavar=("ACTUAL_PPM", "REFERENCE_PPM"),
        help="Compare two P6 PPM frames with MAE, RMSE, PSNR, and 8x8 SSIM",
    )
    mode.add_argument(
        "--to-png",
        nargs=2,
        metavar=("INPUT_PPM", "OUTPUT_PNG"),
        help="Convert a P6 PPM frame into a lossless RGB PNG",
    )
    mode.add_argument(
        "--golden",
        nargs=2,
        metavar=("ACTUAL_PPM", "GOLDEN_PNG"),
        help="Compare a P6 PPM frame, reduced to a quarter per axis, with a committed golden PNG",
    )
    mode.add_argument(
        "--update-golden",
        nargs=2,
        metavar=("INPUT_PPM", "GOLDEN_PNG"),
        help="Write the golden PNG from a P6 PPM frame",
    )

    parser.add_argument("--width", type=int, default=None, help="Expected frame width in pixels")
    parser.add_argument("--height", type=int, default=None, help="Expected frame height in pixels")
    parser.add_argument(
        "--min-stddev",
        type=float,
        default=None,
        help="Minimum spatial RMS channel stddev (default 1.0 in --check-frame mode)",
    )
    parser.add_argument(
        "--min-distinct",
        type=int,
        default=2,
        help="Minimum distinct RGB colors required in --check-frame mode (default: 2)",
    )
    parser.add_argument("--min-psnr", type=float, default=None, help="Minimum PSNR in dB")
    parser.add_argument("--min-ssim", type=float, default=None, help="Minimum mean 8x8 SSIM [0..1]")
    parser.add_argument("--max-mae", type=float, default=None, help="Maximum MAE [0..255]")
    parser.add_argument("--max-tile-mae", type=float, default=None,
                        help=f"Maximum MAE [0..255] of any {GOLDEN_TILE}x{GOLDEN_TILE} tile")
    parser.add_argument("--min-diff-mae", type=float, default=None, help="Minimum MAE [0..255] proving distinct renders")
    parser.add_argument("--min-mean-luma", type=float, default=None, help="Minimum Rec.709 mean luma [0..255]")
    parser.add_argument("--max-mean-luma", type=float, default=None, help="Maximum Rec.709 mean luma [0..255]")
    parser.add_argument("--max-clipped-pct", type=float, default=None, help="Maximum clipped-white pixel percentage [0..100]")
    parser.add_argument("--min-red-minus-blue", type=float, default=None,
                        help="Minimum mean red minus mean blue [0..255] for a warm-toned frame")
    parser.add_argument("--diff-out", metavar="HEATMAP_PPM", default=None, help="Write amplified diff heatmap PPM")
    parser.add_argument("--json", action="store_true", help="Emit strict RFC 8259 JSON report")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.check_frame is not None:
        if args.min_stddev is None:
            args.min_stddev = 1.0
        return run_check_frame(args)
    if args.golden is not None:
        args.min_ssim = GOLDEN_MIN_SSIM if args.min_ssim is None else args.min_ssim
        args.max_mae = GOLDEN_MAX_MAE if args.max_mae is None else args.max_mae
        args.max_tile_mae = GOLDEN_MAX_TILE_MAE if args.max_tile_mae is None else args.max_tile_mae
    if args.golden is not None or args.compare is not None:
        return run_compare(args)
    if args.update_golden is not None:
        return run_update_golden(args)
    return run_to_png(args)


if __name__ == "__main__":
    raise SystemExit(main())
