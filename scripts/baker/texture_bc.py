"""Texture decoding, procedural PBR synthesis, MTEX0001/KTX2 packing, BC7 mode-6, and Zstd framing."""

from __future__ import annotations

import io
import math
import os
import struct
import sys
import threading
import zlib
from array import array
from bisect import bisect_right
from collections.abc import Callable
from itertools import accumulate, repeat
from pathlib import Path
from .constants import (
    ASSET_VERSION,
    KTX2_IDENTIFIER,
    MTEX_FMT_RGBA8_SRGB,
    MTEX_FMT_RGBA8_UNORM,
    MTEX_MAGIC,
    VK_FORMAT_BC7_SRGB_BLOCK,
    VK_FORMAT_BC7_UNORM_BLOCK,
    VK_FORMAT_RGBA8_SRGB,
    VK_FORMAT_RGBA8_UNORM,
    BakedMaterial,
    align_up,
)

_SRGB_TO_LIN: tuple[float, ...] = tuple(
    (c / 12.92) if c <= 0.04045 else (((c + 0.055) / 1.055) ** 2.4)
    for c in (i / 255.0 for i in range(256))
)


def _lin_to_srgb_u8(val: float) -> int:
    c = 0.0 if val <= 0.0 else (1.0 if val >= 1.0 else val)
    s = (c * 12.92) if c <= 0.0031308 else (1.055 * (c ** (1.0 / 2.4)) - 0.055)
    return int(s * 255.0 + 0.5)


_inherited: tuple[Callable, list] | None = None  # What the forked workers of `map_processes` run


def _run_inherited(index: int):
    fn, jobs = _inherited
    return fn(jobs[index])


def map_processes(fn: Callable, jobs: list) -> list:
    """`[fn(job) for job in jobs]` across the available cores, with results in job order.

    Workers inherit the jobs through fork, so only the results are pickled.
    """
    global _inherited
    # Forking is unsafe with other threads running, and spawning would import the caller's main module again.
    can_fork = sys.platform == "linux" and threading.active_count() == 1
    workers = min(len(jobs), len(os.sched_getaffinity(0))) if can_fork else 1
    if workers < 2:
        return [fn(job) for job in jobs]
    from concurrent.futures import ProcessPoolExecutor
    from multiprocessing import get_context
    _inherited = fn, jobs
    try:
        with ProcessPoolExecutor(workers, mp_context=get_context("fork")) as pool:
            return list(pool.map(_run_inherited, range(len(jobs))))
    finally:
        _inherited = None


def _srgb_thresholds() -> tuple[float, ...]:
    """Smallest linear value that `_lin_to_srgb_u8` maps to each code from 1 to 255."""
    out = []
    for code in range(1, 256):
        c = (code - 0.5) / 255.0
        x = (c / 12.92) if c <= 0.04045 else (((c + 0.055) / 1.055) ** 2.4)
        while _lin_to_srgb_u8(x) >= code:
            x = math.nextafter(x, 0.0)
        while _lin_to_srgb_u8(x) < code:
            x = math.nextafter(x, 1.0)
        out.append(x)
    return tuple(out)


_SRGB_THRESHOLDS = _srgb_thresholds()


def _encode_srgb(values: list[float]) -> bytes:
    """`_lin_to_srgb_u8` over a whole channel."""
    return bytes(map(bisect_right, repeat(_SRGB_THRESHOLDS), values))


def _clamp_u8(val: float) -> int:
    if val <= 0.0:
        return 0
    if val >= 1.0:
        return 255
    return int(val * 255.0 + 0.5)


