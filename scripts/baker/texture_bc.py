"""Texture decoding, procedural PBR synthesis, MTEX0001/KTX2 packing, BC7 mode-6, and Zstd framing."""

from __future__ import annotations

import io
import math
import struct
import zlib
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
from .mesh_opt import vec_norm

_SRGB_TO_LIN: tuple[float, ...] = tuple(
    (c / 12.92) if c <= 0.04045 else (((c + 0.055) / 1.055) ** 2.4)
    for c in (i / 255.0 for i in range(256))
)


def _lin_to_srgb_u8(val: float) -> int:
    c = 0.0 if val <= 0.0 else (1.0 if val >= 1.0 else val)
    s = (c * 12.92) if c <= 0.0031308 else (1.055 * (c ** (1.0 / 2.4)) - 0.055)
    return int(s * 255.0 + 0.5)


def _clamp_u8(val: float) -> int:
    if val <= 0.0:
        return 0
    if val >= 1.0:
        return 255
    return int(val * 255.0 + 0.5)


def pack_mtex(width: int, height: int, fmt: int, mip0_rgba: bytes | bytearray, flags: int = 0) -> bytes:
    """Packs a full mipmapped RGBA8 texture into the 64B-header MTEX0001 binary layout."""
    assert len(mip0_rgba) == width * height * 4
    is_srgb = (fmt == MTEX_FMT_RGBA8_SRGB)
    mip_buf = bytearray(mip0_rgba)
    cur = mip0_rgba
    w, h = width, height
    mip_count = 1
    s2l = _SRGB_TO_LIN

    while w > 1 or h > 1:
        nw = max(1, w >> 1)
        nh = max(1, h >> 1)
        nxt = bytearray(nw * nh * 4)
        row_stride = w * 4
        for y in range(nh):
            y0 = (y * 2) * row_stride
            y1 = (min(y * 2 + 1, h - 1)) * row_stride
            dst_row = y * nw * 4
            for x in range(nw):
                x0 = (x * 2) * 4
                x1 = (min(x * 2 + 1, w - 1)) * 4
                i00 = y0 + x0
                i10 = y0 + x1
                i01 = y1 + x0
                i11 = y1 + x1
                d = dst_row + x * 4
                if is_srgb:
                    r = 0.25 * (s2l[cur[i00]] + s2l[cur[i10]] + s2l[cur[i01]] + s2l[cur[i11]])
                    g = 0.25 * (s2l[cur[i00 + 1]] + s2l[cur[i10 + 1]] + s2l[cur[i01 + 1]] + s2l[cur[i11 + 1]])
                    b = 0.25 * (s2l[cur[i00 + 2]] + s2l[cur[i10 + 2]] + s2l[cur[i01 + 2]] + s2l[cur[i11 + 2]])
                    a = (cur[i00 + 3] + cur[i10 + 3] + cur[i01 + 3] + cur[i11 + 3] + 2) >> 2
                    nxt[d] = _lin_to_srgb_u8(r)
                    nxt[d + 1] = _lin_to_srgb_u8(g)
                    nxt[d + 2] = _lin_to_srgb_u8(b)
                    nxt[d + 3] = a
                else:
                    nxt[d] = (cur[i00] + cur[i10] + cur[i01] + cur[i11] + 2) >> 2
                    nxt[d + 1] = (cur[i00 + 1] + cur[i10 + 1] + cur[i01 + 1] + cur[i11 + 1] + 2) >> 2
                    nxt[d + 2] = (cur[i00 + 2] + cur[i10 + 2] + cur[i01 + 2] + cur[i11 + 2] + 2) >> 2
                    nxt[d + 3] = (cur[i00 + 3] + cur[i10 + 3] + cur[i01 + 3] + cur[i11 + 3] + 2) >> 2
        mip_buf.extend(nxt)
        cur = nxt
        w, h = nw, nh
        mip_count += 1

    hdr = struct.pack(
        "<QIIIIIIQ6I",
        MTEX_MAGIC, ASSET_VERSION, width, height, mip_count, fmt, flags, len(mip_buf),
        0, 0, 0, 0, 0, 0,
    )
    assert len(hdr) == 64
    return bytes(hdr + mip_buf)


_BC7_W4: tuple[int, ...] = (0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64)


