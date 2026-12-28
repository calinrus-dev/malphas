"""Contact geometry shared by narrowphase, solver and queries."""

from std.sys import size_of
from math.vec import Vec3f

comptime MAX_PATCH_POINTS: Int = 4

comptime PatchF32 = SIMD[DType.float32, MAX_PATCH_POINTS]
comptime PatchU32 = SIMD[DType.uint32, MAX_PATCH_POINTS]


@fieldwise_init
struct ContactSet(TrivialRegisterPassable):
    """Up to four contact points of one shape pair, in world axes relative to the center of body A.

    `normal` points from A to B. `sep` is the signed distance between the two surfaces along
    `normal` (negative when they overlap), and each point lies halfway between them. `radius_a`
    and `radius_b` are the round margins around the shape cores: that part of an anchor does not
    turn with its body. `id` names the features that made the point, so a contact keeps its
    impulse from one step to the next. `grazes` tells that faces with a sliver in common were left out.
    """

    var normal: Vec3f
    var radius_a: Float32
    var radius_b: Float32
    var count: Int
    var grazes: Bool
    var x: PatchF32
    var y: PatchF32
    var z: PatchF32
    var sep: PatchF32
    var id: PatchU32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(
            Vec3f(0.0, 1.0, 0.0), 0.0, 0.0, 0, False,
            PatchF32(0.0), PatchF32(0.0), PatchF32(0.0), PatchF32(0.0), PatchU32(0),
        )

    @always_inline
    def push(mut self, p: Vec3f, sep: Float32, id: UInt32):
        """Appends a point. The caller keeps `count` below MAX_PATCH_POINTS."""
        var k = self.count
        self.x[k] = p.x
        self.y[k] = p.y
        self.z[k] = p.z
        self.sep[k] = sep
        self.id[k] = id
        self.count = k + 1

    @always_inline
    def point(self, k: Int) -> Vec3f:
        return Vec3f(self.x[k], self.y[k], self.z[k])

    @always_inline
    def flip(mut self, offset: Vec3f):
        """Exchanges A and B. `offset` is the center of the old A seen from the new one."""
        self.normal = -self.normal
        var r = self.radius_a
        self.radius_a = self.radius_b
        self.radius_b = r
        self.x += offset.x
        self.y += offset.y
        self.z += offset.z


comptime PATCH_TOUCHING: UInt32 = 1 << 0  # Carried an impulse or overlapped in its last step


@fieldwise_init
struct ContactPatch(TrivialRegisterPassable):
    """192-byte contact of one pair, kept between steps so impulses start from their last value.

    `x, y, z` are relative to the center of body A at the start of the step, in world axes. `jn`,
    `jt` and `ju` are the impulses of the last substep along the normal and the two tangents of
    `tangent_basis(normal)`. The generations tell a reused body slot from the body that made the
    contact. `apart` leads from the center of A to that of B, now or in an earlier step (see `carry_impulses`).
    """

    var body_a: UInt32
    var body_b: UInt32
    var count: UInt32
    var flags: UInt32
    var normal: Vec3f
    var slot: UInt32  # Tile * 8 + lane of this patch in the current step
    var gen_a: UInt32
    var gen_b: UInt32
    var radius_a: Float32
    var radius_b: Float32
    var id: PatchU32
    var x: PatchF32
    var y: PatchF32
    var z: PatchF32
    var sep: PatchF32
    var jn: PatchF32
    var jt: PatchF32
    var ju: PatchF32
    var apart: Vec3f
    var spare: UInt32

    @always_inline
    def point(self, k: Int) -> Vec3f:
        return Vec3f(self.x[k], self.y[k], self.z[k])


comptime PatchPtr = Pointer[ContactPatch, MutUntrackedOrigin]


@always_inline
def tangent_basis(n: Vec3f) -> Tuple[Vec3f, Vec3f]:
    """Branchless right-handed frame (t, u, n) of Duff et al. 2017, continuous except at n.z = 0."""
    var s = Float32(1.0) if n.z >= Float32(0.0) else Float32(-1.0)
    var a = Float32(-1.0) / (s + n.z)
    var b = n.x * n.y * a
    return (
        Vec3f(Float32(1.0) + s * n.x * n.x * a, s * b, -s * n.x),
        Vec3f(b, s + n.y * n.y * a, -n.y),
    )


def verify_contact_layouts():
    comptime assert size_of[ContactPatch]() == 192, "ContactPatch must be 192 bytes"
