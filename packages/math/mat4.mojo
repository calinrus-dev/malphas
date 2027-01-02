"""Freestanding 64-byte column-major Mat4f and its right-handed view matrix."""

from std.math import sqrt
from std.sys import size_of
from .vec import Vec3f, Vec4f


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

    @always_inline
    def transform_vec4(self, v: Vec4f) -> Vec4f:
        return Vec4f(
            self.c0.x * v.x + self.c1.x * v.y + self.c2.x * v.z + self.c3.x * v.w,
            self.c0.y * v.x + self.c1.y * v.y + self.c2.y * v.z + self.c3.y * v.w,
            self.c0.z * v.x + self.c1.z * v.y + self.c2.z * v.z + self.c3.z * v.w,
            self.c0.w * v.x + self.c1.w * v.y + self.c2.w * v.z + self.c3.w * v.w,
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


def verify_mat4_layout():
    comptime assert size_of[Mat4f]() == 64
