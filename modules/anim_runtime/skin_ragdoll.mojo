"""The bodies that drive the bones of an animated object, at the last two ticks.

`sim_runtime/ragdoll.mojo` reads them in each tick, and `skin_runtime_show` blends them into the pose of the clip."""

from animation import (
    MAX_ANIM_BONES, BoneMask, BoneTransform, PoseBuffer, RagdollBlendConfig, RagdollBoneMap, SkeletonAsset, blend_ragdoll_poses,
)
from ecs.archetype import INVALID_ENTITY
from ecs.world import EntityFrame
from math import Quat, Vec3f
from scene.scene_animation import RagdollBone

comptime SKIN_RAGDOLL_CAPACITY: Int = 16


@fieldwise_init
struct BoneBody(TrivialRegisterPassable):
    """Where the body of a bone stands in the world. Without a weight the clip has the bone."""
    var pos: Vec3f
    var rot: Quat
    var weight: Float32

    @staticmethod
    def none() -> Self:
        return Self(Vec3f(0.0, 0.0, 0.0), Quat.identity(), 0.0)


struct SkinRagdoll(Copyable, Movable):
    """Everything is in the space of the world, so that a frame between two ticks moves the object and its bodies alike."""
    var owner: UInt64  # The animated entity, or INVALID_ENTITY
    var driven: Bool  # A body drove a bone in this tick
    var root: BoneTransform
    var root_before: BoneTransform
    var bones: RagdollBoneMap  # The body of a bone has the index of the bone
    var bodies: Array[BoneBody, MAX_ANIM_BONES]
    var bodies_before: Array[BoneBody, MAX_ANIM_BONES]

    def __init__(out self):
        self.owner = INVALID_ENTITY
        self.driven = False
        self.root = BoneTransform.identity()
        self.root_before = BoneTransform.identity()
        self.bones = RagdollBoneMap()
        self.bodies = Array[BoneBody, MAX_ANIM_BONES](fill=BoneBody.none())
        self.bodies_before = Array[BoneBody, MAX_ANIM_BONES](fill=BoneBody.none())

    def begin_tick(mut self):
        """Keeps the last tick. A bone that no body drives in this one goes back to the clip."""
        self.driven = False
        self.root_before = self.root
        self.bodies_before = self.bodies.copy()
        for b in range(MAX_ANIM_BONES): self.bodies[b].weight = 0.0


def skin_ragdolls_drive[o: MutOrigin, //](
    ragdolls: Span[SkinRagdoll, o], owner: UInt64, frame: EntityFrame, bone: RagdollBone, pos: Vec3f, rot: Quat
):
    """Gives a bone of `owner`, which stands at `frame`, to a body with a weight above 0. An object that finds all
    ragdolls taken stays on its clip."""
    var at = -1
    var free = -1
    for i in range(len(ragdolls)):
        if ragdolls[i].owner == owner: at = i
        elif free < 0 and ragdolls[i].owner == INVALID_ENTITY: free = i
    var root = BoneTransform(frame.at, frame.turn, Vec3f(frame.x.length(), frame.y.length(), frame.z.length()))
    if at < 0:
        if free < 0: return
        at = free
        ref fresh = ragdolls[at]
        fresh.owner = owner
        fresh.root_before = root
        for b in range(MAX_ANIM_BONES):
            fresh.bodies[b].weight = 0.0
            fresh.bodies_before[b].weight = 0.0
    ref ragdoll = ragdolls[at]
    ragdoll.root = root
    ragdoll.driven = True
    var b = Int(bone.bone)
    if not ragdoll.bones.bind(b, b, Vec3f(bone.x, bone.y, bone.z), Quat(bone.turn_x, bone.turn_y, bone.turn_z, bone.turn_w)):
        return
    ragdoll.bodies[b] = BoneBody(pos, rot, min(bone.weight, Float32(1.0)))
    if ragdoll.bodies_before[b].weight == 0.0: ragdoll.bodies_before[b] = ragdoll.bodies[b]


def skin_ragdolls_blend[o: Origin, //](
    ragdolls: Span[SkinRagdoll, o], owner: UInt64, skel: SkeletonAsset, alpha: Float32, mut pose: PoseBuffer
):
    """Moves the bones of `pose`, which is that of the clip of `owner`, to their bodies at `alpha` of the last tick."""
    for i in range(len(ragdolls)):
        ref ragdoll = ragdolls[i]
        if owner == INVALID_ENTITY or ragdoll.owner != owner: continue
        var mask = BoneMask(MAX_ANIM_BONES, 0.0)
        var pos = Array[Vec3f, MAX_ANIM_BONES](fill=Vec3f(0.0, 0.0, 0.0))
        var rot = Array[Quat, MAX_ANIM_BONES](fill=Quat.identity())
        for b in range(pose.bone_count):
            var now = ragdoll.bodies[b]
            if now.weight == 0.0: continue
            var was = ragdoll.bodies_before[b]
            pos[b] = was.pos.lerp(now.pos, alpha)
            rot[b] = was.rot.slerp(now.rot, alpha)
            mask.set_weight(b, was.weight + (now.weight - was.weight) * alpha)
        var root = BoneTransform(
            ragdoll.root_before.pos.lerp(ragdoll.root.pos, alpha), ragdoll.root_before.rot.slerp(ragdoll.root.rot, alpha),
            ragdoll.root.scale,
        )
        var clip = pose.copy()
        _ = blend_ragdoll_poses(skel, clip, ragdoll.bones, Span(pos), Span(rot), mask, RagdollBlendConfig(1.0, root), pose)
        return
