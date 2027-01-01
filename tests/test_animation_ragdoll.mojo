"""Standalone tests for ragdoll pose blending (depends only on `math` and `animation`)."""

from std.collections import List
from std.math import cos, inf, isfinite, nan, sin
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from math import Quat, Vec3f
from animation import (
    BoneMask,
    BoneTransform,
    PoseBuffer,
    RagdollBlendConfig,
    RagdollBoneMap,
    SkeletonAsset,
    blend_ragdoll_poses,
    skeleton_build_branch_mask,
    skeleton_init_in_buffer,
    skeleton_required_bytes,
    skeleton_set_bone,
)

comptime BONES = 6


def _near(a: Vec3f, b: Vec3f, tol: Float32) raises:
    assert_true((a - b).length() <= tol, String("distance ", (a - b).length(), " above ", tol))


def _near(a: Quat, b: Quat, tol: Float32) raises:
    """Same rotation, whatever the sign."""
    var d = a.mul(b.conjugate())
    var angle = 2.0 * Vec3f(d.x, d.y, d.z).length()
    assert_true(angle <= tol, String("angle ", angle, " above ", tol))


def _same(a: BoneTransform, b: BoneTransform) raises:
    assert_true(a.pos.distance(b.pos) == 0.0 and a.scale.distance(b.scale) == 0.0)
    assert_true(a.rot.x == b.rot.x and a.rot.y == b.rot.y and a.rot.z == b.rot.z and a.rot.w == b.rot.w)


struct Rig(Movable):
    """Pelvis 0, spine 1, head 2, hand 3 under the spine, and leg 4 with foot 5 under the pelvis."""
    var memory: List[UInt8]
    var skel: SkeletonAsset

    def __init__(out self) raises:
        self.memory = List[UInt8](length=Int(skeleton_required_bytes(BONES)) + 64, fill=0)
        self.skel = SkeletonAsset.empty()
        assert_true(
            skeleton_init_in_buffer(self.skel, Int(self.memory.unsafe_ptr()), UInt64(len(self.memory)), BONES)
        )
        var parents = [-1, 0, 1, 1, 0, 4]
        for b in range(BONES):
            assert_true(skeleton_set_bone(self.skel, b, Int16(parents[b]), 0.0, 0.5, 0.0, 0.0, 0.0, 0.0, 1.0))

    def world(self, pose: PoseBuffer, root: BoneTransform) -> List[BoneTransform]:
        var out = List[BoneTransform]()
        for b in range(BONES):
            var p = self.skel.parent_of(b)
            out.append((out[p] if p >= 0 else root).mul(pose.get_bone(b)))
        return out^

    def blend(
        self, animated: PoseBuffer, bodies: Bodies, mask: BoneMask, config: RagdollBlendConfig, mut out: PoseBuffer
    ) -> Int:
        """`SkeletonAsset` is a copy of raw addresses. Borrowing the rig keeps `memory` alive for the call."""
        return blend_ragdoll_poses(
            self.skel, animated, bodies.bones, Span(bodies.pos), Span(bodies.rot), mask, config, out
        )


def _pose(seed: Float32) -> PoseBuffer:
    var pose = PoseBuffer(BONES)
    for b in range(BONES):
        var f = seed + Float32(b)
        var rot = Quat.from_axis_angle(Vec3f(sin(f), cos(f), 0.3), 0.4 + 0.2 * f)
        pose.set_bone(b, BoneTransform(Vec3f(0.1 * sin(f), 0.5, 0.1 * cos(f)), rot, Vec3f(1.0, 1.0, 1.0)))
    return pose^


def _root() -> BoneTransform:
    return BoneTransform(
        Vec3f(3.0, 1.0, -2.0), Quat.from_axis_angle(Vec3f(1.0, 2.0, 0.5), 0.9), Vec3f(1.5, 1.5, 1.5)
    )


