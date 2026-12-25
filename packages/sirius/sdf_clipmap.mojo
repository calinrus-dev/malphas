"""Standalone Tier 0 Global 128^3 3-Cascade SDF Clipmap layout & sphere-tracer for malphas_sirius.

Binary-identical to `shaders/sdf_clipmap.slang` (`SdfClipmapHeader64`, `128^3 x 3` int8 SNORM
distances, then the uint16 slot of the closest instance = 18.0 MiB total VRAM). Provides hardware-independent Tier 0 ray/cone tracing for non-RT
and mobile TBDR GPUs when `SPEC_HW_RAY_QUERY == 0`.
"""

from std.math import sqrt
from std.sys import size_of
from math.vec import Vec3f

comptime SDF_CLIPMAP_DIM: Int = 128
comptime SDF_CLIPMAP_CASCADES: Int = 3
comptime SDF_CLIPMAP_VOXELS_PER_CASCADE: Int = 128 * 128 * 128  # 2,097,152
comptime SDF_CLIPMAP_TOTAL_VOXELS: Int = SDF_CLIPMAP_VOXELS_PER_CASCADE * SDF_CLIPMAP_CASCADES  # 6,291,456
comptime SDF_CLIPMAP_TOTAL_BYTES: Int = 64 + 3 * SDF_CLIPMAP_TOTAL_VOXELS  # ~18.0 MiB (1B SNORM + 2B slot)
comptime SDF_BASE_VOXEL_M: Float32 = Float32(0.125)  # C0: 16m, C1: 32m, C2: 64m
comptime SDF_RANGE_VOXELS: Float32 = Float32(8.0)    # SNORM [-1,+1] spans [-8*vsize, +8*vsize]


@fieldwise_init
struct SdfClipmapHeader(TrivialRegisterPassable):
    """64-byte GPU BDA header preceding the 3x 128^3 int8 SNORM SDF cascades."""

    var origin_x: Float32
    var origin_y: Float32
    var origin_z: Float32
    var base_voxel_size: Float32
    var dim: UInt32
    var cascade_count: UInt32
    var range_voxels: Float32
    var frame_index: UInt32
    var dirty_slice_idx: UInt32
    var active_instances: UInt32
    var flags: UInt32
    var reserved0: UInt32
    var reserved1: UInt64
    var reserved2: UInt64

    @staticmethod
    @always_inline
    def default_at(origin: Vec3f, base_voxel_size: Float32 = SDF_BASE_VOXEL_M) -> Self:
        return Self(
            origin.x, origin.y, origin.z, base_voxel_size,
            UInt32(SDF_CLIPMAP_DIM), UInt32(SDF_CLIPMAP_CASCADES),
            SDF_RANGE_VOXELS, UInt32(0), UInt32(0), UInt32(0), UInt32(1), UInt32(0),
            UInt64(0), UInt64(0),
        )


@always_inline
def sdf_quantize_snorm8(dist_m: Float32, max_dist_m: Float32) -> Int8:
    """Encodes signed world distance into [-127, 127] SNORM8."""
    var n = dist_m / max(max_dist_m, Float32(1e-5))
    var c = min(max(n, Float32(-1.0)), Float32(1.0))
    var q = Int(c * Float32(127.0) + (Float32(0.5) if c >= Float32(0.0) else Float32(-0.5)))
    if q < -127:
        q = -127
    elif q > 127:
        q = 127
    return Int8(q)


@always_inline
def sdf_dequantize_snorm8(v: Int8, max_dist_m: Float32) -> Float32:
    return (Float32(Int(v)) * Float32(1.0 / 127.0)) * max_dist_m


