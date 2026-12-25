"""Freestanding 64-byte column-major Mat4f (Vulkan 0..1 RH clip-space projections & affine inverse)."""

from std.math import sqrt, tan
from std.sys import size_of
from .vec import Vec3f, Vec4f
from .xform import F32x4, Mat3x4, Quat


@always_inline
def _extent(lo: Float32, hi: Float32) -> Float32:
    """Signed length of a projection range. An empty range gives 1e-5."""
    return hi - lo if hi != lo else Float32(1e-5)


@fieldwise_init
struct Mat4f(TrivialRegisterPassable):
    """64-byte column-major 4x4 matrix (c0..c3 columns, matching Vulkan/Slang/GLSL layout)."""
    var c0: Vec4f
    var c1: Vec4f
    var c2: Vec4f
    var c3: Vec4f

    @staticmethod
    @always_inline
    def identity() -> Self:
        return Self(
            Vec4f(1.0, 0.0, 0.0, 0.0),
            Vec4f(0.0, 1.0, 0.0, 0.0),
            Vec4f(0.0, 0.0, 1.0, 0.0),
            Vec4f(0.0, 0.0, 0.0, 1.0),
        )

    @staticmethod
    @always_inline
    def from_mat3x4(m: Mat3x4) -> Self:
        return Self(
            Vec4f(m.c0x, m.c0y, m.c0z, 0.0),
            Vec4f(m.c1x, m.c1y, m.c1z, 0.0),
            Vec4f(m.c2x, m.c2y, m.c2z, 0.0),
            Vec4f(m.c3x, m.c3y, m.c3z, 1.0),
        )

    @staticmethod
    @always_inline
    def from_trs(pos: Vec3f, rot: Quat, scale: Vec3f = Vec3f(1.0, 1.0, 1.0)) -> Self:
        return Self.from_mat3x4(rot.to_mat3x4(pos, scale))

    @always_inline
    def transform_vec4(self, v: Vec4f) -> Vec4f:
        return Vec4f(
            self.c0.x * v.x + self.c1.x * v.y + self.c2.x * v.z + self.c3.x * v.w,
            self.c0.y * v.x + self.c1.y * v.y + self.c2.y * v.z + self.c3.y * v.w,
            self.c0.z * v.x + self.c1.z * v.y + self.c2.z * v.z + self.c3.z * v.w,
            self.c0.w * v.x + self.c1.w * v.y + self.c2.w * v.z + self.c3.w * v.w,
        )

    @always_inline
    def transform_point(self, p: Vec3f) -> Vec3f:
        var r = F32x4(self.c3.x, self.c3.y, self.c3.z, self.c3.w)
        r = F32x4(self.c2.x, self.c2.y, self.c2.z, self.c2.w).fma(p.z, r)
        r = F32x4(self.c1.x, self.c1.y, self.c1.z, self.c1.w).fma(p.y, r)
        r = F32x4(self.c0.x, self.c0.y, self.c0.z, self.c0.w).fma(p.x, r)
        # w == 1 is an affine point and w == 0 a point at infinity.
        if r[3] != Float32(0.0) and r[3] != Float32(1.0):
            r *= Float32(1.0) / r[3]
        return Vec3f(r[0], r[1], r[2])

    @always_inline
    def transform_dir(self, d: Vec3f) -> Vec3f:
        return Vec3f(
            self.c0.x * d.x + self.c1.x * d.y + self.c2.x * d.z,
            self.c0.y * d.x + self.c1.y * d.y + self.c2.y * d.z,
            self.c0.z * d.x + self.c1.z * d.y + self.c2.z * d.z,
        )

    @always_inline
    def mul(self, b: Self) -> Self:
        return Self(
            self.transform_vec4(b.c0),
            self.transform_vec4(b.c1),
            self.transform_vec4(b.c2),
            self.transform_vec4(b.c3),
        )

    @staticmethod
    @always_inline
    def look_at(eye: Vec3f, target: Vec3f, up: Vec3f = Vec3f(0.0, 1.0, 0.0)) -> Self:
        """
        Right-handed view matrix looking down -Z. When up is parallel to the view,
        the right axis is +X, or +Z if the view is close to X, made orthogonal to it.
        """
        var f = (target - eye).normalized()
        # The cross product in Float64 keeps the right axis exact when up is nearly parallel.
        var fx = Float64(f.x); var fy = Float64(f.y); var fz = Float64(f.z)
        var dx = Float64(target.x) - Float64(eye.x)
        var dy = Float64(target.y) - Float64(eye.y)
        var dz = Float64(target.z) - Float64(eye.z)
        var len = sqrt(dx * dx + dy * dy + dz * dz)
        if len > 0.0:
            fx = dx / len; fy = dy / len; fz = dz / len
        var ux = Float64(up.x); var uy = Float64(up.y); var uz = Float64(up.z)
        var sx = fy * uz - fz * uy
        var sy = fz * ux - fx * uz
        var sz = fx * uy - fy * ux
        var s2 = sx * sx + sy * sy + sz * sz
        if not (s2 > 1e-24 * (ux * ux + uy * uy + uz * uz)):
            if abs(fx) < 0.9:
                sx = 1.0 - fx * fx; sy = -fx * fy; sz = -fx * fz
            else:
                sx = -fz * fx; sy = -fz * fy; sz = 1.0 - fz * fz
            s2 = sx * sx + sy * sy + sz * sz
        var inv = 1.0 / sqrt(s2)
        var s = Vec3f(Float32(sx * inv), Float32(sy * inv), Float32(sz * inv))
        var u = Vec3f(
            Float32((sy * fz - sz * fy) * inv),
            Float32((sz * fx - sx * fz) * inv),
            Float32((sx * fy - sy * fx) * inv),
        )
        return Self(
            Vec4f(s.x, u.x, -f.x, 0.0),
            Vec4f(s.y, u.y, -f.y, 0.0),
            Vec4f(s.z, u.z, -f.z, 0.0),
            Vec4f(-s.dot(eye), -u.dot(eye), f.dot(eye), 1.0),
        )

    @staticmethod
    @always_inline
    def perspective_vk(fov_y_rad: Float32, aspect: Float32, z_near: Float32, z_far: Float32) -> Self:
        """Right-handed Vulkan clip-space perspective (Y flipped, Z in [0, 1])."""
        var f = Float32(1.0) / tan(fov_y_rad * Float32(0.5))
        var inv_range = Float32(1.0) / _extent(z_near, z_far)
        return Self(
            Vec4f(f / max(aspect, Float32(1e-4)), 0.0, 0.0, 0.0),
            Vec4f(0.0, -f, 0.0, 0.0),
            Vec4f(0.0, 0.0, -z_far * inv_range, -1.0),
            Vec4f(0.0, 0.0, -(z_far * z_near) * inv_range, 0.0),
        )

    @staticmethod
    @always_inline
    def orthographic_vk(
        left: Float32, right: Float32, bottom: Float32, top: Float32, z_near: Float32, z_far: Float32
    ) -> Self:
        """Right-handed Vulkan clip-space orthographic (Y flipped, Z in [0, 1])."""
        var rl = Float32(1.0) / _extent(left, right)
        var tb = Float32(1.0) / _extent(bottom, top)
        var inv_fn = Float32(1.0) / _extent(z_near, z_far)
        return Self(
            Vec4f(Float32(2.0) * rl, 0.0, 0.0, 0.0),
            Vec4f(0.0, -Float32(2.0) * tb, 0.0, 0.0),
            Vec4f(0.0, 0.0, -inv_fn, 0.0),
            Vec4f(-(right + left) * rl, (top + bottom) * tb, -z_near * inv_fn, 1.0),
        )

    @always_inline
    def inverse_affine(self) -> Self:
        """Inverse of an affine matrix (upper-left 3x3 + translation). See Mat3x4.inverse_affine."""
        var m = Mat3x4(
            self.c0.x, self.c0.y, self.c0.z,
            self.c1.x, self.c1.y, self.c1.z,
            self.c2.x, self.c2.y, self.c2.z,
            self.c3.x, self.c3.y, self.c3.z,
        )
        return Self.from_mat3x4(m.inverse_affine())


def verify_mat4_layout():
    comptime assert size_of[Mat4f]() == 64