def encode_bc7_mode6_block(rgba4x4: list[tuple[int, int, int, int]]) -> bytes:
    """Encodes a 4x4 RGBA block into a Khronos-spec 16-byte BC7 Mode 6 block (7.1-bit RGBA + 4-bit idx)."""
    # Bounding-box endpoints along principal luminance-weighted diagonal
    r0 = min(p[0] for p in rgba4x4); r1 = max(p[0] for p in rgba4x4)
    g0 = min(p[1] for p in rgba4x4); g1 = max(p[1] for p in rgba4x4)
    b0 = min(p[2] for p in rgba4x4); b1 = max(p[2] for p in rgba4x4)
    a0 = min(p[3] for p in rgba4x4); a1 = max(p[3] for p in rgba4x4)
    dr = r1 - r0; dg = g1 - g0; db = b1 - b0; da = a1 - a0
    denom = float(dr * dr + dg * dg + db * db + da * da)
    idxs = [0] * 16
    if denom > 1e-6:
        inv_d = 15.0 / denom
        for i, (r, g, b, a) in enumerate(rgba4x4):
            t = ((r - r0) * dr + (g - g0) * dg + (b - b0) * db + (a - a0) * da) * inv_d
            idxs[i] = 0 if t <= 0.0 else (15 if t >= 15.0 else int(t + 0.5))
    # BC7 Mode 6 anchor pixel 0 omits MSB -> ensure idxs[0] < 8 by swapping endpoints if needed
    if idxs[0] >= 8:
        r0, r1 = r1, r0; g0, g1 = g1, g0; b0, b1 = b1, b0; a0, a1 = a1, a0
        idxs = [15 - v for v in idxs]
    p0 = (r0 + g0 + b0 + a0) & 1
    p1 = (r1 + g1 + b1 + a1) & 1
    bits = 0x40  # Mode 6 = 0b1000000 (7 bits)
    pos = 7
    for val in (r0 >> 1, r1 >> 1, g0 >> 1, g1 >> 1, b0 >> 1, b1 >> 1, a0 >> 1, a1 >> 1):
        bits |= (val & 0x7F) << pos
        pos += 7
    bits |= (p0 & 1) << 63
    bits |= (p1 & 1) << 64
    bits |= (idxs[0] & 7) << 65
    pos = 68
    for i in range(1, 16):
        bits |= (idxs[i] & 0xF) << pos
        pos += 4
    return bits.to_bytes(16, "little")


def encode_bc7_mip(width: int, height: int, rgba: bytes | bytearray) -> bytes:
    """Encodes an RGBA8 mip level into tightly packed 16-byte BC7 Mode 6 4x4 blocks."""
    bx_cnt = max(1, (width + 3) >> 2)
    by_cnt = max(1, (height + 3) >> 2)
    out = bytearray(bx_cnt * by_cnt * 16)
    o = 0
    for by in range(by_cnt):
        for bx in range(bx_cnt):
            blk: list[tuple[int, int, int, int]] = []
            for py in range(4):
                sy = min(by * 4 + py, height - 1)
                row = sy * width * 4
                for px in range(4):
                    sx = min(bx * 4 + px, width - 1)
                    p = row + sx * 4
                    blk.append((rgba[p], rgba[p + 1], rgba[p + 2], rgba[p + 3]))
            out[o : o + 16] = encode_bc7_mode6_block(blk)
            o += 16
    return bytes(out)


def pack_ktx2(width: int, height: int, is_srgb: bool, mip0_rgba: bytes | bytearray, compress_bc7: bool = True) -> bytes:
    """Builds a standard Khronos KTX2 container (BC7 Mode 6 or RGBA8) with full mip chain."""
    mips_rgba: list[tuple[int, int, bytes]] = [(width, height, bytes(mip0_rgba))]
    cur = mip0_rgba
    w, h = width, height
    s2l = _SRGB_TO_LIN
    while w > 1 or h > 1:
        nw = max(1, w >> 1); nh = max(1, h >> 1)
        nxt = bytearray(nw * nh * 4)
        stride = w * 4
        for y in range(nh):
            y0 = (y * 2) * stride; y1 = min(y * 2 + 1, h - 1) * stride
            dst_r = y * nw * 4
            for x in range(nw):
                x0 = (x * 2) * 4; x1 = min(x * 2 + 1, w - 1) * 4
                i00, i10, i01, i11 = y0 + x0, y0 + x1, y1 + x0, y1 + x1
                d = dst_r + x * 4
                if is_srgb:
                    nxt[d]     = _lin_to_srgb_u8(0.25 * (s2l[cur[i00]] + s2l[cur[i10]] + s2l[cur[i01]] + s2l[cur[i11]]))
                    nxt[d + 1] = _lin_to_srgb_u8(0.25 * (s2l[cur[i00 + 1]] + s2l[cur[i10 + 1]] + s2l[cur[i01 + 1]] + s2l[cur[i11 + 1]]))
                    nxt[d + 2] = _lin_to_srgb_u8(0.25 * (s2l[cur[i00 + 2]] + s2l[cur[i10 + 2]] + s2l[cur[i01 + 2]] + s2l[cur[i11 + 2]]))
                    nxt[d + 3] = (cur[i00 + 3] + cur[i10 + 3] + cur[i01 + 3] + cur[i11 + 3] + 2) >> 2
                else:
                    for ch in range(4):
                        nxt[d + ch] = (cur[i00 + ch] + cur[i10 + ch] + cur[i01 + ch] + cur[i11 + ch] + 2) >> 2
        mips_rgba.append((nw, nh, bytes(nxt)))
        cur = nxt; w, h = nw, nh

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
        _sp.run([zstd_bin, "-q", "-f", "-9", str(src_mpak), "-o", str(dst_zst)], check=True)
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


