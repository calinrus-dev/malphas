# `malphas_math` (`packages/math`)

Standalone freestanding Mojo 1.3.0 SIMD math, transform, and GPU packing library. Layer 0 package with zero internal or external dependencies.

## Quick Start

```mojo
from math import Mat3x4, Quat, TileF32, Vec3f

var q = Quat.from_yaw(0.5)
var m = q.to_mat3x4(Vec3f(1.0, 2.0, 3.0))
var p = m.transform_point(Vec3f(0.0, 1.0, 0.0))
```

## Main Exports

- Vectors and scalar helpers (`packages/math/vec.mojo`): `Vec2f`, `Vec3f`, `Vec4f`, `FloatingOriginPos`, `TILE_WIDTH` (`8`), `TileF32`, `Vec3Lanes`, `Vec3Tile`, `clamp_f32`, `lerp_f32`, `remap_f32`, `saturate_f32`, `smoothstep_f32`, `clarberg_oct_encode`, `clarberg_oct_decode`, `pack_rgb9e5`.
- Matrices and transforms (`packages/math/mat4.mojo`, `packages/math/xform.mojo`): `Mat4f`, `Mat3x4`, `Quat`, `FrustumSIMD`, `TileBool`, `TileI32`, `TileU32`, `AabbTile`, `Mat3x4Tile`, `QuatTile`.
- SIMD tile kernels: `aabb_overlap_tile`, `aabb_sphere_overlap_tile`, `aabb_transform_tile`, `frustum_test_aabb_tile`, `mat3x4_mul_tile`, `quat_from_yaw_tile`, `quat_mul_tile`, `quat_nlerp_tile`, `quat_normalize_tile`, `quat_rotate_vec3_tile`, `quat_to_mat3x4_tile`, `sincos_tile_fast`.

## Test and Build

```bash
pixi run test-standalone
pixi run build-packages
```

## Limits

- Uses 32-bit floats (`Float32`) for simulation math and `FloatingOriginPos` for large-world coordinates.
- No OS I/O, Python interop, or dynamic allocations.
