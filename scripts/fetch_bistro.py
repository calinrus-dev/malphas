#!/usr/bin/env python3
"""Ephemeral downloader and fast BC7/KTX2 baker for Amazon Lumberyard Bistro Exterior (CC-BY 4.0).

Caches everything inside gitignored `bench/.cache/` so no large third-party assets or tools
are ever committed to the Malphas repository.

Attribution:
  Amazon Lumberyard Bistro (v5.2), Open Research Content Archive (ORCA), CC-BY 4.0.
  glTF + KTX2 conversion via https://github.com/qian-o/GLTF-Assets (CC-BY 4.0).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import math
import os
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import malphas_baker as mb  # noqa: E402

CACHE_DIR = ROOT / "bench" / ".cache"
BISTRO_DIR = CACHE_DIR / "bistro"
REPO_DIR = BISTRO_DIR / "repo"
KTX_DIR = CACHE_DIR / "tools" / "ktx"

KTX_VERSION = "4.4.2"
KTX_URL = (
    f"https://github.com/KhronosGroup/KTX-Software/releases/download/"
    f"v{KTX_VERSION}/KTX-Software-{KTX_VERSION}-Linux-x86_64.tar.bz2"
)
BISTRO_REPO_URL = "https://github.com/qian-o/GLTF-Assets.git"


def run(cmd: list[str], cwd: Path | None = None, env: dict[str, str] | None = None) -> None:
    print("+", " ".join(cmd), flush=True)
    subprocess.run(cmd, cwd=cwd, env=env, check=True)


def ensure_ktx_cli() -> Path:
    sys_ktx = shutil.which("ktx")
    if sys_ktx:
        return Path(sys_ktx)
    local_ktx = KTX_DIR / "bin" / "ktx"
    if local_ktx.is_file():
        return local_ktx
    KTX_DIR.mkdir(parents=True, exist_ok=True)
    archive = CACHE_DIR / "tools" / f"KTX-Software-{KTX_VERSION}-Linux-x86_64.tar.bz2"
    if not archive.is_file():
        print(f"Downloading Khronos KTX-Software v{KTX_VERSION}...", flush=True)
        urllib.request.urlretrieve(KTX_URL, archive)
    print(f"Extracting {archive.name} -> {KTX_DIR}...", flush=True)
    with tarfile.open(archive, "r:bz2") as tf:
        members = tf.getmembers()
        prefix = members[0].name.split("/")[0] if members else ""
        for m in members:
            rel = m.name[len(prefix) + 1 :] if prefix and m.name.startswith(prefix + "/") else m.name
            if not rel or rel.startswith("/") or ".." in Path(rel).parts:
                continue
            dst = KTX_DIR / rel
            if m.isdir():
                dst.mkdir(parents=True, exist_ok=True)
            elif m.issym():
                dst.parent.mkdir(parents=True, exist_ok=True)
                if dst.exists() or dst.is_symlink():
                    dst.unlink()
                dst.symlink_to(m.linkname)
            elif m.isfile():
                dst.parent.mkdir(parents=True, exist_ok=True)
                fobj = tf.extractfile(m)
                if fobj is not None:
                    with open(dst, "wb") as out:
                        shutil.copyfileobj(fobj, out)
                    os.chmod(dst, m.mode & 0o777)
    archive.unlink(missing_ok=True)
    if not local_ktx.is_file():
        raise RuntimeError(f"ktx binary missing after extraction at {local_ktx}")
    return local_ktx


def ensure_bistro_repo(include_interior: bool = False) -> Path:
    BISTRO_DIR.mkdir(parents=True, exist_ok=True)
    gltf_path = REPO_DIR / "Bistro" / "BistroExterior.gltf"
    bin_path = REPO_DIR / "Bistro" / "BistroExterior.bin"

    env = os.environ.copy()
    local_bin = str(Path.home() / ".local" / "bin")
    if local_bin not in env.get("PATH", ""):
        env["PATH"] = f"{local_bin}:{env.get('PATH', '')}"

    if not (REPO_DIR / ".git").exists():
        env_no_smudge = env.copy()
        env_no_smudge["GIT_LFS_SKIP_SMUDGE"] = "1"
        run(
            [
                "git", "clone", "--depth", "1", "--filter=blob:none",
                "--no-checkout", BISTRO_REPO_URL, str(REPO_DIR),
            ],
            env=env_no_smudge,
        )
        sparse = [
            "Bistro/BistroExterior.gltf",
            "Bistro/BistroExterior.bin",
            "Bistro/Textures",
            "Bistro/LICENSE.txt",
            "Bistro/README.md",
        ]
        if include_interior:
            sparse.extend(["Bistro/BistroInterior_Wine.gltf", "Bistro/BistroInterior_Wine.bin"])
        run(["git", "sparse-checkout", "set", "--no-cone", *sparse], cwd=REPO_DIR, env=env_no_smudge)
        run(["git", "checkout"], cwd=REPO_DIR, env=env_no_smudge)

    if not gltf_path.is_file():
        raise RuntimeError(f"Missing {gltf_path} after sparse checkout")

    g = json.loads(gltf_path.read_text(encoding="utf-8"))
    uris = sorted({img["uri"] for img in g.get("images", []) if "uri" in img})
    need_lfs_pull = (not bin_path.is_file()) or (bin_path.stat().st_size < 1_000_000)
    if not need_lfs_pull:
        for u in uris:
            p = REPO_DIR / "Bistro" / u
            if not p.is_file() or (p.stat().st_size < 180 and b"git-lfs.github.com/spec/v1" in p.read_bytes()[:80]):
                need_lfs_pull = True
                break

    if need_lfs_pull:
        inc = ["Bistro/BistroExterior.bin"] + [f"Bistro/{u}" for u in uris]
        if include_interior:
            inc.append("Bistro/BistroInterior_Wine.bin")
        chunk_size = 80
        for i in range(0, len(inc), chunk_size):
            batch = ",".join(inc[i : i + chunk_size])
            run(["git", "lfs", "pull", f"--include={batch}"], cwd=REPO_DIR, env=env)

    bin_sz = bin_path.stat().st_size
    if bin_sz < 1_000_000:
        raise RuntimeError(f"BistroExterior.bin looks like an un-pulled LFS pointer ({bin_sz} B)")
    tex_bytes = sum((REPO_DIR / "Bistro" / u).stat().st_size for u in uris if (REPO_DIR / "Bistro" / u).is_file())
    print(
        f"PASS FETCH BISTRO | gltf={gltf_path.relative_to(ROOT)} "
        f"bin={bin_sz / (1024*1024):.1f}MiB textures={len(uris)} ({tex_bytes / (1024*1024):.1f}MiB)",
        flush=True,
    )
    return gltf_path


def _clamp_pot(val: int, cap: int) -> int:
    v = min(max(val, 16), cap)
    p = 16
    while p * 2 <= v:
        p *= 2
    return p


def _extract_ktx2_rgba(ktx_bin: Path, src_ktx2: Path, max_dim: int | None, tmp_dir: Path, tag: str):
    from PIL import Image

    out_png = tmp_dir / f"{tag}.png"
    subprocess.run(
        [str(ktx_bin), "extract", str(src_ktx2), str(out_png)],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    im = Image.open(out_png).convert("RGBA")
    if max_dim is None:
        return im
    tw, th = _clamp_pot(im.width, max_dim), _clamp_pot(im.height, max_dim)
    if im.width != tw or im.height != th:
        im = im.resize((tw, th), Image.Resampling.LANCZOS)
    return im


def _encode_emission(image, max_tex: int, ktx_bin: Path, tmp: Path) -> bytes:
    from PIL import Image

    rgb = image.convert("RGB")
    size = (_clamp_pot(image.width, max_tex), _clamp_pot(image.height, max_tex))
    if rgb.size != size:
        rgb = rgb.resize(size, Image.Resampling.LANCZOS)
    png = tmp / "rgb.png"
    rgb.convert("RGBA").save(png)
    return _encode_png_to_bc7_ktx2(ktx_bin, png, tmp / "light.ktx2", True, tmp, "light")


def _emission(material: dict, base_dir: Path, uri: str | None, ktx_bin: Path, max_tex: int):
    strength = float(material.get("extensions", {}).get("KHR_materials_emissive_strength", {}).get("emissiveStrength", 1))
    factor = tuple(float(v) * strength for v in material.get("emissiveFactor", [0, 0, 0]))
    if "emissiveTexture" not in material:
        return factor, None
    if not uri:
        raise ValueError("Missing emissive texture source")
    # Inspect the original RGB. Resizing can erase detail, and glTF ignores emission alpha.
    with tempfile.TemporaryDirectory() as td:
        image = _extract_ktx2_rgba(ktx_bin, base_dir / uri, None, Path(td), "emission")
        ranges = image.getextrema()[:3]
        if any(low != high for low, high in ranges):
            return factor, _encode_emission(image, max_tex, ktx_bin, Path(td))
    return tuple(value * mb._SRGB_TO_LIN[low] for value, (low, _) in zip(factor, ranges)), None


def _encode_png_to_bc7_ktx2(ktx_bin: Path, png_path: Path, out_ktx2: Path, srgb: bool, tmp_dir: Path, tag: str) -> bytes:
    ua_path = tmp_dir / f"{tag}_ua.ktx2"
    fmt = "R8G8B8A8_SRGB" if srgb else "R8G8B8A8_UNORM"
    tf = "srgb" if srgb else "linear"
    subprocess.run(
        [
            str(ktx_bin), "create", "--format", fmt, "--assign-tf", tf,
            "--generate-mipmap", "--encode", "uastc", "--uastc-quality", "1",
            str(png_path), str(ua_path),
        ],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    subprocess.run(
        [str(ktx_bin), "transcode", "--target", "bc7", str(ua_path), str(out_ktx2)],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    return out_ktx2.read_bytes()


def _bake_one_material_textures(
    m_idx: int,
    base_dir: Path,
    bc_uri: str | None,
    nrm_uri: str | None,
    spec_uri: str | None,
    rough_def: float,
    metal_def: float,
    max_tex: int,
    ktx_bin: Path,
    cache_tex_dir: Path,
) -> tuple[int, bytes | None, bytes | None]:
    import numpy as np
    from PIL import Image

    alb_cache = cache_tex_dir / f"{m_idx}_albedo.ktx2"
    nrm_cache = cache_tex_dir / f"{m_idx}_nrm_arm.ktx2"
    alb_bytes = alb_cache.read_bytes() if alb_cache.is_file() else None
    nrm_bytes = nrm_cache.read_bytes() if nrm_cache.is_file() else None
    if (bc_uri is None or alb_bytes is not None) and ((nrm_uri is None and spec_uri is None) or nrm_bytes is not None):
        return m_idx, alb_bytes, nrm_bytes

    with tempfile.TemporaryDirectory(prefix=f"bistro_m{m_idx}_") as td:
        tmp = Path(td)
        if bc_uri is not None and alb_bytes is None:
            src = base_dir / bc_uri
            if src.is_file():
                im = _extract_ktx2_rgba(ktx_bin, src, max_tex, tmp, "bc")
                p_in = tmp / "bc_in.png"
                im.save(p_in)
                alb_bytes = _encode_png_to_bc7_ktx2(ktx_bin, p_in, alb_cache, True, tmp, "bc")

        if (nrm_uri is not None or spec_uri is not None) and nrm_bytes is None:
            im_n = _extract_ktx2_rgba(ktx_bin, base_dir / nrm_uri, max_tex, tmp, "nrm") if nrm_uri and (base_dir / nrm_uri).is_file() else None
            im_s = _extract_ktx2_rgba(ktx_bin, base_dir / spec_uri, max_tex, tmp, "spc") if spec_uri and (base_dir / spec_uri).is_file() else None
            if im_n is not None or im_s is not None:
                tw = max(im_n.width if im_n else 16, im_s.width if im_s else 16)
                th = max(im_n.height if im_n else 16, im_s.height if im_s else 16)
                out = np.empty((th, tw, 4), dtype=np.uint8)
                if im_n is not None:
                    if im_n.size != (tw, th):
                        im_n = im_n.resize((tw, th), Image.Resampling.LANCZOS)
                    na = np.asarray(im_n, dtype=np.uint8)
                    out[:, :, 0] = na[:, :, 0]
                    out[:, :, 1] = 255 - na[:, :, 1]  # DirectX -> OpenGL tangent-space Y flip
                else:
                    out[:, :, 0] = 128
                    out[:, :, 1] = 128
                if im_s is not None:
                    if im_s.size != (tw, th):
                        im_s = im_s.resize((tw, th), Image.Resampling.LANCZOS)
                    sa = np.asarray(im_s, dtype=np.uint8)
                    # Bistro Specular convention: R = AO, G = Roughness, B = Metalness
                    out[:, :, 2] = np.clip(sa[:, :, 1], 15, 250)
                    out[:, :, 3] = sa[:, :, 2]
                else:
                    out[:, :, 2] = int(max(15, min(250, round(rough_def * 255.0))))
                    out[:, :, 3] = int(max(0, min(255, round(metal_def * 255.0))))
                p_na = tmp / "na_in.png"
                Image.fromarray(out, mode="RGBA").save(p_na)
                nrm_bytes = _encode_png_to_bc7_ktx2(ktx_bin, p_na, nrm_cache, False, tmp, "na")

    return m_idx, alb_bytes, nrm_bytes


def _read_acc_np(gltf: dict, bin_bytes: memoryview, acc_idx: int):
    import numpy as np

    acc = gltf["accessors"][acc_idx]
    bv = gltf["bufferViews"][acc["bufferView"]]
    count = int(acc["count"])
    ct = int(acc["componentType"])
    dt_map = {5120: np.int8, 5121: np.uint8, 5122: np.int16, 5123: np.uint16, 5125: np.uint32, 5126: np.float32}
    comp_map = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}
    dt = np.dtype(dt_map[ct]).newbyteorder("<")
    ncomp = comp_map[acc["type"]]
    elem_sz = dt.itemsize * ncomp
    stride = int(bv.get("byteStride", 0))
    off = int(bv.get("byteOffset", 0)) + int(acc.get("byteOffset", 0))
    if stride == 0 or stride == elem_sz:
        arr = np.frombuffer(bin_bytes[off : off + count * elem_sz], dtype=dt)
        return arr.reshape((count, ncomp)) if ncomp > 1 else arr
    raw = np.frombuffer(bin_bytes[off : off + (count - 1) * stride + elem_sz], dtype=np.uint8)
    strided = np.lib.stride_tricks.as_strided(raw, shape=(count, elem_sz), strides=(stride, 1))
    arr = np.ascontiguousarray(strided).view(dt)
    return arr.reshape((count, ncomp)) if ncomp > 1 else arr


def _read_tangents_np(gltf, bin_bytes, accessor):
    """Match the general baker. Unit tangents encode +1, half-length tangents encode -1."""
    import numpy as np

    source = _read_acc_np(gltf, bin_bytes, int(accessor))
    if source.ndim != 2 or source.shape[1] != 4 or not np.all(np.abs(source[:, 3]) == 1):
        raise ValueError("Expected glTF VEC4 tangents with handedness +1 or -1")
    xyz = source[:, :3].astype(np.float32, copy=True)
    lengths = np.linalg.norm(xyz, axis=1)
    if not np.all(np.isfinite(lengths) & (lengths > 0)):
        raise ValueError("Invalid glTF tangent direction")
    xyz /= lengths[:, None]
    xyz[source[:, 3] < 0] *= 0.5
    return xyz


def _pack_mmesh_fast(pos_f32, nrm_f32, uv_f32, tan_f32, idx_u32, mat_idx: int) -> bytes:
    import numpy as np

    vcount = int(pos_f32.shape[0])
    icount = int(idx_u32.shape[0])
    tcount = icount // 3
    mcount = max(1, (tcount + 123) // 124)

    mn = pos_f32.min(axis=0) if vcount > 0 else np.array([-0.5, -0.5, -0.5], dtype=np.float32)
    mx = pos_f32.max(axis=0) if vcount > 0 else np.array([0.5, 0.5, 0.5], dtype=np.float32)
    center = 0.5 * (mn + mx)
    rad = float(np.sqrt(np.sum((pos_f32 - center) ** 2, axis=1)).max()) if vcount > 0 else 0.5

    hdr = struct.pack(
        "<QIIIIII4f3fI",
        mb.MMSH_MAGIC, mb.ASSET_VERSION, 0,
        vcount, icount, mcount, mat_idx,
        float(mn[0]), float(mn[1]), float(mn[2]), max(rad, 0.05),
        float(mx[0]), float(mx[1]), float(mx[2]), 0,
    )
    pos_b = np.ascontiguousarray(pos_f32, dtype="<f4").tobytes()
    pos_pad = b"\x00" * (mb.align_up(len(pos_b), 64) - len(pos_b))

    attr = np.empty((vcount, 8), dtype="<f4")
    attr[:, 0:3] = nrm_f32
    attr[:, 3:5] = uv_f32
    attr[:, 5:8] = tan_f32
    attr_b = attr.tobytes()
    attr_pad = b"\x00" * (mb.align_up(len(attr_b), 64) - len(attr_b))

    idx_b = np.ascontiguousarray(idx_u32, dtype="<u4").tobytes()
    idx_pad = b"\x00" * (mb.align_up(len(idx_b), 64) - len(idx_b))

    ml = np.zeros((mcount, 4), dtype="<u4")
    for k in range(mcount):
        t0 = k * 124
        tc = min(124, max(0, tcount - t0))
        ml[k, 0] = 0
        ml[k, 1] = t0 * 3
        ml[k, 2] = min(64, tc * 3)
        ml[k, 3] = tc
    ml_b = ml.tobytes()
    ml_pad = b"\x00" * (mb.align_up(len(ml_b), 64) - len(ml_b))
    return hdr + pos_b + pos_pad + attr_b + attr_pad + idx_b + idx_pad + ml_b + ml_pad


def bake_bistro_mpak(gltf_path: Path, out_mpak: Path, ktx_bin: Path, max_tex: int = 1024, workers: int = 12) -> Path:
    import numpy as np

    t0 = time.perf_counter()
    base_dir = gltf_path.parent
    gltf = json.loads(gltf_path.read_text(encoding="utf-8"))
    mats_desc = gltf.get("materials", [])
    mb.validate_material_count(len(mats_desc))
    bin_path = base_dir / gltf["buffers"][0]["uri"]
    bin_raw = bin_path.read_bytes()
    bin_mv = memoryview(bin_raw)

    textures = gltf.get("textures", [])
    images = gltf.get("images", [])

    def uri_of(tex_info: dict | None) -> str | None:
        if not tex_info or "index" not in tex_info:
            return None
        tdesc = textures[int(tex_info["index"])]
        sidx = tdesc.get("extensions", {}).get("KHR_texture_basisu", {}).get("source", tdesc.get("source"))
        if sidx is None:
            return None
        return images[int(sidx)].get("uri")

    cache_tex_dir = BISTRO_DIR / f"bc7_{max_tex}"
    cache_tex_dir.mkdir(parents=True, exist_ok=True)

    mat_jobs = []
    materials: list[mb.BakedMaterial] = []
    for mi, mdesc in enumerate(mats_desc):
        pbr = mdesc.get("pbrMetallicRoughness", {})
        has_bc = "baseColorTexture" in pbr
        bc = pbr.get("baseColorFactor", [1.0, 1.0, 1.0, 1.0] if has_bc else [0.78, 0.78, 0.78, 1.0])
        rough = float(pbr.get("roughnessFactor", 0.55))
        metal = float(pbr.get("metallicFactor", 0.0))
        alpha_mode = str(mdesc.get("alphaMode", "OPAQUE")).upper()
        alpha_cutoff = max(0.0, min(1.0, float(mdesc.get("alphaCutoff", 0.5))))
        double_sided = bool(mdesc.get("doubleSided", False))
        spec_tex = mdesc.get("extensions", {}).get("KHR_materials_specular", {}).get("specularTexture") or pbr.get("metallicRoughnessTexture")
        em, em_map = _emission(mdesc, base_dir, uri_of(mdesc.get("emissiveTexture")), ktx_bin, max_tex)
        transmission = mdesc.get("extensions", {}).get("KHR_materials_transmission", {})
        if "transmissionTexture" in transmission:
            raise ValueError(f"Bistro material {mi} requires a transmission map")
        materials.append(
            mb.BakedMaterial(
                albedo=(float(bc[0]), float(bc[1]), float(bc[2])),
                roughness=rough,
                emissive=em,
                emission_ktx2=em_map,
                metallic=metal,
                transmission=float(transmission.get("transmissionFactor", 0.0)),
                alpha_mask=alpha_mode == "MASK",
                alpha_blend=alpha_mode == "BLEND",
                base_alpha=float(bc[3]) if alpha_mode in ("MASK", "BLEND") and len(bc) >= 4 else 1.0,
                double_sided=double_sided,
                alpha_cutoff=alpha_cutoff,
            )
        )
        mat_jobs.append((mi, base_dir, uri_of(pbr.get("baseColorTexture")), uri_of(mdesc.get("normalTexture")), uri_of(spec_tex), rough, metal, max_tex, ktx_bin, cache_tex_dir))

    print(f"Transcoding/baking {len(mat_jobs)} Bistro materials to mipmapped BC7 (max_tex={max_tex}, workers={workers})...", flush=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        for mi, alb_b, nrm_b in ex.map(lambda a: _bake_one_material_textures(*a), mat_jobs):
            materials[mi].albedo_ktx2 = alb_b
            materials[mi].nrm_arm_ktx2 = nrm_b
    t_tex = time.perf_counter()
    print(f"  Textures ready in {t_tex - t0:.1f}s", flush=True)

    # Traverse glTF 2.0 node hierarchy and deduplicate (mesh_idx, prim_idx) into MINST001
    node_instances: list[tuple[int, list[float]]] = []
    gltf_nodes = gltf.get("nodes", [])
    roots = [int(r) for r in gltf["scenes"][int(gltf.get("scene", 0))]["nodes"]]

    def visit(nidx: int, parent_m: list[float]) -> None:
        node = gltf_nodes[nidx]
        wm = mb._mat4_mul(parent_m, mb._mat4_from_node(node))
        if "mesh" in node:
            node_instances.append((int(node["mesh"]), wm))
        for ch in node.get("children", []):
            visit(int(ch), wm)

    for ridx in roots:
        visit(ridx, mb._mat4_ident())

    gltf_meshes = gltf.get("meshes", [])
    unique_map: dict[tuple[int, int], tuple[int, int]] = {}
    mesh_blobs: list[bytes] = []
    instances: list[mb.BakedInstance] = []
    total_verts = 0
    total_tris = 0

    for mi, wm in node_instances:
        for pi, prim in enumerate(gltf_meshes[mi].get("primitives", [])):
            if int(prim.get("mode", 4)) != 4:
                continue
            key = (mi, pi)
            if key in unique_map:
                uid, u_mat = unique_map[key]
                instances.append(mb.BakedInstance(mb._mat4_to_row3x4(wm), uid, u_mat, 1))
                continue
            if len(mesh_blobs) >= mb.MAX_MESH_ASSETS:
                continue
            attrs = prim["attributes"]
            if "POSITION" not in attrs:
                continue
            pos = _read_acc_np(gltf, bin_mv, int(attrs["POSITION"])).astype(np.float32, copy=False)
            nrm = _read_acc_np(gltf, bin_mv, int(attrs["NORMAL"])).astype(np.float32, copy=False) if "NORMAL" in attrs else np.tile(np.array([0.0, 1.0, 0.0], dtype=np.float32), (len(pos), 1))
            uv = _read_acc_np(gltf, bin_mv, int(attrs["TEXCOORD_0"])).astype(np.float32, copy=False) if "TEXCOORD_0" in attrs else np.zeros((len(pos), 2), dtype=np.float32)
            if "TANGENT" in attrs:
                tan = _read_tangents_np(gltf, bin_mv, attrs["TANGENT"])
            else:
                tan = np.tile(np.array([1.0, 0.0, 0.0], dtype=np.float32), (len(pos), 1))
            if "indices" in prim:
                idx = _read_acc_np(gltf, bin_mv, int(prim["indices"])).astype(np.uint32, copy=False)
            else:
                idx = np.arange(len(pos), dtype=np.uint32)
            mat_idx = int(prim.get("material", 0)) + 1
            uid = len(mesh_blobs)
            mesh_blobs.append(_pack_mmesh_fast(pos, nrm, uv, tan, idx, mat_idx))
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
    tex_cnt = 0
    for m_idx, mat in enumerate(materials):
        if mat.emission_ktx2 is not None:
            entries.append((f"tex/{m_idx}_emission.ktx2", mb.MPAK_KIND_MTEX, mat.emission_ktx2))
            tex_cnt += 1
        if mat.albedo_ktx2 is not None:
            entries.append((f"tex/{m_idx}_albedo.ktx2", mb.MPAK_KIND_MTEX, mat.albedo_ktx2))
            tex_cnt += 1
        if mat.nrm_arm_ktx2 is not None:
            entries.append((f"tex/{m_idx}_nrm_arm.ktx2", mb.MPAK_KIND_MTEX, mat.nrm_arm_ktx2))
            tex_cnt += 1

    out_mpak.parent.mkdir(parents=True, exist_ok=True)
    pak_size = mb.write_mpak(entries, out_mpak)
    dt = time.perf_counter() - t0
    print(
        f"PASS BAKE BISTRO | mpak={out_mpak.relative_to(ROOT)} size={pak_size/(1024*1024):.1f}MiB "
        f"meshes={len(mesh_blobs)} insts={len(instances)} mats={len(materials)} tex={tex_cnt} "
        f"verts={total_verts:,} tris={total_tris:,} time={dt:.1f}s",
        flush=True,
    )
    return out_mpak


def main() -> int:
    ap = argparse.ArgumentParser(description="Fetch & bake Amazon Lumberyard Bistro Exterior (CC-BY 4.0)")
    ap.add_argument("--include-interior", action="store_true", help="Also fetch BistroInterior_Wine")
    ap.add_argument("--ktx-only", action="store_true", help="Only fetch Khronos KTX-Software CLI")
    ap.add_argument("--bake", action="store_true", help="Bake bench/.cache/bistro/bistro_exterior.mpak (BC7 KTX2 + MINST001)")
    ap.add_argument("--max-tex", type=int, default=1024, help="Max texture resolution per axis (default 1024)")
    ap.add_argument("--workers", type=int, default=min(12, os.cpu_count() or 4), help="Parallel texture transcode workers")
    ap.add_argument("--out", type=Path, default=BISTRO_DIR / "bistro_exterior.mpak", help="Output .mpak path")
    args = ap.parse_args()

    ktx = ensure_ktx_cli()
    print(f"KTX CLI: {ktx}", flush=True)
    if args.ktx_only:
        return 0
    gltf = ensure_bistro_repo(include_interior=args.include_interior)
    if args.bake:
        bake_bistro_mpak(gltf, args.out, ktx, max_tex=args.max_tex, workers=args.workers)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