def synthesize_pbr_mtex_pair(mat_idx: int, mat: BakedMaterial, size: int = 128) -> tuple[bytes, bytes]:
    """Synthesizes seamless tileable mipmapped PBR albedo (sRGB) + nrm_arm (UNORM) .mtex maps."""
    g8 = _tile_noise_grid(8, 17 + mat_idx * 31)
    g16 = _tile_noise_grid(16, 101 + mat_idx * 47)
    g32 = _tile_noise_grid(32, 257 + mat_idx * 71)

    br, bg, bb = mat.albedo
    base_rough = max(min(mat.roughness, 0.96), 0.06)
    base_metal = max(min(mat.metallic, 1.0), 0.0)

    albedo_px = bytearray(size * size * 4)
    heights = [0.0] * (size * size)
    rough_map = [base_rough] * (size * size)
    metal_map = [base_metal] * (size * size)
    inv_sz = 1.0 / float(size)
    tau = 2.0 * math.pi

    for y in range(size):
        v = y * inv_sz
        row = y * size
        for x in range(size):
            u = x * inv_sz
            n1 = _sample_tile_noise(g8, 8, u, v)
            n2 = _sample_tile_noise(g16, 16, u, v)
            n3 = _sample_tile_noise(g32, 32, u, v)
            fbm = 0.55 * n1 + 0.30 * n2 + 0.15 * n3

            r, g, b = br, bg, bb
            h = fbm
            rg = base_rough
            mt = base_metal

            if mat_idx == 0:
                # Anodized brushed gunmetal titanium (fine horizontal machining grain + subtle metallic sheen)
                streak = _sample_tile_noise(g32, 32, u * 0.25, v * 2.8) * 0.72 + n3 * 0.28
                fine = 0.5 + 0.5 * math.sin(tau * (v * 42.0 + n1 * 0.20))
                mval = 0.91 + 0.14 * streak + 0.04 * fine
                r, g, b = br * mval, bg * mval, bb * mval
                h = 0.65 * streak + 0.35 * fine
                rg = base_rough + (0.045 - 0.065 * streak)
            elif mat_idx == 9:
                # Ultra-smooth liquid-black polished obsidian mirror glass (zero tiles, zero brush streaks!)
                ripple = 0.5 + 0.5 * (fbm - 0.5) * 0.12
                mval = 0.98 + 0.04 * fbm
                r, g, b = br * mval, bg * mval, bb * mval
                h = ripple
                rg = 0.035
            elif mat_idx == 1:
                # Machined satin amber brass with micro-lathe turning marks
                grain = _sample_tile_noise(g32, 32, u * 0.35, v * 3.0)
                turn = 0.5 + 0.5 * math.sin(tau * (v * 28.0 + n2 * 0.18))
                patina = 0.93 + 0.11 * (0.65 * grain + 0.35 * turn)
                r = br * patina
                g = bg * (patina * (0.98 + 0.04 * n1))
                b = bb * (patina * (0.95 + 0.06 * n2))
                h = 0.60 * grain + 0.40 * turn
                rg = base_rough + (0.04 - 0.07 * grain)
            elif mat_idx == 2:
                # Deep polished veined Imperial Emerald Jade stone
                vein = abs(math.sin(tau * (u * 2.0 + v * 1.0 + 0.42 * fbm)))
                vein_mask = vein ** 0.36
                r = br * (0.62 + 0.42 * vein_mask)
                g = bg * (0.68 + 0.36 * vein_mask)
                b = bb * (0.66 + 0.38 * vein_mask)
                h = 0.55 * vein_mask + 0.45 * n2
                rg = base_rough + 0.06 * (1.0 - vein_mask)
            elif mat_idx == 3:
                # Monolithic dark honed architectural black basalt slabs (wide 2x2 subtle joints, zero busy grid!)
                tx = (u * 2.0) % 1.0
                ty = (v * 2.0) % 1.0
                tile_id = int(u * 2.0) * 5 + int(v * 2.0) * 11
                tile_tint = 0.96 + 0.06 * (((tile_id * 37) & 15) / 15.0)
                grout_d = min(min(tx, 1.0 - tx), min(ty, 1.0 - ty))
                grout = 1.0 if grout_d > 0.010 else (grout_d / 0.010)
                strata = 0.5 + 0.5 * math.sin(tau * (v * 3.0 + 0.25 * fbm))
                stone = tile_tint * (0.92 + 0.10 * fbm + 0.04 * strata)
                mix_g = 0.84 + 0.16 * grout
                r = br * stone * mix_g
                g = bg * stone * mix_g
                b = bb * stone * mix_g * 1.02
                h = grout * (0.84 + 0.10 * fbm + 0.06 * strata)
                rg = base_rough + 0.10 * (1.0 - grout) + 0.04 * (0.5 - strata)
            elif mat_idx in (4, 5):
                # Board-formed architectural dark basalt concrete (columns & brise-soleil louvers)
                plank = (u * 6.0) % 1.0
                seam_d = min(plank, 1.0 - plank)
                seam = 1.0 if seam_d > 0.032 else (0.76 + 0.24 * (seam_d / 0.032))
                grain = _sample_tile_noise(g32, 32, u * 2.0, v * 0.5)
                cast = 0.90 + 0.14 * (0.55 * grain + 0.45 * fbm)
                r = br * cast * seam
                g = bg * cast * seam
                b = bb * cast * seam
                h = seam * (0.55 * grain + 0.45 * fbm)
                rg = base_rough + 0.08 * (1.0 - seam) + 0.06 * (0.5 - grain)
            elif mat_idx == 6:
                # Warm fluted ochre Mediterranean travertine stone (organic strata + warm Sirius GI reflector)
                trowel = _sample_tile_noise(g8, 8, u + 0.14 * n1, v + 0.10 * n2)
                strata = 0.5 + 0.5 * math.sin(tau * (v * 9.0 + 0.30 * fbm))
                ashlar_y = (v * 3.0) % 1.0
                sd = min(ashlar_y, 1.0 - ashlar_y)
                seam = 1.0 if sd > 0.015 else (0.86 + 0.14 * (sd / 0.015))
                mottle = (0.91 + 0.12 * trowel + 0.06 * strata) * seam
                r = br * mottle
                g = bg * mottle * (0.98 + 0.03 * strata)
                b = bb * mottle * 0.96
                h = (0.55 * strata + 0.45 * trowel) * seam
                rg = base_rough + 0.08 * (0.5 - strata)
            elif mat_idx == 7:
                # Warm 3000K alabaster skylight diffuser ribs
                rib = 0.5 + 0.5 * math.sin(tau * u * 8.0)
                m = 0.95 + 0.07 * rib
                r, g, b = br * m, bg * m, bb * m
                h = 0.8 * rib + 0.2 * n2
            elif mat_idx == 8:
                # Patinated dark emerald architectural bronze (brushed metal + subtle verdigris veins)
                brush = _sample_tile_noise(g32, 32, u * 0.4, v * 2.2)
                patina_m = max(0.0, (fbm - 0.45) * 1.8)
                r = br * (0.88 + 0.18 * brush) * (1.0 - 0.18 * patina_m)
                g = bg * (0.92 + 0.16 * brush + 0.22 * patina_m)
                b = bb * (0.90 + 0.16 * brush + 0.18 * patina_m)
                h = 0.65 * brush + 0.35 * fbm
                rg = base_rough + 0.22 * patina_m - 0.06 * brush
                mt = max(0.0, base_metal - 0.28 * patina_m)
            else:
                m = 0.90 + 0.18 * fbm
                r, g, b = br * m, bg * m, bb * m
                h = fbm

            idx = row + x
            heights[idx] = h
            rough_map[idx] = max(0.06, min(0.98, rg))
            metal_map[idx] = max(0.0, min(1.0, mt))
            p = idx * 4
            albedo_px[p] = _lin_to_srgb_u8(r)
            albedo_px[p + 1] = _lin_to_srgb_u8(g)
            albedo_px[p + 2] = _lin_to_srgb_u8(b)
            albedo_px[p + 3] = 255

    # Periodic Sobel tangent-space normal map + roughness (B) + metallic (A)
    # Normalized by Sobel weight sum (4.0) for crisp, physically-plausible architectural micro-relief
    nrm_px = bytearray(size * size * 4)
    strength = (
        0.34 if mat_idx == 3 else (
        0.26 if mat_idx in (4, 5, 6) else (
        0.16 if mat_idx in (2, 8) else 0.09))
    ) * 0.25
    mask = size - 1
    for y in range(size):
        ym = ((y - 1) & mask) * size
        yc = y * size
        yp = ((y + 1) & mask) * size
        for x in range(size):
            xm = (x - 1) & mask
            xp = (x + 1) & mask
            gx = (
                (heights[ym + xp] + 2.0 * heights[yc + xp] + heights[yp + xp])
                - (heights[ym + xm] + 2.0 * heights[yc + xm] + heights[yp + xm])
            ) * strength
            gy = (
                (heights[yp + xm] + 2.0 * heights[yp + x] + heights[yp + xp])
                - (heights[ym + xm] + 2.0 * heights[ym + x] + heights[ym + xp])
            ) * strength
            nx, ny, nz = vec_norm(-gx, gy, 1.0)  # Rows grow down, green points up.
            idx = yc + x
            p = idx * 4
            nrm_px[p] = _clamp_u8(nx * 0.5 + 0.5)
            nrm_px[p + 1] = _clamp_u8(ny * 0.5 + 0.5)
            nrm_px[p + 2] = _clamp_u8(rough_map[idx])
            nrm_px[p + 3] = _clamp_u8(metal_map[idx])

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

    prev = bytearray(stride)
    recon = bytearray(h * stride)
    src = 0
    for y in range(h):
        ftype = decomp[src]
        src += 1
        row = bytearray(decomp[src : src + stride])
        src += stride
        if ftype == 1:  # Sub
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ftype == 2:  # Up
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ftype == 3:  # Average
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:  # Paeth
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        recon[y * stride : (y + 1) * stride] = row
        prev = row

    if color_type == 6:
        return w, h, recon
    out = bytearray(w * h * 4)
    if color_type == 2:
        for i in range(w * h):
            s = i * 3
            d = i * 4
            out[d] = recon[s]
            out[d + 1] = recon[s + 1]
            out[d + 2] = recon[s + 2]
            out[d + 3] = 255
    elif color_type == 0:
        for i in range(w * h):
            g = recon[i]
            d = i * 4
            out[d] = out[d + 1] = out[d + 2] = g
            out[d + 3] = 255
    elif color_type == 4:
        for i in range(w * h):
            g = recon[i * 2]
            d = i * 4
            out[d] = out[d + 1] = out[d + 2] = g
            out[d + 3] = recon[i * 2 + 1]
    elif color_type == 3:
        plen = len(palette) // 3
        for i in range(w * h):
            pi = recon[i]
            d = i * 4
            if pi < plen:
                out[d] = palette[pi * 3]
                out[d + 1] = palette[pi * 3 + 1]
                out[d + 2] = palette[pi * 3 + 2]
                out[d + 3] = trns[pi] if pi < len(trns) else 255
            else:
                out[d + 3] = 255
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
    out = bytearray(nw * nh * 4)
    sx = float(w) / float(nw)
    sy = float(h) / float(nh)
    for y in range(nh):
        fy = (y + 0.5) * sy - 0.5
        y0 = max(0, min(h - 1, int(math.floor(fy))))
        y1 = min(h - 1, y0 + 1)
        ty = max(0.0, min(1.0, fy - y0))
        r0 = y0 * w * 4
        r1 = y1 * w * 4
        dst_r = y * nw * 4
        for x in range(nw):
            fx = (x + 0.5) * sx - 0.5
            x0 = max(0, min(w - 1, int(math.floor(fx))))
            x1 = min(w - 1, x0 + 1)
            tx = max(0.0, min(1.0, fx - x0))
            i00 = r0 + x0 * 4
            i10 = r0 + x1 * 4
            i01 = r1 + x0 * 4
            i11 = r1 + x1 * 4
            d = dst_r + x * 4
            w00 = (1.0 - tx) * (1.0 - ty)
            w10 = tx * (1.0 - ty)
            w01 = (1.0 - tx) * ty
            w11 = tx * ty
            for c in range(4):
                v = rgba[i00 + c] * w00 + rgba[i10 + c] * w10 + rgba[i01 + c] * w01 + rgba[i11 + c] * w11
                out[d + c] = int(v + 0.5)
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