@always_inline
def sdf_select_cascade(pos: Vec3f, hdr: SdfClipmapHeader) -> Int:
    """Selects finest clipmap cascade (0..2) whose interior bounds contain `pos`."""
    var dx = abs(pos.x - hdr.origin_x)
    var dy = abs(pos.y - hdr.origin_y)
    var dz = abs(pos.z - hdr.origin_z)
    var m = max(dx, max(dy, dz))
    var half_c0 = hdr.base_voxel_size * Float32(Int(hdr.dim) // 2 - 2)
    if m < half_c0:
        return 0
    if m < half_c0 * Float32(2.0):
        return 1
    if m < half_c0 * Float32(4.0):
        return 2
    return -1


@always_inline
def sdf_voxel_slot(hdr: SdfClipmapHeader, cascade: Int, x: Int, y: Int, z: Int) -> Int:
    """Byte offset of the voxel at (x, y, z) in the window. Slots wrap, so a voxel keeps its slot when the origin moves."""
    var dim = Int(hdr.dim)
    var vsize = hdr.base_voxel_size * Float32(1 << cascade)
    var wx = (x + Int(round(hdr.origin_x / vsize))) % dim
    var wy = (y + Int(round(hdr.origin_y / vsize))) % dim
    var wz = (z + Int(round(hdr.origin_z / vsize))) % dim
    return ((cascade * dim + wz) * dim + wy) * dim + wx


@always_inline
def sdf_box_signed_distance(p: Vec3f, center: Vec3f, half_ext: Vec3f) -> Float32:
    """Exact analytic box signed distance matching `shaders/sdf_clipmap.slang`."""
    var qx = abs(p.x - center.x) - half_ext.x
    var qy = abs(p.y - center.y) - half_ext.y
    var qz = abs(p.z - center.z) - half_ext.z
    var ox = max(qx, Float32(0.0))
    var oy = max(qy, Float32(0.0))
    var oz = max(qz, Float32(0.0))
    var out_d = sqrt(ox * ox + oy * oy + oz * oz)
    var in_d = min(max(qx, max(qy, qz)), Float32(0.0))
    return out_d + in_d


@always_inline
def sdf_sphere_signed_distance(p: Vec3f, center: Vec3f, radius: Float32) -> Float32:
    var dx = p.x - center.x
    var dy = p.y - center.y
    var dz = p.z - center.z
    return sqrt(dx * dx + dy * dy + dz * dz) - radius


def sdf_clipmap_sample_cascade(
    voxels: Span[Int8, _],
    hdr: SdfClipmapHeader,
    cascade: Int,
    pos: Vec3f,
) -> Float32:
    """Trilinearly samples a single cascade of the 128^3 SNORM8 SDF clipmap."""
    var vox = voxels.unsafe_ptr()
    comptime F4 = SIMD[DType.float32, 4]
    comptime I4 = SIMD[DType.int32, 4]
    var dim = Int32(hdr.dim)
    var vsize = hdr.base_voxel_size * Float32(1 << cascade)
    var max_d = vsize * hdr.range_voxels
    var origin = F4(hdr.origin_x, hdr.origin_y, hdr.origin_z, 0.0)
    var g = (F4(pos.x, pos.y, pos.z, 0.0) - origin) / vsize + Float32(dim) * Float32(0.5) - Float32(0.5)
    var lo = g.clamp(0.0, Float32(dim - 2)).cast[DType.int32]()
    var f = (g - lo.cast[DType.float32]()).clamp(0.0, 1.0)

    # Slots as in sdf_voxel_slot, wrapped once per axis for the eight corners.
    var w0 = lo + round(origin / vsize).cast[DType.int32]()
    w0 = I4(w0[0] % dim, w0[1] % dim, w0[2] % dim, 0)
    var w1 = (w0 + 1).eq(dim).select(I4(0), w0 + 1)
    var stride = Int(dim)
    var z0 = (cascade * stride + Int(w0[2])) * stride
    var z1 = (cascade * stride + Int(w1[2])) * stride
    var y0 = Int(w0[1])
    var y1 = Int(w1[1])
    var rows = SIMD[DType.int, 4]((z0 + y0) * stride, (z0 + y1) * stride, (z1 + y0) * stride, (z1 + y1) * stride)
    var near = SIMD[DType.int8, 4](0)
    var far = SIMD[DType.int8, 4](0)
    comptime for k in range(4):
        near[k] = vox[unsafe_offset=Int(rows[k]) + Int(w0[0])]
        far[k] = vox[unsafe_offset=Int(rows[k]) + Int(w1[0])]
    var dn = near.cast[DType.float32]() * Float32(1.0 / 127.0) * max_d
    var df = far.cast[DType.float32]() * Float32(1.0 / 127.0) * max_d
    var cx = dn + f[0] * (df - dn)
    var c0 = cx[0] + f[1] * (cx[1] - cx[0])
    var c1 = cx[2] + f[1] * (cx[3] - cx[2])
    return c0 + f[2] * (c1 - c0)


def sdf_clipmap_sphere_trace(
    voxels: Span[Int8, _],
    hdr: SdfClipmapHeader,
    ro: Vec3f,
    rd: Vec3f,
    t_min: Float32,
    t_max: Float32,
    mut out_t: Float32,
    max_steps: Int = 48,
) -> Bool:
    """Tier 0 multi-cascade sphere-tracing through the 3-cascade Global SDF Clipmap."""
    var t = t_min
    for _ in range(max_steps):
        if t >= t_max:
            break
        var p = Vec3f(ro.x + rd.x * t, ro.y + rd.y * t, ro.z + rd.z * t)
        var cas = sdf_select_cascade(p, hdr)
        if cas < 0:
            break
        var d = sdf_clipmap_sample_cascade(voxels, hdr, cas, p)
        var eps = hdr.base_voxel_size * Float32(1 << cas) * Float32(0.18)
        if d <= eps:
            out_t = t
            return True
        t += max(d, eps)
    out_t = t_max
    return False


def verify_sdf_clipmap_layouts():
    comptime assert size_of[SdfClipmapHeader]() == 64, "SdfClipmapHeader must be 64 bytes"
    comptime assert SDF_CLIPMAP_DIM == 128 and SDF_CLIPMAP_CASCADES == 3, "Global SDF Clipmap must be 128^3 x 3"