struct Bodies(Movable):
    """Bodies in reverse bone order, each off its bone by a fixed offset."""
    var pos: List[Vec3f]
    var rot: List[Quat]
    var bones: RagdollBoneMap

    def __init__(out self, world: List[BoneTransform]) raises:
        self.pos = List[Vec3f](length=BONES, fill=Vec3f(0.0, 0.0, 0.0))
        self.rot = List[Quat](length=BONES, fill=Quat.identity())
        self.bones = RagdollBoneMap()
        var turn = Quat.from_axis_angle(Vec3f(0.0, 1.0, 1.0), 0.7)
        for b in range(BONES):
            var body = BONES - 1 - b
            self.rot[body] = world[b].rot.mul(turn)
            self.pos[body] = world[b].pos + world[b].rot.rotate_vec3(Vec3f(0.0, 0.25, 0.1))
            var inv = self.rot[body].conjugate()
            assert_true(
                self.bones.bind(b, body, inv.rotate_vec3(world[b].pos - self.pos[body]), inv.mul(world[b].rot))
            )


def test_ragdoll_reconstructs_the_pose_behind_the_bodies() raises:
    var rig = Rig()
    var root = _root()
    var ragdoll = _pose(2.0)
    var bodies = Bodies(rig.world(ragdoll, root))
    var out = PoseBuffer()
    var driven = rig.blend(_pose(0.0), bodies, BoneMask(), RagdollBlendConfig(1.0, root), out)
    assert_equal(driven, BONES)
    for b in range(BONES):
        _near(out.get_bone(b).pos, ragdoll.get_bone(b).pos, 2e-6)
        _near(out.get_bone(b).rot, ragdoll.get_bone(b).rot, 2e-6)


def test_ragdoll_mask_drives_part_of_the_body() raises:
    var rig = Rig()
    var root = _root()
    var animated = _pose(0.0)
    var target = rig.world(_pose(2.0), root)
    var bodies = Bodies(target)
    assert_true(bodies.bones.bind(2, BONES))  # There is no such body.
    var mask = BoneMask(BONES)
    skeleton_build_branch_mask(rig.skel, 1, mask)
    var out = PoseBuffer()
    var driven = rig.blend(animated, bodies, mask, RagdollBlendConfig(1.0, root), out)
    assert_equal(driven, 2)
    for b in [0, 2, 4, 5]:
        _same(out.get_bone(b), animated.get_bone(b))
    # The spine and the hand reach their bodies although the pelvis above them is animated.
    var world = rig.world(out, root)
    for b in [1, 3]:
        _near(world[b].pos, target[b].pos, 4e-6)
        _near(world[b].rot, target[b].rot, 4e-6)

    mask.set_weight(1, 0.5)
    mask.set_weight(3, 0.0)
    _ = rig.blend(animated, bodies, mask, RagdollBlendConfig(1.0, root), out)
    var pelvis = rig.world(animated, root)[0]
    var full = pelvis.rot.conjugate().mul(target[1].rot)
    var half = out.get_bone(1).rot
    assert_almost_equal(abs(half.dot(full)), abs(half.dot(animated.get_bone(1).rot)), atol=1e-6)
    _near(
        rig.world(out, root)[1].pos, rig.world(animated, root)[1].pos.lerp(target[1].pos, 0.5), 4e-6
    )
    _same(out.get_bone(3), animated.get_bone(3))


def test_ragdoll_blend_takes_the_short_arc() raises:
    """A body at `q` and at `-q` gives the same bone, halfway there, for turns up to 178 degrees each way."""
    var rig = Rig()
    var bodies = Bodies(rig.world(PoseBuffer(BONES), BoneTransform.identity()))
    bodies.bones = RagdollBoneMap()
    assert_true(bodies.bones.bind(0, 0))
    var config = RagdollBlendConfig(0.5, BoneTransform.identity())
    var out = PoseBuffer()
    var flipped = PoseBuffer()
    var axis = Vec3f(0.0, 0.0, 1.0)
    for i in range(-31, 32):
        var angle = Float32(i) * 0.1
        var q = Quat.from_axis_angle(axis, angle)
        bodies.rot[0] = q
        assert_equal(rig.blend(PoseBuffer(BONES), bodies, BoneMask(), config, out), 1)
        bodies.rot[0] = Quat(-q.x, -q.y, -q.z, -q.w)
        _ = rig.blend(PoseBuffer(BONES), bodies, BoneMask(), config, flipped)
        _same(out.get_bone(0), flipped.get_bone(0))
        _near(out.get_bone(0).rot, Quat.from_axis_angle(axis, angle * 0.5), 1e-5)


