"""Core freestanding types for `malphas_animation` (depends only on `math`)."""
from std.memory import OpaquePointer

from std.math import atan2, cos, sin
from std.sys import size_of
from math.vec import Vec3f
from math.xform import Mat3x4, Quat

comptime MAX_ANIM_BONES: Int = 128

comptime AnimAllocFn = def (UInt64, UInt32) thin abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]
comptime AnimFreeFn = def (OpaquePointer[MutUntrackedOrigin], UInt64) thin abi("C") -> None


@always_inline
def quat_log(q: Quat) -> Vec3f:
    """Rotation vector (axis times angle) of unit `q`, on the shortest arc."""
    var s: Float32 = -1.0 if q.w < 0.0 else 1.0
    var v = Vec3f(q.x * s, q.y * s, q.z * s)
    var n = v.length()
    if n < Float32(1e-8):
        return v * Float32(2.0)
    return v * (Float32(2.0) * atan2(n, q.w * s) / n)


@always_inline
def quat_exp(r: Vec3f) -> Quat:
    """Unit quaternion of the rotation vector `r`."""
    var angle = r.length()
    if angle < Float32(1e-8):
        return Quat(r.x * 0.5, r.y * 0.5, r.z * 0.5, 1.0).normalized()
    var k = sin(angle * Float32(0.5)) / angle
    return Quat(r.x * k, r.y * k, r.z * k, cos(angle * Float32(0.5)))


@fieldwise_init
struct BoneTransform(Copyable, Movable, TrivialRegisterPassable):
    """40-byte scalar bone local TRS transform (pos + unit quat + scale)."""
    var pos: Vec3f
    var rot: Quat
    var scale: Vec3f

    @staticmethod
    @always_inline
    def identity() -> Self:
        return Self(Vec3f(0.0, 0.0, 0.0), Quat.identity(), Vec3f(1.0, 1.0, 1.0))

    @always_inline
    def to_mat3x4(self) -> Mat3x4:
        return self.rot.to_mat3x4(self.pos, self.scale)

    @always_inline
    def lerp(self, other: Self, t: Float32) -> Self:
        var a = min(max(t, Float32(0.0)), Float32(1.0))
        return Self(
            self.pos.lerp(other.pos, a),
            self.rot.nlerp(other.rot, a),
            self.scale.lerp(other.scale, a),
        )

    @always_inline
    def mul(self, child: Self) -> Self:
        var scaled_p = Vec3f(
            child.pos.x * self.scale.x,
            child.pos.y * self.scale.y,
            child.pos.z * self.scale.z,
        )
        return Self(
            self.pos + self.rot.rotate_vec3(scaled_p),
            self.rot.mul(child.rot).normalized(),
            Vec3f(
                self.scale.x * child.scale.x,
                self.scale.y * child.scale.y,
                self.scale.z * child.scale.z,
            ),
        )


@fieldwise_init
struct RootMotionDelta(Copyable, Movable, TrivialRegisterPassable):
    """Root bone motion over an interval, in the root's frame at its start (see `anim_extract_root_motion`)."""
    var delta_pos: Vec3f
    var delta_rot: Quat
    var valid: Bool

    @staticmethod
    @always_inline
    def zero() -> Self:
        return Self(Vec3f(0.0, 0.0, 0.0), Quat.identity(), False)


struct PoseBuffer(Copyable, Movable):
    """Zero-heap fixed-capacity local bone pose buffer (up to 128 bones)."""
    var bones: Array[BoneTransform, MAX_ANIM_BONES]
    var bone_count: Int

    def __init__(out self, bone_count: Int = 0):
        self.bones = Array[BoneTransform, MAX_ANIM_BONES](fill=BoneTransform.identity())
        self.bone_count = min(max(bone_count, 0), MAX_ANIM_BONES)

    def reset_identity(mut self, bone_count: Int):
        self.bone_count = min(max(bone_count, 0), MAX_ANIM_BONES)
        for i in range(self.bone_count):
            self.bones.unsafe_ptr()[unsafe_offset=i] = BoneTransform.identity()

    @always_inline
    def get_bone(self, idx: Int) -> BoneTransform:
        if idx < 0 or idx >= self.bone_count:
            return BoneTransform.identity()
        return self.bones.unsafe_ptr()[unsafe_offset=idx]

    @always_inline
    def set_bone(mut self, idx: Int, xf: BoneTransform):
        if idx >= 0 and idx < self.bone_count:
            self.bones.unsafe_ptr()[unsafe_offset=idx] = xf

    @always_inline
    def bones_span(self) -> Span[BoneTransform, origin_of(self.bones)]:
        return Span(unsafe_ptr=self.bones.unsafe_ptr(), length=self.bone_count)


struct BoneMask(Copyable, Movable):
    """Per-bone [0, 1] blend weight mask for partial-body layered animation."""
    var weights: Array[Float32, MAX_ANIM_BONES]
    var bone_count: Int

    def __init__(out self, bone_count: Int = MAX_ANIM_BONES, fill_weight: Float32 = 1.0):
        var w = min(max(fill_weight, Float32(0.0)), Float32(1.0))
        self.weights = Array[Float32, MAX_ANIM_BONES](fill=w)
        self.bone_count = min(max(bone_count, 0), MAX_ANIM_BONES)

    @always_inline
    def set_weight(mut self, bone_idx: Int, weight: Float32):
        if bone_idx >= 0 and bone_idx < MAX_ANIM_BONES:
            self.weights.unsafe_ptr()[unsafe_offset=bone_idx] = min(max(weight, Float32(0.0)), Float32(1.0))

    @always_inline
    def get_weight(self, bone_idx: Int) -> Float32:
        if bone_idx < 0 or bone_idx >= MAX_ANIM_BONES:
            return Float32(0.0)
        return self.weights.unsafe_ptr()[unsafe_offset=bone_idx]

    @always_inline
    def weights_span(self) -> Span[Float32, origin_of(self.weights)]:
        return Span(unsafe_ptr=self.weights.unsafe_ptr(), length=self.bone_count)


def verify_anim_core_layouts():
    comptime assert size_of[BoneTransform]() == 40
    comptime assert size_of[Mat3x4]() == 48
