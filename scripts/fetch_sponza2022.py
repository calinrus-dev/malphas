#!/usr/bin/env python3
"""Ephemeral HTTP-Range RemoteZip downloader and BC7/KTX2 instanced baker for Intel Sponza 2022.

Extracts ONLY the glTF 2.0 files (`NewSponza_Main_glTF_003.gltf`, `.bin`, `textures/`, `credits_license.txt`)
from Intel's official 3.71 GB archive via HTTP Range requests, avoiding gigabytes of 3ds Max / USD / FBX files.

Attribution:
  Intel GPU Research Samples — New Sponza Base Scene (2022), Frank Meinl and Anton Kaplanyan. See the included credits_license.txt.
  Source: https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html
"""

from __future__ import annotations

import argparse
import concurrent.futures
import io
import json
import os
import struct
import sys
import tempfile
import time
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import fetch_bistro as fb  # noqa: E402
import malphas_baker as mb  # noqa: E402

SPONZA_DIR = ROOT / "bench" / ".cache" / "sponza2022"
INTEL_SPONZA_BASE_URL = "https://cdrdv2.intel.com/v1/dl/getContent/830833"
INTEL_SPONZA_CURTAINS_URL = "https://cdrdv2.intel.com/v1/dl/getContent/726650"
USER_AGENT = "MalphasEngine-Bench/1.0 (+https://github.com/calinrus-dev/malphas-engine)"


class RemoteZipFile(io.RawIOBase):
    """Seekable read-only HTTP Range stream so zipfile.ZipFile reads only selected members."""

    def __init__(self, url: str) -> None:
        self.url = url
        self._pos = 0
        req = urllib.request.Request(url, method="HEAD", headers={"User-Agent": USER_AGENT})
        with urllib.request.urlopen(req, timeout=30) as resp:
            cl = resp.headers.get("Content-Length")
            if not cl:
                raise RuntimeError(f"Server did not provide Content-Length for {url}")
            self._size = int(cl)

    def readable(self) -> bool:
        return True

    def seekable(self) -> bool:
        return True

    def seek(self, offset: int, whence: int = io.SEEK_SET) -> int:
        if whence == io.SEEK_SET:
            self._pos = offset
        elif whence == io.SEEK_CUR:
            self._pos += offset
        elif whence == io.SEEK_END:
            self._pos = self._size + offset
        self._pos = max(0, min(self._size, self._pos))
        return self._pos

    def tell(self) -> int:
        return self._pos

    def read(self, size: int = -1) -> bytes:
        if self._pos >= self._size:
            return b""
        if size is None or size < 0:
            end = self._size - 1
        else:
            if size == 0:
                return b""
            end = min(self._size - 1, self._pos + size - 1)
        req = urllib.request.Request(
            self.url,
            headers={"User-Agent": USER_AGENT, "Range": f"bytes={self._pos}-{end}"},
        )
        with urllib.request.urlopen(req, timeout=60) as resp:
            data = resp.read()
        self._pos += len(data)
        return data


def _wants_member(name: str) -> bool:
    low = name.lower()
    if low.endswith("/") or "__macosx" in low:
        return False
    if low.endswith((".gltf", ".bin", "credits_license.txt", "readme.txt", "license.txt")):
        return True
    if "/textures/" in low and low.endswith((".png", ".jpg", ".jpeg")):
        return True
    return False