def test_ragdoll_ignores_bad_bodies_and_collapsed_parents() raises:
    var rig = Rig()
    var animated = _pose(0.0)
    var bodies = Bodies(rig.world(_pose(2.0), _root()))
    var nan = Float32(0.0) / Float32(0.0)
    bodies.pos[BONES - 1 - 1] = Vec3f(nan, 0.0, 0.0)
    bodies.rot[BONES - 1 - 5] = Quat(nan, 0.0, 0.0, 1.0)
    assert_true(bodies.bones.bind(3, BONES))
    assert_false(bodies.bones.bind(-1, 0) or bodies.bones.bind(256, 0) or bodies.bones.bind(0, -1))
    var out = PoseBuffer()
    var config = RagdollBlendConfig(1.0, _root())
    assert_equal(rig.blend(animated, bodies, BoneMask(), config, out), 3)
    for b in [1, 3, 5]:
        _same(out.get_bone(b), animated.get_bone(b))
    config.weight = nan
    assert_equal(rig.blend(animated, bodies, BoneMask(), config, out), 0)

    # A pelvis scaled to zero leaves no way to place the leg, which keeps its offset and still turns.
    animated.bones[0].scale = Vec3f(0.0, 0.0, 0.0)
    config.weight = 1.0
    _ = rig.blend(animated, bodies, BoneMask(), config, out)
    _near(out.get_bone(4).pos, animated.get_bone(4).pos, 0.0)
    assert_true(isfinite(out.get_bone(4).rot.dot(out.get_bone(4).rot)))

    rig.skel = SkeletonAsset.empty()
    assert_equal(rig.blend(animated, bodies, BoneMask(), config, out), 0)


def test_ragdoll_rejects_corrupt_parents_and_non_finite_inputs() raises:
    # Non-topological parent (p >= b), NaN weight/mask, +Inf body pos, and collapsed parent scale (0, 0, 0).
    var mem = List[UInt8](length=Int(skeleton_required_bytes(3)) + 64, fill=0)
    var skel = SkeletonAsset.empty()
    assert_true(skeleton_init_in_buffer(skel, Int(mem.unsafe_ptr()), UInt64(len(mem)), 3))
    assert_true(skeleton_set_bone(skel, 0, Int16(-1), 0, 0, 0, 0, 0, 0, 1))
    assert_true(skeleton_set_bone(skel, 1, Int16(0), 0, 1, 0, 0, 0, 0, 1))
    assert_true(skeleton_set_bone(skel, 2, Int16(-1), 0, 2, 0, 0, 0, 0, 1))
    skel.parents()[0] = Int16(2)  # Simulate a corrupt non-topological asset buffer.
    var anim = PoseBuffer(3)
    anim.bones[0].scale = Vec3f(0.0, 0.0, 0.0)
    var map = RagdollBoneMap()
    assert_true(map.bind(0, 0) and map.bind(1, 1) and map.bind(2, 2))
    var bpos: List[Vec3f] = [Vec3f(inf[DType.float32](), 0.0, 0.0), Vec3f(1.0, 2.0, 3.0), Vec3f(0.0, 1.0, 0.0)]
    var brot: List[Quat] = [Quat.identity(), Quat.identity(), Quat.identity()]
    var out = PoseBuffer()
    var nan_w = nan[DType.float32]()
    assert_equal(blend_ragdoll_poses(skel, anim, map, Span(bpos), Span(brot), BoneMask(3, nan_w), RagdollBlendConfig(1.0, BoneTransform.identity()), out), 0)
    assert_equal(blend_ragdoll_poses(skel, anim, map, Span(bpos), Span(brot), BoneMask(3, 1.0), RagdollBlendConfig(nan_w, BoneTransform.identity()), out), 0)
    assert_equal(blend_ragdoll_poses(skel, anim, map, Span(bpos), Span(brot), BoneMask(3, 1.0), RagdollBlendConfig(1.0, BoneTransform.identity()), out), 2)
    _same(out.get_bone(0), anim.get_bone(0))
    for i in range(3):
        var b = out.get_bone(i)
        assert_true(isfinite(b.pos.x) and isfinite(b.pos.y) and isfinite(b.pos.z))
        assert_true(isfinite(b.rot.dot(b.rot)))
    _ = mem.unsafe_ptr()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
