"""Modular offline glTF 2.0 / GLB to MPAK0001 baker package."""

from .constants import *
from .gltf_loader import load_gltf_or_glb, load_gltf_or_glb_instanced
from .gltf_math import (
    _collect_material_texcoords,
    _decode_accessor,
    _decode_joint_keys,
    _gltf_default_material,
    _is_identity_mat4,
    _mat4_cofactor_normals,
    _mat4_from_node,
    _mat4_ident,
    _mat4_mul,
    _mat4_points,
    _mat4_to_row3x4,
    _mat4_vectors,
    _normalize_scene,
    _pack_light,
    _read_gltf_buffers,
    _read_gltf_images,
    require_mesh_slot,
    triangle_primitives,
)
from .mesh_opt import (
    build_meshlets,
    compute_smooth_normals,
    compute_tangents,
    ortho_tangent,
    pack_manifest,
    pack_mat_flags,
    pack_minst,
    pack_mmat,
    pack_mmesh,
    validate_material_count,
    vec_norm,
)
from .mpak_writer import bake_gltf_to_mpak, inspect_mpak, write_mpak
from .selftest import run_baker_self_test
from .showcase import showcase_materials, write_showcase_glb
from .texture_bc import (
    _SRGB_TO_LIN,
    _clamp_u8,
    _decode_image_rgba,
    _decode_png_rgba,
    _encode_png_rgba,
    _lin_to_srgb_u8,
    _nearest_pot,
    _resize_rgba,
    compress_mpak_zstd,
    encode_bc7_mip,
    encode_bc7_mode6_block,
    pack_ktx2,
    pack_mtex,
    synthesize_pbr_mtex_pair,
)