def _quad_planes(w: int, h: int, rgba: bytes | bytearray, nw: int, nh: int) -> list[bytes]:
    """The upper left, upper right, lower left and lower right texel at the center of each reduced footprint."""
    kx, ky = w // nw, h // nh
    x0, y0 = max(0, kx // 2 - 1), max(0, ky // 2 - 1)
    stride, span = w * 4, nw * kx * 4
    src = memoryview(rgba)
    planes = []
    for y in (y0, min(y0 + 1, h - 1)):
        starts = range(y * stride, (y + nh * ky) * stride, ky * stride)
        rows = array("I", b"".join([src[i : i + span] for i in starts]))
        planes += [rows[x0::kx].tobytes(), rows[min(x0 + 1, w - 1)::kx].tobytes()]
    return planes


def _average_planes(planes: list[bytes]) -> bytes:
    """(a + b + c + d + 2) >> 2 for every byte, in 16-bit lanes of one integer."""
    size = len(planes[0])
    mask = int.from_bytes(b"\xff\x00" * (size // 2), "little")
    even = odd = int.from_bytes(b"\x02\x00" * (size // 2), "little")
    for plane in planes:
        lanes = int.from_bytes(plane, "little")
        even += lanes & mask
        odd += (lanes >> 8) & mask
    return (((even >> 2) & mask) | (((odd >> 2) & mask) << 8)).to_bytes(size, "little")


def _mip_chain(
    width: int, height: int, rgba: bytes | bytearray, is_srgb: bool
) -> list[tuple[int, int, bytes | bytearray]]:
    """Box-filtered RGBA8 mips down to 1x1, with sRGB color averaged in linear space."""
    mips: list[tuple[int, int, bytes | bytearray]] = [(width, height, rgba)]
    w, h, cur = width, height, rgba
    s2l = _SRGB_TO_LIN
    while w > 1 or h > 1:
        nw, nh = max(1, w >> 1), max(1, h >> 1)
        planes = _quad_planes(w, h, cur, nw, nh)
        cur = bytearray(_average_planes(planes))
        if is_srgb:
            for ch in range(3):
                quads = zip(*(plane[ch::4] for plane in planes))
                cur[ch::4] = _encode_srgb([0.25 * (s2l[a] + s2l[b] + s2l[c] + s2l[d]) for a, b, c, d in quads])
        w, h = nw, nh
        mips.append((w, h, cur))
    return mips


def remap_channel(channel: bytes | bytearray, fn: Callable[[int], int]) -> bytes | bytearray:
    """`fn` over every byte, evaluated once per value. Channels under 256 texels only need the values they hold."""
    table = bytearray(256)
    for value in set(channel) if len(channel) < 256 else range(256):
        table[value] = fn(value)
    return channel.translate(table)


def pack_mtex(width: int, height: int, fmt: int, mip0_rgba: bytes | bytearray, flags: int = 0) -> bytes:
    """Packs a full mipmapped RGBA8 texture into the 64B-header MTEX0001 binary layout."""
    assert len(mip0_rgba) == width * height * 4
    mips = _mip_chain(width, height, mip0_rgba, fmt == MTEX_FMT_RGBA8_SRGB)
    mip_buf = b"".join([px for _, _, px in mips])
    hdr = struct.pack(
        "<QIIIIIIQ6I",
        MTEX_MAGIC, ASSET_VERSION, width, height, len(mips), fmt, flags, len(mip_buf),
        0, 0, 0, 0, 0, 0,
    )
    assert len(hdr) == 64
    return hdr + mip_buf


_BC7_W4: tuple[int, ...] = (0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64)


def encode_bc7_mode6_block(rgba4x4: list[tuple[int, int, int, int]]) -> bytes:
    """Encodes a 4x4 RGBA block into a Khronos-spec 16-byte BC7 Mode 6 block (7.1-bit RGBA + 4-bit idx)."""
    return _encode_mode6(*zip(*rgba4x4))


def _encode_mode6(rs, gs, bs, as_) -> bytes:
    # Bounding-box endpoints along principal luminance-weighted diagonal
    r0 = min(rs); r1 = max(rs)
    g0 = min(gs); g1 = max(gs)
    b0 = min(bs); b1 = max(bs)
    a0 = min(as_); a1 = max(as_)
    dr = r1 - r0; dg = g1 - g0; db = b1 - b0; da = a1 - a0
    denom = dr * dr + dg * dg + db * db + da * da
    idxs = bytes(16)
    if denom:
        inv_d = 15.0 / denom
        base = r0 * dr + g0 * dg + b0 * db + a0 * da
        idxs = bytes([
            int((r * dr + g * dg + b * db + a * da - base) * inv_d + 0.5) for r, g, b, a in zip(rs, gs, bs, as_)
        ])
    # BC7 Mode 6 anchor pixel 0 omits MSB -> ensure idxs[0] < 8 by swapping endpoints if needed
    if idxs[0] >= 8:
        r0, r1 = r1, r0; g0, g1 = g1, g0; b0, b1 = b1, b0; a0, a1 = a1, a0
        idxs = bytes([15 - v for v in idxs])
    lo = (
        0x40  # Mode 6 = 0b1000000 (7 bits)
        | (r0 >> 1) << 7 | (r1 >> 1) << 14 | (g0 >> 1) << 21 | (g1 >> 1) << 28
        | (b0 >> 1) << 35 | (b1 >> 1) << 42 | (a0 >> 1) << 49 | (a1 >> 1) << 56
        | ((r0 + g0 + b0 + a0) & 1) << 63
    )
    # One hex digit per index, pixel 15 first. The 3-bit anchor sits above the second P-bit.
    nibbles = int(idxs[::-1].hex()[1::2], 16)
    return struct.pack("<QQ", lo, (nibbles & ~0xF) | idxs[0] << 1 | ((r1 + g1 + b1 + a1) & 1))


def encode_bc7_mip(width: int, height: int, rgba: bytes | bytearray) -> bytes:
    """Encodes an RGBA8 mip level into tightly packed 16-byte BC7 Mode 6 4x4 blocks."""
    stride = width * 4
    pad = -width % 4
    rows = [bytes(rgba[y * stride : (y + 1) * stride]) for y in range(height)]
    if pad:
        rows = [row + row[-4:] * pad for row in rows]
    rows += rows[-1:] * (-height % 4)
    out = []
    for y in range(0, len(rows), 4):
        t0, t1, t2, t3 = rows[y : y + 4]
        for x in range(0, len(t0), 16):
            e = x + 16
            blk = t0[x:e] + t1[x:e] + t2[x:e] + t3[x:e]
            out.append(_encode_mode6(blk[0::4], blk[1::4], blk[2::4], blk[3::4]))
    return b"".join(out)


def pack_ktx2(width: int, height: int, is_srgb: bool, mip0_rgba: bytes | bytearray, compress_bc7: bool = True) -> bytes:
    """Builds a standard Khronos KTX2 container (BC7 Mode 6 or RGBA8) with full mip chain."""
    mips_rgba = _mip_chain(width, height, mip0_rgba, is_srgb)
    mip_blobs = [encode_bc7_mip(mw, mh, raw) if compress_bc7 else raw for mw, mh, raw in mips_rgba]
    vk_fmt = (
        (VK_FORMAT_BC7_SRGB_BLOCK if is_srgb else VK_FORMAT_BC7_UNORM_BLOCK)
        if compress_bc7 else (VK_FORMAT_RGBA8_SRGB if is_srgb else VK_FORMAT_RGBA8_UNORM)
    )
    hdr = bytearray(80)
    hdr[0:12] = KTX2_IDENTIFIER
    struct.pack_into(
        "<IIIIIIIIII", hdr, 12,
        vk_fmt, 1 if not compress_bc7 else 1, width, height, 0, 0, 1, len(mip_blobs), 0, 0,
    )
    level_idx_len = len(mip_blobs) * 24
    data_start = align_up(80 + level_idx_len, 16)
    level_idx = bytearray()
    payload = bytearray()
    cur_off = data_start
    for blob in mip_blobs:
        aligned = align_up(cur_off, 16)
        if aligned > cur_off:
            payload.extend(b"\x00" * (aligned - cur_off))
            cur_off = aligned
        level_idx.extend(struct.pack("<QQQ", cur_off, len(blob), len(blob)))
        payload.extend(blob)
        cur_off += len(blob)
    pad_hdr = b"\x00" * (data_start - (80 + level_idx_len))
    return bytes(hdr + level_idx + pad_hdr + payload)


def compress_mpak_zstd(src_mpak: Path, dst_zst: Path) -> tuple[int, int, str]:
    """Compresses an MPAK archive with zstd CLI (or zlib fallback) and returns (raw_sz, cmp_sz, codec)."""
    import shutil as _shutil
    import subprocess as _sp
    raw_sz = src_mpak.stat().st_size
    zstd_bin = _shutil.which("zstd")
    if zstd_bin:
        with src_mpak.open("rb") as fin, dst_zst.open("wb") as fout:
            _sp.run([zstd_bin, "-q", "-f", "-9", "-c"], stdin=fin, stdout=fout, check=True)
        return raw_sz, dst_zst.stat().st_size, "zstd"
    # Portable stdlib fallback if zstd CLI is absent
    data = src_mpak.read_bytes()
    cmp_bytes = zlib.compress(data, level=9)
    dst_zst.write_bytes(cmp_bytes)
    return raw_sz, len(cmp_bytes), "zlib"


def _tile_noise_grid(period: int, seed: int) -> list[float]:
    grid = [0.0] * (period * period)
    for y in range(period):
        for x in range(period):
            h = ((x * 374761393) ^ (y * 668265263) ^ (seed * 1274126177)) & 0xFFFFFFFF
            h = ((h ^ (h >> 13)) * 1274126177) & 0xFFFFFFFF
            grid[y * period + x] = ((h ^ (h >> 16)) & 0xFFFF) / 65535.0
    return grid


def _sample_tile_noise(grid: list[float], period: int, u: float, v: float) -> float:
    fx = (u * period) % period
    fy = (v * period) % period
    x0 = int(fx)
    y0 = int(fy)
    tx = fx - x0
    ty = fy - y0
    tx = tx * tx * (3.0 - 2.0 * tx)
    ty = ty * ty * (3.0 - 2.0 * ty)
    x1 = (x0 + 1) % period
    y1 = (y0 + 1) % period
    row0 = y0 * period
    row1 = y1 * period
    v0 = grid[row0 + x0] * (1.0 - tx) + grid[row0 + x1] * tx
    v1 = grid[row1 + x0] * (1.0 - tx) + grid[row1 + x1] * tx
    return v0 * (1.0 - ty) + v1 * ty


def _tile_noise_rows(grid: list[float], period: int, us: list[float], vs: list[float]) -> list[list[float]]:
    """`_sample_tile_noise` at every (u, v), one list per v. Each grid row is interpolated along u only once."""
    def cells(coords: list[float]) -> list[tuple[int, int, float, float]]:
        out = []
        for c in coords:
            f = (c * period) % period
            i = int(f)
            t = f - i
            t = t * t * (3.0 - 2.0 * t)
            out.append((i, (i + 1) % period, 1.0 - t, t))
        return out

    columns = cells(us)
    lerped = [
        [row[x0] * s + row[x1] * t for x0, x1, s, t in columns]
        for row in (grid[i : i + period] for i in range(0, period * period, period))
    ]
    return [[a * s + b * t for a, b in zip(lerped[y0], lerped[y1])] for y0, y1, s, t in cells(vs)]


def synthesize_pbr_mtex_pair(mat_idx: int, mat: BakedMaterial, size: int = 128) -> tuple[bytes, bytes]:
    """Synthesizes seamless tileable mipmapped PBR albedo (sRGB) + nrm_arm (UNORM) .mtex maps."""
    g8 = _tile_noise_grid(8, 17 + mat_idx * 31)
    g16 = _tile_noise_grid(16, 101 + mat_idx * 47)
    g32 = _tile_noise_grid(32, 257 + mat_idx * 71)

    br, bg, bb = mat.albedo
    base_rough = max(min(mat.roughness, 0.96), 0.06)
    base_metal = max(min(mat.metallic, 1.0), 0.0)

    inv_sz = 1.0 / float(size)
    tau = 2.0 * math.pi
    sin = math.sin
    coords = [i * inv_sz for i in range(size)]
    rows8 = _tile_noise_rows(g8, 8, coords, coords)
    rows16 = _tile_noise_rows(g16, 16, coords, coords)
    rows32 = _tile_noise_rows(g32, 32, coords, coords)
    # Grain stretched along u and v by material: (u scale, v scale).
    grain_scale = {0: (0.25, 2.8), 1: (0.35, 3.0), 4: (2.0, 0.5), 5: (2.0, 0.5), 8: (0.4, 2.2)}.get(mat_idx)
    if grain_scale:
        su, sv = grain_scale
        grain_rows = _tile_noise_rows(g32, 32, [u * su for u in coords], [v * sv for v in coords])

    texels: list[tuple[float, float, float, float, float]] = []  # Linear RGB, height, roughness
    metals: list[float] = []  # Only for materials with a metallic pattern
    emit = texels.append
    for y, v in enumerate(coords):
        n1s, n2s, n3s = rows8[y], rows16[y], rows32[y]
        fbms = [0.55 * n1 + 0.30 * n2 + 0.15 * n3 for n1, n2, n3 in zip(n1s, n2s, n3s)]

        if mat_idx == 0:
            # Anodized brushed gunmetal titanium (fine horizontal machining grain + subtle metallic sheen)
            v_lines = v * 42.0
            for grain, n1, n3 in zip(grain_rows[y], n1s, n3s):
                streak = grain * 0.72 + n3 * 0.28
                fine = 0.5 + 0.5 * sin(tau * (v_lines + n1 * 0.20))
                m = 0.91 + 0.14 * streak + 0.04 * fine
                emit((br * m, bg * m, bb * m, 0.65 * streak + 0.35 * fine, base_rough + (0.045 - 0.065 * streak)))
        elif mat_idx == 9:
            # Ultra-smooth liquid-black polished obsidian mirror glass (zero tiles, zero brush streaks!)
            for fbm in fbms:
                m = 0.98 + 0.04 * fbm
                emit((br * m, bg * m, bb * m, 0.5 + 0.5 * (fbm - 0.5) * 0.12, 0.035))
        elif mat_idx == 1:
            # Machined satin amber brass with micro-lathe turning marks
            v_lines = v * 28.0
            for grain, n1, n2 in zip(grain_rows[y], n1s, n2s):
                turn = 0.5 + 0.5 * sin(tau * (v_lines + n2 * 0.18))
                patina = 0.93 + 0.11 * (0.65 * grain + 0.35 * turn)
                emit((
                    br * patina,
                    bg * (patina * (0.98 + 0.04 * n1)),
                    bb * (patina * (0.95 + 0.06 * n2)),
                    0.60 * grain + 0.40 * turn,
                    base_rough + (0.04 - 0.07 * grain),
                ))
        elif mat_idx == 2:
            # Deep polished veined Imperial Emerald Jade stone
            for u, n2, fbm in zip(coords, n2s, fbms):
                vein_mask = abs(sin(tau * (u * 2.0 + v * 1.0 + 0.42 * fbm))) ** 0.36
                emit((
                    br * (0.62 + 0.42 * vein_mask),
                    bg * (0.68 + 0.36 * vein_mask),
                    bb * (0.66 + 0.38 * vein_mask),
                    0.55 * vein_mask + 0.45 * n2,
                    base_rough + 0.06 * (1.0 - vein_mask),
                ))
        elif mat_idx == 3:
            # Monolithic dark honed architectural black basalt slabs (wide 2x2 subtle joints, zero busy grid!)
            ty = (v * 2.0) % 1.0
            edge_y = min(ty, 1.0 - ty)
            v_lines = v * 3.0
            for u, fbm in zip(coords, fbms):
                tx = (u * 2.0) % 1.0
                tile_id = int(u * 2.0) * 5 + int(v * 2.0) * 11
                tile_tint = 0.96 + 0.06 * (((tile_id * 37) & 15) / 15.0)
                grout_d = min(tx, 1.0 - tx, edge_y)
                grout = 1.0 if grout_d > 0.010 else (grout_d / 0.010)
                strata = 0.5 + 0.5 * sin(tau * (v_lines + 0.25 * fbm))
                stone = tile_tint * (0.92 + 0.10 * fbm + 0.04 * strata)
                mix_g = 0.84 + 0.16 * grout
                emit((
                    br * stone * mix_g,
                    bg * stone * mix_g,
                    bb * stone * mix_g * 1.02,
                    grout * (0.84 + 0.10 * fbm + 0.06 * strata),
                    base_rough + 0.10 * (1.0 - grout) + 0.04 * (0.5 - strata),
                ))
        elif mat_idx in (4, 5):
            # Board-formed architectural dark basalt concrete (columns & brise-soleil louvers)
            for u, grain, fbm in zip(coords, grain_rows[y], fbms):
                plank = (u * 6.0) % 1.0
                seam_d = min(plank, 1.0 - plank)
                seam = 1.0 if seam_d > 0.032 else (0.76 + 0.24 * (seam_d / 0.032))
                mix = 0.55 * grain + 0.45 * fbm
                cast = 0.90 + 0.14 * mix
                emit((
                    br * cast * seam,
                    bg * cast * seam,
                    bb * cast * seam,
                    seam * mix,
                    base_rough + 0.08 * (1.0 - seam) + 0.06 * (0.5 - grain),
                ))
        elif mat_idx == 6:
            # Warm fluted ochre Mediterranean travertine stone (organic strata + warm Sirius GI reflector)
            ashlar_y = (v * 3.0) % 1.0
            sd = min(ashlar_y, 1.0 - ashlar_y)
            seam = 1.0 if sd > 0.015 else (0.86 + 0.14 * (sd / 0.015))
            v_lines = v * 9.0
            for u, n1, n2, fbm in zip(coords, n1s, n2s, fbms):
                trowel = _sample_tile_noise(g8, 8, u + 0.14 * n1, v + 0.10 * n2)
                strata = 0.5 + 0.5 * sin(tau * (v_lines + 0.30 * fbm))
                mottle = (0.91 + 0.12 * trowel + 0.06 * strata) * seam
                emit((
                    br * mottle,
                    bg * mottle * (0.98 + 0.03 * strata),
                    bb * mottle * 0.96,
                    (0.55 * strata + 0.45 * trowel) * seam,
                    base_rough + 0.08 * (0.5 - strata),
                ))
        elif mat_idx == 7:
            # Warm 3000K alabaster skylight diffuser ribs
            for u, n2 in zip(coords, n2s):
                rib = 0.5 + 0.5 * sin(tau * u * 8.0)
                m = 0.95 + 0.07 * rib
                emit((br * m, bg * m, bb * m, 0.8 * rib + 0.2 * n2, base_rough))
        elif mat_idx == 8:
            # Patinated dark emerald architectural bronze (brushed metal + subtle verdigris veins)
            for brush, fbm in zip(grain_rows[y], fbms):
                patina_m = max(0.0, (fbm - 0.45) * 1.8)
                emit((
                    br * (0.88 + 0.18 * brush) * (1.0 - 0.18 * patina_m),
                    bg * (0.92 + 0.16 * brush + 0.22 * patina_m),
                    bb * (0.90 + 0.16 * brush + 0.18 * patina_m),
                    0.65 * brush + 0.35 * fbm,
                    base_rough + 0.22 * patina_m - 0.06 * brush,
                ))
                metals.append(max(0.0, base_metal - 0.28 * patina_m))
        else:
            for fbm in fbms:
                m = 0.90 + 0.18 * fbm
                emit((br * m, bg * m, bb * m, fbm, base_rough))

    reds, greens, blues, heights, roughs = zip(*texels)
    albedo_px = bytearray(b"\xff" * (size * size * 4))
    albedo_px[0::4] = _encode_srgb(reds)
    albedo_px[1::4] = _encode_srgb(greens)
    albedo_px[2::4] = _encode_srgb(blues)

    # Periodic Sobel tangent-space normal map + roughness (B) + metallic (A)
    # Normalized by Sobel weight sum (4.0) for crisp, physically-plausible architectural micro-relief
    strength = (
        0.34 if mat_idx == 3 else (
        0.26 if mat_idx in (4, 5, 6) else (
        0.16 if mat_idx in (2, 8) else 0.09))
    ) * 0.25
    height_rows = [heights[i : i + size] for i in range(0, size * size, size)]
    # Both Sobel kernels are separable, so neighboring texels share the 1-2-1 sums.
    row_sums = [
        [a + 2.0 * b + c for a, b, c in zip(row[-1:] + row[:-1], row, row[1:] + row[:1])] for row in height_rows
    ]
    normal_x = bytearray()
    normal_y = bytearray()
    for y, row in enumerate(height_rows):
        yp = (y + 1) % size
        col = [a + 2.0 * b + c for a, b, c in zip(height_rows[y - 1], row, height_rows[yp])]
        for left, right, up, down in zip(col[-1:] + col[:-1], col[1:] + col[:1], row_sums[y - 1], row_sums[yp]):
            gx = (right - left) * strength
            gy = (down - up) * strength
            inv = 1.0 / math.sqrt(gx * gx + gy * gy + 1.0)
            # Rows grow down, green points up.
            normal_x.append(int((-gx * inv * 0.5 + 0.5) * 255.0 + 0.5))
            normal_y.append(int((gy * inv * 0.5 + 0.5) * 255.0 + 0.5))
    nrm_px = bytearray(size * size * 4)
    nrm_px[0::4] = normal_x
    nrm_px[1::4] = normal_y
    nrm_px[2::4] = bytes([
        int((0.06 if rough < 0.06 else 0.98 if rough > 0.98 else rough) * 255.0 + 0.5) for rough in roughs
    ])
    nrm_px[3::4] = bytes(map(_clamp_u8, metals)) if metals else bytes([_clamp_u8(base_metal)]) * (size * size)

    return (
        pack_mtex(size, size, MTEX_FMT_RGBA8_SRGB, albedo_px, flags=1),
        pack_mtex(size, size, MTEX_FMT_RGBA8_UNORM, nrm_px, flags=1),
    )


def _decode_png_rgba(raw: bytes) -> tuple[int, int, bytearray] | None:
    """Pure Python stdlib 8-bit PNG decoder (Gray, RGB, Palette, GrayAlpha, RGBA; all 5 filters)."""
    if len(raw) < 33 or raw[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    pos = 8
    w = h = bit_depth = color_type = interlace = 0
    palette: bytes = b""
    trns: bytes = b""
    idat = bytearray()
    while pos + 8 <= len(raw):
        clen, ctype = struct.unpack_from(">I4s", raw, pos)
        pos += 8
        cdata = raw[pos : pos + clen]
        pos += clen + 4  # skip CRC
        if ctype == b"IHDR" and clen >= 13:
            w, h, bit_depth, color_type, _comp, _filt, interlace = struct.unpack_from(">IIBBBBB", cdata, 0)
        elif ctype == b"PLTE":
            palette = cdata
        elif ctype == b"tRNS":
            trns = cdata
        elif ctype == b"IDAT":
            idat.extend(cdata)
        elif ctype == b"IEND":
            break
    if w <= 0 or h <= 0 or bit_depth != 8 or interlace != 0:
        return None
    bpp_map = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
    bpp = bpp_map.get(color_type)
    if bpp is None:
        return None
    try:
        decomp = zlib.decompress(bytes(idat))
    except zlib.error:
        return None
    stride = w * bpp
    if len(decomp) < h * (stride + 1):
        return None

    prev = bytes(stride)
    recon = bytearray()
    low7 = int.from_bytes(b"\x7f" * stride, "little")
    high = int.from_bytes(b"\x80" * stride, "little")
    for src in range(0, h * (stride + 1), stride + 1):
        ftype = decomp[src]
        line = decomp[src + 1 : src + 1 + stride]
        if ftype == 2:  # Up: bytewise addition without carries between bytes
            a, b = int.from_bytes(line, "little"), int.from_bytes(prev, "little")
            line = (((a & low7) + (b & low7)) ^ ((a ^ b) & high)).to_bytes(stride, "little")
        elif ftype in (1, 3, 4):
            row = bytearray(stride)
            for ch in range(bpp):
                deltas = line[ch::bpp]
                a = 0
                if ftype == 1:  # Sub
                    row[ch::bpp] = bytes([v & 0xFF for v in accumulate(deltas)])
                elif ftype == 3:  # Average
                    row[ch::bpp] = bytes([a := (d + ((a + b) >> 1)) & 0xFF for d, b in zip(deltas, prev[ch::bpp])])
                else:  # Paeth
                    c = 0
                    vals = []
                    for d, b in zip(deltas, prev[ch::bpp]):
                        pa = b - c
                        pb = a - c
                        pc = pa + pb
                        if pa < 0:
                            pa = -pa
                        if pb < 0:
                            pb = -pb
                        if pc < 0:
                            pc = -pc
                        a = (d + (a if (pa <= pb and pa <= pc) else (b if pb <= pc else c))) & 0xFF
                        vals.append(a)
                        c = b
                    row[ch::bpp] = bytes(vals)
            line = bytes(row)
        recon += line
        prev = line

    if color_type == 6:
        return w, h, recon
    out = bytearray(b"\xff" * (w * h * 4))
    if color_type == 2:
        out[0::4], out[1::4], out[2::4] = recon[0::3], recon[1::3], recon[2::3]
    elif color_type == 0:
        out[0::4] = out[1::4] = out[2::4] = recon
    elif color_type == 4:
        out[0::4] = out[1::4] = out[2::4] = recon[0::2]
        out[3::4] = recon[1::2]
    else:
        colors = palette[: min(len(palette) // 3, 256) * 3]
        for ch in range(3):
            out[ch::4] = recon.translate(colors[ch::3].ljust(256, b"\x00"))
        out[3::4] = recon.translate(trns[: len(colors) // 3].ljust(256, b"\xff"))
    return w, h, out


def _decode_image_rgba(raw: bytes) -> tuple[int, int, bytearray] | None:
    """Decodes PNG (stdlib) or JPEG/WebP (optional Pillow fallback) into RGBA8."""
    res = _decode_png_rgba(raw)
    if res is not None:
        return res
    try:
        from PIL import Image  # type: ignore
        with Image.open(io.BytesIO(raw)) as im:
            im = im.convert("RGBA")
            return im.width, im.height, bytearray(im.tobytes())
    except Exception:
        return None


def _nearest_pot(n: int, max_dim: int) -> int:
    p = 1
    while p < n and p < max_dim:
        p <<= 1
    return min(p, max_dim)


def _resize_rgba(w: int, h: int, rgba: bytearray, nw: int, nh: int) -> bytearray:
    if w == nw and h == nh:
        return rgba
    if w % (2 * nw) == 0 and h % (2 * nh) == 0:
        # Every sample falls halfway between two texels on both axes, so all four weights are 0.25.
        return bytearray(_average_planes(_quad_planes(w, h, rgba, nw, nh)))

    def taps(n: int, count: int) -> list[tuple[int, int, float]]:
        scale = float(n) / float(count)
        out = []
        for i in range(count):
            f = (i + 0.5) * scale - 0.5
            i0 = max(0, min(n - 1, int(math.floor(f))))
            out.append((i0, min(n - 1, i0 + 1), max(0.0, min(1.0, f - i0))))
        return out

    columns = taps(w, nw)
    stride = w * 4
    out = bytearray(nw * nh * 4)
    for y, (y0, y1, ty) in enumerate(taps(h, nh)):
        cells = [
            (x0, x1, (1.0 - tx) * (1.0 - ty), tx * (1.0 - ty), (1.0 - tx) * ty, tx * ty) for x0, x1, tx in columns
        ]
        for ch in range(4):
            top = rgba[y0 * stride + ch : (y0 + 1) * stride : 4]
            bottom = rgba[y1 * stride + ch : (y1 + 1) * stride : 4]
            out[y * nw * 4 + ch : (y + 1) * nw * 4 : 4] = bytes([
                int(top[x0] * w00 + top[x1] * w10 + bottom[x0] * w01 + bottom[x1] * w11 + 0.5)
                for x0, x1, w00, w10, w01, w11 in cells
            ])
    return out


def _encode_png_rgba(w: int, h: int, rgba: bytes) -> bytes:
    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    rows = b"".join(b"\x00" + rgba[y * w * 4 : (y + 1) * w * 4] for y in range(h))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(rows, 6))
        + chunk(b"IEND", b"")
    )

