#!/usr/bin/env python3
"""Offline glTF 2.0 / GLB asset baker producing MPAK0001 archives of 64B-aligned .mmesh & .mmat blobs.

Thin CLI entry point and backwards-compatible facade re-exporting `scripts/baker/`.
"""

from __future__ import annotations

import argparse
import gc
import sys
from pathlib import Path

_HERE = Path(__file__).resolve().parent
for _cand in (_HERE, _HERE.parent / "share" / "malphas" / "scripts"):
    if (_cand / "baker").is_dir() and str(_cand) not in sys.path:
        sys.path.insert(0, str(_cand))

from baker import *  # noqa: E402, F401, F403
from baker import (  # noqa: E402, F401
    _SRGB_TO_LIN,
    _clamp_u8,
    _collect_material_texcoords,
    _decode_accessor,
    _decode_image_rgba,
    _decode_joint_keys,
    _decode_png_rgba,
    _encode_png_rgba,
    _gltf_default_material,
    _is_identity_mat4,
    _lin_to_srgb_u8,
    _mat4_cofactor_normals,
    _mat4_from_node,
    _mat4_ident,
    _mat4_mul,
    _mat4_points,
    _mat4_to_row3x4,
    _mat4_vectors,
    _nearest_pot,
    _normalize_scene,
    _pack_light,
    _read_gltf_buffers,
    _read_gltf_images,
    _resize_rgba,
)


def main() -> int:
    parser = argparse.ArgumentParser(description="Offline glTF 2.0 / GLB baker to MPAK0001 archives.")
    parser.add_argument("--in", dest="in_path", type=Path,
                        help=f"Input .glb or .gltf asset path (max {MAX_GPU_MATERIALS} declared materials)")
    parser.add_argument("--out", dest="out_path", type=Path, help="Output .mpak archive path")
    parser.add_argument("--generate-showcase", action="store_true", help="Generate and bake the Sirius Gallery PBR .glb showcase")
    parser.add_argument("--emit-glb", type=Path, default=Path("build/assets/sirius_gallery.glb"), help="Path for generated showcase .glb")
    parser.add_argument("--normalize-unit", action="store_true",
                        help="Fit scene geometry into [-0.5, 0.5]^3 and adjust light positions and ranges, also with --instanced")
    parser.add_argument(
        "--instanced", action="store_true",
        help=f"Share repeated primitives through instances.minst. Split scenes exceeding {MAX_MESH_ASSETS:,} mesh assets.",
    )
    parser.add_argument("--max-tex-size", type=int, default=256, help="Max power-of-two dimension for decoded glTF PBR textures")
    parser.add_argument("--inspect", type=Path, help="Verify and inspect an existing .mpak archive")
    parser.add_argument("--self-test", action="store_true", help="Run glTF 2.0 node hierarchy + embedded PNG texture roundtrip test")
    args = parser.parse_args()
    # A bake holds millions of vertex tuples and no cycles worth collecting.
    gc.disable()

    if args.self_test:
        return run_baker_self_test()

    if args.inspect:
        return inspect_mpak(args.inspect)

    if args.generate_showcase:
        out_mpak = args.out_path or Path("build/assets/showcase.mpak")
        sanctum_glb = Path(__file__).resolve().parent.parent / "assets" / "malphas_sanctum.glb"
        if sanctum_glb.is_file():
            src_glb = sanctum_glb
        else:
            write_showcase_glb(args.emit_glb)
            src_glb = args.emit_glb
        stats = bake_gltf_to_mpak(src_glb, out_mpak, max_tex_size=args.max_tex_size, showcase=True)
        print(
            f"PASS BAKER | glb={src_glb} -> mpak={out_mpak} "
            f"meshes={stats['meshes']} mats={stats['materials']} tex={stats['textures']} "
            f"verts={stats['vertices']} tris={stats['triangles']} size={stats['bytes']}B"
        )
        return 0

    if not args.in_path or not args.out_path:
        parser.error("Provide --in <file.glb|.gltf> --out <out.mpak>, --generate-showcase, --inspect, or --self-test")

    try:
        stats = bake_gltf_to_mpak(
            args.in_path, args.out_path, normalize_unit=args.normalize_unit,
            max_tex_size=args.max_tex_size, instanced=args.instanced,
        )
    except ValueError as exc:
        parser.error(f"{args.in_path}: {exc}")
    print(
        f"PASS BAKER | in={args.in_path} -> mpak={args.out_path} "
        f"meshes={stats['meshes']} insts={stats['instances']} lights={stats['lights']} mats={stats['materials']} "
        f"tex={stats['textures']} (embedded={stats['embedded_textures']} ktx2={stats['ktx2_passthrough']}) "
        f"verts={stats['vertices']} tris={stats['triangles']} size={stats['bytes']}B"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
