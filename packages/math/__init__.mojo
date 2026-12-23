"""Standalone Malphas SIMD Math & Transform Library (`malphas_math`).

Quick-start:
    from math import Vec3f, Quat, Mat3x4, TileF32
    var q = Quat.from_yaw(0.5)
    var m = q.to_mat3x4(Vec3f(1.0, 2.0, 3.0))
    var p = m.transform_point(Vec3f(0.0, 1.0, 0.0))
"""

from .vec import (
    FOUR_PI,
    HALF_PI,
    INV_FOUR_PI,
    PI,
    QUARTER_PI,
    TILE_WIDTH,
    FloatingOriginPos,
    TileF32,
    Vec2f,
    Vec3Lanes,
    Vec3Tile,
    Vec3f,
    Vec4f,
    clamp_f32,
    clarberg_oct_decode,
    clarberg_oct_encode,
    lerp_f32,
    pack_rgb9e5,
    remap_f32,
    saturate_f32,
    smoothstep_f32,
)
from .mat4 import Mat4f, verify_mat4_layout
from .xform import (
    AabbTile,
    FrustumSIMD,
    Mat3x4,
    Mat3x4Tile,
    Quat,
    QuatTile,
    TileBool,
    TileI32,
    TileU32,
    aabb_overlap_tile,
    aabb_sphere_overlap_tile,
    aabb_transform_tile,
    frustum_test_aabb_tile,
    mat3x4_mul_tile,
    quat_from_yaw_tile,
    quat_mul_tile,
    quat_nlerp_tile,
    quat_normalize_tile,
    quat_rotate_vec3_tile,
    quat_to_mat3x4_tile,
    sincos_tile_fast,
    verify_xform_layouts,
)