def fetch_sponza_gltf(out_dir: Path, include_curtains: bool = False, workers: int = 8) -> Path:
    out_dir.mkdir(parents=True, exist_ok=True)
    existing = sorted(out_dir.rglob("NewSponza_Main_glTF_*.gltf"))
    if existing and (existing[0].parent / "textures").is_dir() and len(list((existing[0].parent / "textures").glob("*"))) >= 100:
        print(f"Using cached Intel Sponza 2022 glTF: {existing[0]}", flush=True)
        return existing[0]

    urls = [("base", INTEL_SPONZA_BASE_URL)]
    if include_curtains:
        urls.append(("curtains", INTEL_SPONZA_CURTAINS_URL))

    for tag, url in urls:
        print(f"Inspecting Intel Sponza 2022 ({tag}) remote archive via HTTP Range...", flush=True)
        rz = RemoteZipFile(url)
        with zipfile.ZipFile(rz) as zf:
            members = [m for m in zf.infolist() if _wants_member(m.filename)]
        todo = []
        for m in members:
            rel = Path(m.filename)
            if rel.is_absolute() or ".." in rel.parts:
                continue
            dst = out_dir / rel
            if dst.is_file() and dst.stat().st_size == m.file_size:
                continue
            todo.append((m.filename, m.file_size, dst))
        total_mb = sum(m.compress_size for m in members) / (1024.0 * 1024.0)
        print(f"Extracting {len(todo)}/{len(members)} remaining glTF/texture files (~{total_mb:.1f} MiB total, {workers} parallel streams)...", flush=True)

        def _fetch_one(item: tuple[str, int, Path]) -> str:
            fname, _fsz, dst = item
            dst.parent.mkdir(parents=True, exist_ok=True)
            part = dst.with_suffix(dst.suffix + ".part")
            local_rz = RemoteZipFile(url)
            with zipfile.ZipFile(local_rz) as lzf:
                with lzf.open(fname) as src, open(part, "wb") as out:
                    while True:
                        chunk = src.read(1 << 20)
                        if not chunk:
                            break
                        out.write(chunk)
            part.replace(dst)
            return fname

        if todo:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
                done = 0
                for fname in ex.map(_fetch_one, todo):
                    done += 1
                    if done % 10 == 0 or done == len(todo):
                        print(f"  [{done}/{len(todo)}] {fname}", flush=True)

    found = sorted(out_dir.rglob("NewSponza_Main_glTF_*.gltf"))
    if not found:
        raise RuntimeError(f"NewSponza_Main_glTF_*.gltf not found under {out_dir}")
    return found[0]


