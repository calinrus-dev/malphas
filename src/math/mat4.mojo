"""Freestanding 64-byte column-major Mat4f (Vulkan 0..1 RH clip-space projections & affine inverse)."""

from std.math import tan
from std.sys import size_of
from .vec import Vec3f, Vec4f
from .xform import Mat3x4, Quat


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
        var r = self.transform_vec4(Vec4f(p.x, p.y, p.z, 1.0))
        if abs(r.w) > Float32(1e-6) and abs(r.w - Float32(1.0)) > Float32(1e-6):
            var inv_w = Float32(1.0) / r.w
            return Vec3f(r.x * inv_w, r.y * inv_w, r.z * inv_w)
        return r.xyz()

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
        """Right-handed view matrix looking down -Z."""
        var f = (target - eye).normalized()
        var s = f.cross(up).normalized()
        var u = s.cross(f)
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
        var inv_range = Float32(1.0) / max(z_far - z_near, Float32(1e-5))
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
        var rl = Float32(1.0) / max(right - left, Float32(1e-5))
        var tb = Float32(1.0) / max(top - bottom, Float32(1e-5))
        var inv_fn = Float32(1.0) / max(z_far - z_near, Float32(1e-5))
        return Self(
            Vec4f(Float32(2.0) * rl, 0.0, 0.0, 0.0),
            Vec4f(0.0, -Float32(2.0) * tb, 0.0, 0.0),
            Vec4f(0.0, 0.0, -inv_fn, 0.0),
            Vec4f(-(right + left) * rl, (top + bottom) * tb, -z_near * inv_fn, 1.0),
        )

    @always_inline
    def inverse_affine(self) -> Self:
        """Exact inverse for affine 3D TRS matrices (upper-left 3x3 + translation)."""
        var a = self.c0.xyz()
        var b = self.c1.xyz()
        var c = self.c2.xyz()
        var r0 = b.cross(c)
        var r1 = c.cross(a)
        var r2 = a.cross(b)
        var det = a.dot(r0)
        if abs(det) <= Float32(1e-12):
            return Self.identity()
        var inv_det = Float32(1.0) / det
        var ic0 = Vec3f(r0.x * inv_det, r1.x * inv_det, r2.x * inv_det)
        var ic1 = Vec3f(r0.y * inv_det, r1.y * inv_det, r2.y * inv_det)
        var ic2 = Vec3f(r0.z * inv_det, r1.z * inv_det, r2.z * inv_det)
        var t = self.c3.xyz()
        var it = Vec3f(
            -(ic0.x * t.x + ic1.x * t.y + ic2.x * t.z),
            -(ic0.y * t.x + ic1.y * t.y + ic2.y * t.z),
            -(ic0.z * t.x + ic1.z * t.y + ic2.z * t.z),
        )
        return Self(
            Vec4f(ic0.x, ic0.y, ic0.z, 0.0),
            Vec4f(ic1.x, ic1.y, ic1.z, 0.0),
            Vec4f(ic2.x, ic2.y, ic2.z, 0.0),
            Vec4f(it.x, it.y, it.z, 1.0),
        )


def verify_mat4_layout():
    comptime assert size_of[Mat4f]() == 64
