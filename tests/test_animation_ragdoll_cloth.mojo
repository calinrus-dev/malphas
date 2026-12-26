"""Standalone tests for ragdoll pose blending and XPBD cloth (depends only on `math` and `animation`)."""

from std.collections import List
from std.math import cos, inf, isfinite, nan, sin
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from math import Quat, Vec3f
from animation import (
    CLOTH_MIN_SUBSTEP_S,
    CLOTH_VALUE_LIMIT,
    BoneMask,
    BoneTransform,
    ClothCollider,
    ClothConfig,
    ClothConstraint,
    ClothMesh,
    ClothParticle,
    PoseBuffer,
    RagdollBlendConfig,
    RagdollBoneMap,
    SkeletonAsset,
    blend_ragdoll_poses,
    skeleton_build_branch_mask,
    skeleton_init_in_buffer,
    skeleton_required_bytes,
    skeleton_set_bone,
    step_cloth_xpbd,
)

comptime BONES = 6
comptime DT: Float32 = 1.0 / 60.0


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
            assert_true(
                self.bones.bind_at_rest(b, body, world[b].pos, world[b].rot, self.pos[body], self.rot[body])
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
    bodies.bones.unbind(2)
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


struct Sheet(Copyable, Movable):
    """Horizontal square sheet of 20 g particles, with bending constraints two edges long."""
    var particles: List[ClothParticle]
    var constraints: List[ClothConstraint]
    var edges: Int

    def __init__(out self, side: Int, spacing: Float32, bend_compliance: Float32 = 1e-2):
        self.particles = List[ClothParticle]()
        self.constraints = List[ClothConstraint]()
        for i in range(side * side):
            var pos = Vec3f(Float32(i % side) * spacing, 0.0, Float32(i // side) * spacing)
            self.particles.append(ClothParticle.at_rest(pos, 50.0))
        self.edges = 0
        for span in [1, 2]:
            for i in range(side * side):
                var compliance = Float32(0.0) if span == 1 else bend_compliance
                if i % side + span < side:
                    self.constraints.append(
                        ClothConstraint(UInt32(i), UInt32(i + span), Float32(span) * spacing, compliance)
                    )
                if i // side + span < side:
                    self.constraints.append(
                        ClothConstraint(UInt32(i), UInt32(i + span * side), Float32(span) * spacing, compliance)
                    )
            if span == 1:
                self.edges = len(self.constraints)

    def step(mut self, colliders: List[ClothCollider], config: ClothConfig, dt_s: Float32 = DT) -> Bool:
        return step_cloth_xpbd(
            ClothMesh(Span(self.particles), Span(self.constraints)), Span(colliders), config, dt_s
        )

    def max_stretch(self) -> Float32:
        var worst = Float32(0.0)
        for i in range(self.edges):
            var c = self.constraints[i]
            var length = self.particles[Int(c.a)].pos.distance(self.particles[Int(c.b)].pos)
            worst = max(worst, abs(length / c.rest_length - 1.0))
        return worst

    def energy(self, gravity: Vec3f) -> Float32:
        var total = Float32(0.0)
        for p in self.particles:
            if p.inv_mass > 0.0:
                total += (0.5 * p.vel.length_sq() - gravity.dot(p.pos)) / p.inv_mass
        return total


def test_cloth_drapes_from_a_pinned_edge() raises:
    var sheet = Sheet(12, 0.1)
    for i in range(12):
        sheet.particles[i].inv_mass = 0.0
    var pins = sheet.particles.copy()
    var config = ClothConfig(damping=1.0)
    var start = sheet.energy(config.gravity)
    var worst = Float32(0.0)
    for _ in range(300):
        assert_true(sheet.step([], config))
        worst = max(worst, sheet.max_stretch())
        var energy = sheet.energy(config.gravity)
        assert_true(isfinite(energy) and energy <= start + 1e-3, String("energy ", energy, " from ", start))
    assert_true(worst < 1e-2, String("stretch ", worst))
    for i in range(12):
        _near(sheet.particles[i].pos, pins[i].pos, 0.0)
        assert_true(sheet.particles[132 + i].pos.y < -1.0)


def test_cloth_clears_sphere_and_capsule() raises:
    """Falling cloth stays outside limbs that move, including one that starts the step inside the cloth."""
    var sheet = Sheet(12, 0.05, 1e-1)
    var fastest = Float32(0.0)
    for i in range(240):
        var x = 0.1 + 0.3 * sin(Float32(i) * 0.05)
        var colliders: List[ClothCollider] = [
            ClothCollider.sphere(Vec3f(x, -0.25, 0.1), 0.15),
            ClothCollider(Vec3f(0.0, -0.25, 0.45), Vec3f(0.55, -0.25, 0.45), 0.1),
        ]
        assert_true(sheet.step(colliders, ClothConfig()))
        for p in sheet.particles:
            fastest = max(fastest, p.vel.length())
            assert_true(p.pos.distance(colliders[0].a) >= 0.15 - 1e-5)
            var on_axis = Vec3f(min(max(p.pos.x, 0.0), 0.55), -0.25, 0.45)
            assert_true(p.pos.distance(on_axis) >= 0.1 - 1e-5)
    # Free fall for the 4 s of the test reaches 39 m/s.
    assert_true(fastest < 39.0, String("speed ", fastest))

    # Moving a collider onto resting particles pushes them out without adding speed, on the axis too.
    for k in [
        ClothCollider.sphere(Vec3f(0.0, 0.0, 0.0), 0.5),
        ClothCollider(Vec3f(0.0, 0.0, -1.0), Vec3f(0.0, 0.0, 1.0), 0.5),
        ClothCollider(Vec3f(0.0, -1.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.5),
    ]:
        var one = Sheet(1, 0.1)
        assert_true(one.step([k], ClothConfig(gravity=Vec3f(0.0, 0.0, 0.0))))
        assert_almost_equal(one.particles[0].pos.length(), Float32(0.5), atol=1e-6)
        assert_equal(one.particles[0].vel.length(), Float32(0.0))


def test_cloth_stays_stable_when_it_swings_into_a_sphere() raises:
    """A one-way constraint sweep stretches this sheet by 74%."""
    var sheet = Sheet(32, 0.05)
    for i in range(32):
        sheet.particles[i].inv_mass = 0.0
    var worst = Float32(0.0)
    for _ in range(150):
        assert_true(sheet.step([ClothCollider.sphere(Vec3f(0.5, -0.5, 0.2), 0.2)], ClothConfig()))
        worst = max(worst, sheet.max_stretch())
    assert_true(worst < 0.1, String("stretch ", worst))


def test_cloth_forces_match_closed_forms() raises:
    """Free fall, terminal speed in wind, and the stretch of a compliant edge."""
    var still = Vec3f(0.0, 0.0, 0.0)
    var one = Sheet(1, 0.1)
    for _ in range(60):
        assert_true(one.step([], ClothConfig(damping=0.0)))
    assert_almost_equal(one.particles[0].vel.y, Float32(-9.81), atol=1e-3)

    one = Sheet(1, 0.1)
    for _ in range(60):
        assert_true(one.step([], ClothConfig(gravity=still, wind=Vec3f(3.0, 0.0, 4.0), drag=1.0, damping=0.0)))
    _near(one.particles[0].vel, Vec3f(3.0, 0.0, 4.0), 1e-4)

    # A 20 g weight on 0.1 m/N hangs 0.02 * 9.81 * 0.1 m below its rest length. Implicit damping takes
    # `damping * h` of the load, 0.5% here.
    var hung = [ClothParticle.at_rest(still, 0.0), ClothParticle.at_rest(Vec3f(0.0, -0.5, 0.0), 50.0)]
    var edge = [ClothConstraint(0, 1, 0.5, 0.1)]
    var none = List[ClothCollider]()
    for _ in range(600):
        assert_true(step_cloth_xpbd(ClothMesh(Span(hung), Span(edge)), Span(none), ClothConfig(damping=5.0), DT))
    assert_almost_equal(hung[1].pos.y, Float32(-0.51962), atol=2e-4)


def test_cloth_follows_driven_pins() raises:
    """Pins carried at 3 m/s keep a sheet that already moves with them at that speed, and then stay put."""
    var sheet = Sheet(8, 0.1)
    var config = ClothConfig(gravity=Vec3f(0.0, 0.0, 0.0), damping=0.0)
    var speed = Vec3f(0.0, 0.0, -3.0)
    for ref p in sheet.particles:
        p.vel = speed
    for i in range(8):
        sheet.particles[i].inv_mass = 0.0
    for f in range(1, 61):
        for i in range(8):
            sheet.particles[i].drive_to(Vec3f(Float32(i) * 0.1, 0.0, Float32(f) * -0.05), DT)
        assert_true(sheet.step([], config))
        for i in range(8, 64):
            _near(sheet.particles[i].vel, speed, 1e-2)
    assert_true(sheet.step([], config))
    for i in range(8):
        _near(sheet.particles[i].pos, Vec3f(Float32(i) * 0.1, 0.0, -3.0), 1e-5)


def test_cloth_rejects_bad_input_unchanged() raises:
    var nan = Float32(0.0) / Float32(0.0)
    var good = Sheet(4, 0.1)
    var config = ClothConfig()
    var sphere = ClothCollider.sphere(Vec3f(0.0, 0.0, 0.0), 0.2)
    for dt in [nan, Float32(0.0), Float32(-0.1), Float32(1e-9), Float32(2.0)]:
        assert_false(good.step([sphere], config, dt))
    for bad in [
        ClothConfig(gravity=Vec3f(0.0, nan, 0.0)),
        ClothConfig(wind=Vec3f(1e30, 0.0, 0.0)),
        ClothConfig(drag=nan),
        ClothConfig(damping=-1.0),
        ClothConfig(substeps=0),
    ]:
        assert_false(good.step([sphere], bad))
    for k in [ClothCollider.sphere(Vec3f(nan, 0.0, 0.0), 0.2), ClothCollider.sphere(Vec3f(0.0, 0.0, 0.0), -1.0)]:
        assert_false(good.step([k], config))
    for c in [ClothConstraint(0, 16, 0.1, 0.0), ClothConstraint(0, 1, nan, 0.0), ClothConstraint(0, 1, 0.1, -1.0)]:
        var sheet = good.copy()
        sheet.constraints.append(c)
        assert_false(sheet.step([sphere], config))
    for i in range(16):
        assert_equal(good.particles[i].pos.distance(Sheet(4, 0.1).particles[i].pos), Float32(0.0))
    var sheet = good.copy()
    sheet.particles[3].vel.x = nan
    assert_false(sheet.step([sphere], config))
    # Coincident particles have no direction to separate along. They must stay finite.
    good.particles[1].pos = good.particles[0].pos
    for _ in range(60):
        assert_true(good.step([sphere], config))


def test_cloth_repeats_bit_for_bit() raises:
    var config = ClothConfig(wind=Vec3f(2.0, 0.0, 1.0), drag=0.02)
    var colliders: List[ClothCollider] = [ClothCollider(Vec3f(0.2, -0.3, 0.0), Vec3f(0.3, -0.2, 0.7), 0.12)]
    var a = Sheet(10, 0.07)
    a.particles[0].inv_mass = 0.0
    var b = a.copy()
    for _ in range(120):
        assert_true(a.step(colliders, config))
    for _ in range(120):
        assert_true(b.step(colliders, config))
    for i in range(100):
        assert_true(a.particles[i].pos.distance(b.particles[i].pos) == 0.0)
        assert_true(a.particles[i].vel.distance(b.particles[i].vel) == 0.0)



def test_cloth_max_compliance_zero_capsule_and_ragdoll_edges() raises:
    var parts: List[ClothParticle] = [
        ClothParticle.at_rest(Vec3f(0.0, 0.0, 0.0), 1.0),
        ClothParticle.at_rest(Vec3f(0.2, 0.0, 0.0), 1.0),
    ]
    var cons: List[ClothConstraint] = [ClothConstraint(0, 1, 0.1, CLOTH_VALUE_LIMIT)]
    var cols: List[ClothCollider] = [ClothCollider(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0), 0.5)]
    assert_true(step_cloth_xpbd(ClothMesh(Span(parts), Span(cons)), Span(cols), ClothConfig(substeps=1), CLOTH_MIN_SUBSTEP_S))
    for p in parts:
        assert_true(isfinite(p.pos.x) and isfinite(p.pos.y) and isfinite(p.pos.z))
        assert_true(isfinite(p.vel.x) and isfinite(p.vel.y) and isfinite(p.vel.z))
    assert_almost_equal(parts[0].pos.length(), Float32(0.5), atol=1e-5)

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