def _encode_sponza_material(
    m_idx: int,
    base_dir: Path,
    bc_uri: str | None,
    nrm_uri: str | None,
    mr_uri: str | None,
    rough_def: float,
    metal_def: float,
    ktx_bin: Path,
    cache_tex_dir: Path,
    max_tex: int,
) -> tuple[int, bytes | None, bytes | None]:
    import numpy as np
    from PIL import Image

    alb_cache = cache_tex_dir / f"m{m_idx:04d}_alb.ktx2"
    nrm_cache = cache_tex_dir / f"m{m_idx:04d}_nrm.ktx2"
    alb_bytes = alb_cache.read_bytes() if alb_cache.is_file() else None
    nrm_bytes = nrm_cache.read_bytes() if nrm_cache.is_file() else None
    if (bc_uri is None or alb_bytes is not None) and ((nrm_uri is None and mr_uri is None) or nrm_bytes is not None):
        return m_idx, alb_bytes, nrm_bytes

    def _load_rgba(uri: str | None) -> Image.Image | None:
        if not uri:
            return None
        p = base_dir / uri
        if not p.is_file():
            return None
        im = Image.open(p).convert("RGBA")
        w, h = im.size
        if max(w, h) > max_tex:
            s = max_tex / float(max(w, h))
            nw = max(4, (int(w * s) // 4) * 4)
            nh = max(4, (int(h * s) // 4) * 4)
            im = im.resize((nw, nh), Image.Resampling.LANCZOS)
        elif (w % 4) != 0 or (h % 4) != 0:
            im = im.resize((max(4, (w // 4) * 4), max(4, (h // 4) * 4)), Image.Resampling.LANCZOS)
        return im

    with tempfile.TemporaryDirectory(prefix=f"sponza_m{m_idx}_") as td:
        tmp = Path(td)
        if bc_uri is not None and alb_bytes is None:
            im = _load_rgba(bc_uri)
            if im is not None:
                p_in = tmp / "bc.png"
                im.save(p_in)
                alb_bytes = fb._encode_png_to_bc7_ktx2(ktx_bin, p_in, alb_cache, True, tmp, "bc")

        if (nrm_uri is not None or mr_uri is not None) and nrm_bytes is None:
            im_n = _load_rgba(nrm_uri)
            im_m = _load_rgba(mr_uri)
            if im_n is not None or im_m is not None:
                tw = max(im_n.width if im_n else 16, im_m.width if im_m else 16)
                th = max(im_n.height if im_n else 16, im_m.height if im_m else 16)
                out = np.empty((th, tw, 4), dtype=np.uint8)
                if im_n is not None:
                    if im_n.size != (tw, th):
                        im_n = im_n.resize((tw, th), Image.Resampling.LANCZOS)
                    na = np.asarray(im_n, dtype=np.uint8)
                    out[:, :, 0] = na[:, :, 0]
                    out[:, :, 1] = na[:, :, 1]
                else:
                    out[:, :, 0] = 128
                    out[:, :, 1] = 128
                if im_m is not None:
                    if im_m.size != (tw, th):
                        im_m = im_m.resize((tw, th), Image.Resampling.LANCZOS)
                    ma = np.asarray(im_m, dtype=np.uint8)
                    out[:, :, 2] = np.clip(ma[:, :, 1], 15, 250)  # glTF G = roughness
                    out[:, :, 3] = ma[:, :, 2]                     # glTF B = metallic
                else:
                    out[:, :, 2] = int(max(15, min(250, round(rough_def * 255.0))))
                    out[:, :, 3] = int(max(0, min(255, round(metal_def * 255.0))))
                p_na = tmp / "na.png"
                Image.fromarray(out, mode="RGBA").save(p_na)
                nrm_bytes = fb._encode_png_to_bc7_ktx2(ktx_bin, p_na, nrm_cache, False, tmp, "na")

    return m_idx, alb_bytes, nrm_bytes


def bake_sponza2022_mpak(gltf_path: Path, out_mpak: Path, ktx_bin: Path, max_tex: int = 1024, workers: int = 12) -> Path:
    import numpy as np

    t0 = time.perf_counter()
    base_dir = gltf_path.parent
    gltf = json.loads(gltf_path.read_text(encoding="utf-8"))
    buffers_raw = [(base_dir / b["uri"]).read_bytes() for b in gltf["buffers"]]
    bin_mv = memoryview(buffers_raw[0])

    textures = gltf.get("textures", [])
    images = gltf.get("images", [])

    def uri_of(tex_info: dict | None) -> str | None:
        if not tex_info or "index" not in tex_info:
            return None
        tdesc = textures[int(tex_info["index"])]
        sidx = tdesc.get("extensions", {}).get("KHR_texture_basisu", {}).get("source", tdesc.get("source"))
        return images[int(sidx)].get("uri") if sidx is not None else None

    cache_tex_dir = SPONZA_DIR / f"bc7_{max_tex}"
    cache_tex_dir.mkdir(parents=True, exist_ok=True)
    mats_desc = gltf.get("materials", [])
    materials: list[mb.BakedMaterial] = []
    mat_jobs = []
    for mi, m in enumerate(mats_desc):
        pbr = m.get("pbrMetallicRoughness", {})
        bc = pbr.get("baseColorFactor", [1.0, 1.0, 1.0, 1.0])
        em = m.get("emissiveFactor", [0.0, 0.0, 0.0])
        alpha_mask = str(m.get("alphaMode", "OPAQUE")).upper() == "MASK"
        rough = float(pbr.get("roughnessFactor", 0.6))
        metal = float(pbr.get("metallicFactor", 0.0))
        materials.append(
            mb.BakedMaterial(
                albedo=(float(bc[0]), float(bc[1]), float(bc[2])),
                roughness=rough,
                emissive=(float(em[0]), float(em[1]), float(em[2])),
                metallic=metal,
                alpha_mask=alpha_mask,
                base_alpha=float(bc[3]) if alpha_mask and len(bc) >= 4 else 1.0,
                double_sided=bool(m.get("doubleSided", False)),
                alpha_cutoff=max(0.0, min(1.0, float(m.get("alphaCutoff", 0.5)))),
            )
        )
        bc_uri = uri_of(pbr.get("baseColorTexture"))
        nrm_uri = uri_of(m.get("normalTexture"))
        mr_uri = uri_of(pbr.get("metallicRoughnessTexture"))
        mat_jobs.append((mi, bc_uri, nrm_uri, mr_uri, rough, metal))

    print(f"Transcoding {len(mat_jobs)} Intel Sponza 2022 PBR materials to BC7 KTX2 ({max_tex}px, {workers} threads)...", flush=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [
            ex.submit(_encode_sponza_material, mi, base_dir, bc, nr, mr, r, me, ktx_bin, cache_tex_dir, max_tex)
            for (mi, bc, nr, mr, r, me) in mat_jobs
        ]
        done = 0
        for fut in concurrent.futures.as_completed(futs):
            mi, alb, nrm = fut.result()
            materials[mi].albedo_ktx2 = alb
            materials[mi].nrm_arm_ktx2 = nrm
            done += 1
            if done % 15 == 0 or done == len(mat_jobs):
                print(f"  encoded {done}/{len(mat_jobs)} materials ({time.perf_counter() - t0:.1f}s)", flush=True)

    # Walk scene graph + deduplicate primitives into canonical MINST001 + MMSH0001
    gltf_nodes = gltf.get("nodes", [])
    scenes = gltf.get("scenes", [{"nodes": list(range(len(gltf_nodes)))}])
    roots = [int(r) for r in scenes[int(gltf.get("scene", 0))].get("nodes", [])]
    node_instances: list[tuple[int, list[float]]] = []

    def _visit(ni: int, parent_m: list[float]) -> None:
        nd = gltf_nodes[ni]
        wm = mb._mat4_mul(parent_m, mb._mat4_from_node(nd))
        if "mesh" in nd:
            node_instances.append((int(nd["mesh"]), wm))
        for ch in nd.get("children", []):
            _visit(int(ch), wm)

    for r in roots:
        _visit(r, mb._mat4_ident())

    gltf_meshes = gltf.get("meshes", [])
    unique_map: dict[tuple[int, int], tuple[int, int]] = {}
    mesh_blobs: list[bytes] = []
    instances: list[mb.BakedInstance] = []
    total_verts = 0
    total_tris = 0

    for mi, wm in node_instances:
        for pi, prim in enumerate(gltf_meshes[mi].get("primitives", [])):
            if prim.get("mode", 4) != 4 or "POSITION" not in prim.get("attributes", {}):
                continue
            raw_mat = int(prim.get("material", 0))
            if raw_mat < len(mats_desc) and str(mats_desc[raw_mat].get("alphaMode", "OPAQUE")).upper() == "BLEND":
                continue  # Skip translucent decal overlays in opaque Visibility Buffer pass
            key = (mi, pi)
            if key in unique_map:
                uid, u_mat = unique_map[key]
                instances.append(mb.BakedInstance(mb._mat4_to_row3x4(wm), uid, u_mat, 1))
                continue
            if len(mesh_blobs) >= mb.MAX_MESH_ASSETS:
                continue
            attrs = prim["attributes"]
            pos = fb._read_acc_np(gltf, bin_mv, int(attrs["POSITION"])).astype(np.float32, copy=False)
            nrm = fb._read_acc_np(gltf, bin_mv, int(attrs["NORMAL"])).astype(np.float32, copy=False) if "NORMAL" in attrs else np.tile(np.array([0.0, 1.0, 0.0], dtype=np.float32), (len(pos), 1))
            uv = fb._read_acc_np(gltf, bin_mv, int(attrs["TEXCOORD_0"])).astype(np.float32, copy=False) if "TEXCOORD_0" in attrs else np.zeros((len(pos), 2), dtype=np.float32)
            tan = fb._read_acc_np(gltf, bin_mv, int(attrs["TANGENT"]))[:, :3].astype(np.float32, copy=False) if "TANGENT" in attrs else np.tile(np.array([1.0, 0.0, 0.0], dtype=np.float32), (len(pos), 1))
            idx = fb._read_acc_np(gltf, bin_mv, int(prim["indices"])).astype(np.uint32, copy=False) if "indices" in prim else np.arange(len(pos), dtype=np.uint32)
            mat_idx = int(prim.get("material", 0)) + 1
            uid = len(mesh_blobs)
            mesh_blobs.append(fb._pack_mmesh_fast(pos, nrm, uv, tan, idx, mat_idx))
            unique_map[key] = (uid, mat_idx)
            instances.append(mb.BakedInstance(mb._mat4_to_row3x4(wm), uid, mat_idx, 1))
            total_verts += len(pos)
            total_tris += len(idx) // 3

    entries: list[tuple[str, int, bytes]] = [
        ("manifest.mbak", mb.MPAK_KIND_MANIFEST, mb.pack_manifest(len(mesh_blobs), len(materials))),
        ("materials.mmat", mb.MPAK_KIND_MMAT, mb.pack_mmat(materials)),
        ("materials_flags.bin", mb.MPAK_KIND_MAT_FLAGS, mb.pack_mat_flags(materials)),
        ("instances.minst", mb.MPAK_KIND_MINST, mb.pack_minst(instances)),
    ]
    for idx_m, blob in enumerate(mesh_blobs):
        entries.append((f"mesh/{idx_m}.mmesh", mb.MPAK_KIND_MMESH, blob))
    tex_count = 0
    for m_idx, mat in enumerate(materials):
        if mat.albedo_ktx2 is not None:
            entries.append((f"tex/{m_idx}_albedo.ktx2", mb.MPAK_KIND_MTEX, mat.albedo_ktx2))
            tex_count += 1
        if mat.nrm_arm_ktx2 is not None:
            entries.append((f"tex/{m_idx}_nrm_arm.ktx2", mb.MPAK_KIND_MTEX, mat.nrm_arm_ktx2))
            tex_count += 1

    out_mpak.parent.mkdir(parents=True, exist_ok=True)
    pak_size = mb.write_mpak(entries, out_mpak)
    dt = time.perf_counter() - t0
    print(
        f"PASS SPONZA2022 BAKER | mpak={out_mpak} ({pak_size / (1024*1024):.1f} MiB) "
        f"meshes={len(mesh_blobs)} mats={len(materials)} insts={len(instances)} tex={tex_count} "
        f"verts={total_verts:,} tris={total_tris:,} time={dt:.1f}s",
        flush=True,
    )
    return out_mpak


def main() -> int:
    ap = argparse.ArgumentParser(description="Fetch & bake Intel Sponza 2022 via HTTP-Range RemoteZip.")
    ap.add_argument("--bake", action="store_true", help="Transcode PBR textures to BC7 KTX2 and bake .mpak")
    ap.add_argument("--include-curtains", action="store_true", help="Also extract Colorful Curtains add-on zip")
    ap.add_argument("--max-tex", type=int, default=1024, help="Max texture dimension (default 1024)")
    ap.add_argument("--workers", type=int, default=12, help="Parallel BC7 transcode threads")
    ap.add_argument("--out", type=Path, default=SPONZA_DIR / "intel_sponza_2022.mpak", help="Output .mpak path")
    args = ap.parse_args()

    gltf_path = fetch_sponza_gltf(SPONZA_DIR / "extracted", include_curtains=args.include_curtains)
    if args.bake:
        ktx_bin = fb.ensure_ktx_cli()
        bake_sponza2022_mpak(gltf_path, args.out, ktx_bin, max_tex=args.max_tex, workers=args.workers)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
