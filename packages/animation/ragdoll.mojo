"""Ragdoll pose blending: world-space rigid-body transforms to parent-relative bone transforms."""

from std.math import isfinite
from math.vec import Vec3f
from math.xform import Quat
from .skeleton import SkeletonAsset
from .types import MAX_ANIM_BONES, BoneMask, BoneTransform, PoseBuffer


struct RagdollBoneMap(Copyable, Movable):
    """Fixed-capacity map from bones to rigid bodies, with the bone frame in the frame of its body."""
    var bodies: Array[Int32, MAX_ANIM_BONES]
    var offset_pos: Array[Vec3f, MAX_ANIM_BONES]
    var offset_rot: Array[Quat, MAX_ANIM_BONES]

    def __init__(out self):
        self.bodies = Array[Int32, MAX_ANIM_BONES](fill=-1)
        self.offset_pos = Array[Vec3f, MAX_ANIM_BONES](fill=Vec3f(0.0, 0.0, 0.0))
        self.offset_rot = Array[Quat, MAX_ANIM_BONES](fill=Quat.identity())

    def bind(
        mut self,
        bone: Int,
        body: Int,
        offset_pos: Vec3f = Vec3f(0.0, 0.0, 0.0),
        offset_rot: Quat = Quat.identity(),
    ) -> Bool:
        """Drive `bone` with `body`. The offset is the bone frame in body space, without scale."""
        if bone < 0 or bone >= MAX_ANIM_BONES or body < 0 or body > Int(Int32.max):
            return False
        self.bodies[bone] = Int32(body)
        self.offset_pos[bone] = offset_pos
        self.offset_rot[bone] = offset_rot.normalized()
        return True

    def bind_at_rest(
        mut self, bone: Int, body: Int, bone_pos: Vec3f, bone_rot: Quat, body_pos: Vec3f, body_rot: Quat
    ) -> Bool:
        """Drive `bone` with `body`, taking the offset from a world-space pose where the two match."""
        var inv = body_rot.normalized().conjugate()
        return self.bind(bone, body, inv.rotate_vec3(bone_pos - body_pos), inv.mul(bone_rot))

    def unbind(mut self, bone: Int):
        if bone >= 0 and bone < MAX_ANIM_BONES:
            self.bodies[bone] = -1


@fieldwise_init
struct RagdollBlendConfig(Copyable, Movable, TrivialRegisterPassable):
    """Blend settings of one skeleton instance."""
    var weight: Float32
    """Weight of the whole ragdoll in [0, 1], multiplied by the weight of each bone in the mask."""
    var model_to_world: BoneTransform
    """Transform of the instance in the space of the bodies."""


@always_inline
def _to_local(parent: BoneTransform, pos: Vec3f, rot: Quat, animated: BoneTransform) -> BoneTransform:
    """Inverse of `parent.mul(local)`. An axis the parent collapses to zero keeps its animated offset."""
    var inv = parent.rot.conjugate()
    var d = inv.rotate_vec3(pos - parent.pos)
    var s = parent.scale
    return BoneTransform(
        Vec3f(
            d.x / s.x if abs(s.x) > Float32(1e-5) else animated.pos.x,
            d.y / s.y if abs(s.y) > Float32(1e-5) else animated.pos.y,
            d.z / s.z if abs(s.z) > Float32(1e-5) else animated.pos.z,
        ),
        inv.mul(rot).normalized(),
        animated.scale,
    )


def blend_ragdoll_poses[po: ImmOrigin, ro: ImmOrigin](
    skel: SkeletonAsset,
    animated: PoseBuffer,
    bone_map: RagdollBoneMap,
    body_pos: Span[Vec3f, po],
    body_rot: Span[Quat, ro],
    mask: BoneMask,
    config: RagdollBlendConfig,
    mut out_pose: PoseBuffer,
) -> Int:
    """
    Blend `animated` toward the world-space bodies and return how many bones a body moved.

    Each target is made relative to the parent as already blended. A bone of weight 1 therefore lands on its
    body whatever the weights above it, and bones without a body follow their parent with the animated local
    transform. Bones of weight 0, or whose body is missing or gives a target that is not finite, keep the
    animated local bit for bit.

    Scale always comes from the animation. A non-uniform scale is exact only while bones below it do not rotate.
    """
    var n = min(min(Int(skel.bone_count), animated.bone_count), MAX_ANIM_BONES)
    var body_count = min(len(body_pos), len(body_rot))
    var world = Array[BoneTransform, MAX_ANIM_BONES](uninitialized=True)
    var driven = 0
    out_pose.bone_count = n
    for b in range(n):
        var local = animated.bones.unsafe_get(b)
        var p = skel.parent_of(b)
        var parent = world.unsafe_get(p) if (p >= 0 and p < b) else config.model_to_world
        var body = Int(bone_map.bodies.unsafe_get(b))
        # Compare before clamping: `min(NaN, 1)` is 1.
        var w = mask.get_weight(b) * config.weight
        if w > Float32(0.0) and body >= 0 and body < body_count:
            w = min(w, Float32(1.0))
            var rot = body_rot.unsafe_get(body).normalized()
            var target = _to_local(
                parent,
                body_pos.unsafe_get(body) + rot.rotate_vec3(bone_map.offset_pos.unsafe_get(b)),
                rot.mul(bone_map.offset_rot.unsafe_get(b)),
                local,
            )
            # A diverged body keeps its bone animated instead of spreading NaN to the bones below.
            if isfinite(target.pos.dot(target.pos) + target.rot.dot(target.rot)):
                local.pos = local.pos.lerp(target.pos, w)
                local.rot = local.rot.slerp(target.rot, w)
                driven += 1
        out_pose.bones.unsafe_get(b) = local
        world.unsafe_get(b) = parent.mul(local)
    return driven
