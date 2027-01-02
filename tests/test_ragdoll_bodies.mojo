"""Bodies with a `RagdollBone` drive the pose of an animated object, against the mock renderer of `test_skin_runtime`.

The skin has a root and joint 1, 1 m above it. Clip 0 turns joint 1 by 90 degrees about Z in 1 s.
"""

from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from abi.host import FrameState
from anim_runtime.skin_instances import skin_runtime_pose
from anim_runtime.skin_ragdoll import SKIN_RAGDOLL_CAPACITY
from anim_runtime.skin_runtime import (
    SkinRuntime, skin_runtime_ragdolls, skin_runtime_release, skin_runtime_sample_pose, skin_runtime_show, skin_runtime_sync,
    skin_runtime_tick,
)
from animation import PoseBuffer
from audio import MalphasAudioWorld
from ecs import Entity, Read, World
from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_DISABLED, COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_frame, ecs_spawn_archetype
from math import Quat, Vec3f
from physics import INVALID_BODY, PhysicsWorld, SHAPE_HULL, physics_apply_impulse, physics_world_destroy
from physics.world import body_handle_index, body_quat, load_vec3
from renderer.pose_blend import PoseBlend
from scene.scene_components import (
    COLLIDER_BOX, Collider, Joint, SceneAnimator, rhi_register_scene_components,
)
from scene.scene_refs import ecs_bind_role, ecs_role_hash_bytes
from scene.scene_runtime import scene_step_simulation, scene_world_init
from scene.scene_state import scene_set_root
from sim_runtime import (
    FIXED_DT, RagdollBone, sim_body_of, sim_build_physics, sim_hand_pose, sim_mark_synced_positions, sim_ragdoll_pose, sim_spawn,
    sim_step_physics_with_audio, sim_sync_skins, sim_world_destroy,
)
from test_skin_runtime import OFF_ROWS, OFF_TAKES, OFF_TILT, STATE_BYTES, _f32p, _make_frame, _make_mock_state, _test_alloc, _test_free, _u32p

comptime BODY = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY | COMP_VELOCITY
comptime SCRATCH: UInt64 = 4096


def _box(mut world: World, mask: UInt64, parent: UInt64, at: Vec3f, size: Vec3f) raises -> Entity:
    var made = Entity.from_raw(ecs_spawn_archetype(
        world.raw_mut(), _test_alloc, _test_free, mask, 0, parent, at.x, at.y, at.z))
    assert_true(world.insert(made, Collider(COLLIDER_BOX, size.x, size.y, size.z, 0.6, 0.0, 1.0)))
    return made


def _doll(
    mut world: World, root: UInt64, at: Vec3f, bone: Optional[RagdollBone], hidden: Bool = False
) raises -> Tuple[Entity, Entity]:
    """An animated body, and the limb that hangs from it at joint 1."""
    var extra = UInt64(COMP_DISABLED) if hidden else UInt64(0)
    var body = _box(world, BODY | COMP_RENDER | extra, root, at, Vec3f(0.4, 0.4, 0.4))
    assert_true(world.insert(body, SceneAnimator.default(0)))
    var limb = _box(world, BODY | extra, body.raw(), Vec3f(0.0, 1.5, 0.0), Vec3f(0.2, 0.9, 0.2))
    assert_true(world.insert(limb, Joint.distance(0, Vec3f(0.0, 1.0, 0.0), Vec3f(0.0, -0.5, 0.0), 0.0)))
    if bone: assert_true(world.insert(limb, bone.value()))
    return (body, limb)


def _rows(state: Int) -> Array[Float32, 24]:
    """The last palette that the renderer got."""
    var out = Array[Float32, 24](fill=0.0)
    for i in range(24): out[i] = _f32p(state, OFF_ROWS)[unsafe_offset=i]
    return out^


def _owners(skin: SkinRuntime) -> Int:
    var count = 0
    for i in range(SKIN_RAGDOLL_CAPACITY): count += Int(skin_runtime_ragdolls(skin)[i].owner != INVALID_ENTITY)
    return count


struct Stage(Movable):
    """A world with a floor at y = 0, and the renderer that shows its skins."""

    var state: Int
    var tbl: Int
    var io: Int
    var frame: FrameState
    var skin: SkinRuntime
    var world: World
    var root: UInt64
    var physics: PhysicsWorld
    var audio: MalphasAudioWorld
    var blend: PoseBlend
    var scratch: OpaquePointer[MutUntrackedOrigin]

    def __init__(out self) raises:
        self.state = _make_mock_state()
        _u32p(self.state, OFF_TAKES)[] = 1
        self.tbl = 0; self.io = 0
        self.frame = _make_frame(self.state, self.tbl, self.io)
        self.skin = SkinRuntime.empty()
        assert_equal(skin_runtime_sync(self.skin, self.frame, _test_alloc, _test_free), 1)
        self.world = World.empty()
        assert_equal(scene_world_init(self.world, _test_alloc, 1, 256, _test_free), Int32(0))
        _ = rhi_register_scene_components(self.world, _test_alloc, _test_free)
        self.root = ecs_spawn_archetype(
            self.world.raw_mut(), _test_alloc, _test_free, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, INVALID_ENTITY,
            0.0, 0.0, 0.0,
        )
        scene_set_root(self.world, self.root)
        self.physics = PhysicsWorld.empty()
        self.audio = MalphasAudioWorld.empty()
        self.blend = PoseBlend()
        self.scratch = _test_alloc(SCRATCH, 64).value()

    def doll(mut self, at: Vec3f, bone: Optional[RagdollBone], hidden: Bool = False) raises -> Tuple[Entity, Entity]:
        return _doll(self.world, self.root, at, bone, hidden)

    def start(mut self) raises:
        _ = scene_step_simulation(self.world, 0.0, 1, None, False)
        assert_true(sim_build_physics(self.physics, self.world, _test_alloc, _test_free))

    def tick(mut self):
        """As `sim_tick`, without a project."""
        _ = sim_step_physics_with_audio(
            self.world, self.physics, self.audio, UInt64(Int(self.scratch)), SCRATCH, FIXED_DT)
        sim_mark_synced_positions(self.world, self.physics)
        _ = scene_step_simulation(self.world, FIXED_DT, 1, None, False)
        sim_sync_skins(self.world, self.skin, self.blend, self.physics)

    def push(mut self, limb: Entity):
        physics_apply_impulse(self.physics, sim_body_of(self.physics, limb), Vec3f(1.5, 0.0, 0.5))

    def body(self, entity: Entity) -> Tuple[Vec3f, Quat]:
        var b = body_handle_index(sim_body_of(self.physics, entity))
        return (load_vec3(self.physics, self.physics.off_px, self.physics.off_py, self.physics.off_pz, b), body_quat(self.physics, b))

    def rows(self) -> Array[Float32, 24]:
        return _rows(self.state)

    def owners(self) -> Int:
        return _owners(self.skin)

    def close(deinit self):
        skin_runtime_release(self.skin, self.frame, _test_free)
        physics_world_destroy(self.physics, _test_free)
        sim_world_destroy(self.world, _test_free)
        _test_free(self.scratch, SCRATCH)
        _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=self.tbl), 64)
        _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=self.io), 48)
        _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=self.state), UInt64(STATE_BYTES))


def _limb_bone(weight: Float32) -> RagdollBone:
    """Joint 1, at the lower end of the limb. Without a turn all four parts are zeros."""
    return RagdollBone(1, 0.0, -0.5, 0.0, 0.0, 0.0, 0.0, 0.0, weight)


def _near(a: Vec3f, b: Vec3f, what: String) raises:
    assert_true(a.distance(b) < 2e-4, String(what, " is off by ", a.distance(b)))


def _check_on_body(rows: Array[Float32, 24], at: Vec3f, turn: Quat, pos: Vec3f, rot: Quat) raises:
    """Joint 1, and a point 1 m along it, as an object that stands at `at` shows them, against those of the body."""
    for length in [Float32(0.0), Float32(1.0)]:
        var y = 1.0 + length  # In the bind pose
        var shown = Vec3f(rows[13] * y + rows[15], rows[17] * y + rows[19], rows[21] * y + rows[23])
        _near(at + turn.rotate_vec3(shown), pos + rot.rotate_vec3(Vec3f(0.0, length - 0.5, 0.0)), "the bone")


def _check_lands(stage: Stage, body: Entity, limb: Entity) raises:
    var f = ecs_frame(stage.world.raw(), body.raw())
    var b = stage.body(limb)
    _check_on_body(stage.rows(), f.at, f.turn, b[0], b[1])


def test_bones_land_on_their_bodies() raises:
    var stage = Stage()
    var doll = stage.doll(Vec3f(0.0, 3.0, 0.0), _limb_bone(1.0))
    stage.start()
    stage.push(doll[1])
    for _ in range(40):
        stage.tick()
        assert_equal(skin_runtime_tick(stage.skin, stage.frame, FIXED_DT), 1)
        _check_lands(stage, doll[0], doll[1])
    assert_true(abs(stage.body(doll[1])[1].w) < 0.995)  # It did turn.
    stage^.close()


def test_weight_0_keeps_the_clip_bit_for_bit() raises:
    var nan = Float32(0.0) / Float32(0.0)
    var bones: List[Optional[RagdollBone]] = [None, _limb_bone(0.0), _limb_bone(nan)]
    var first = Array[Float32, 24](fill=0.0)
    for k in range(len(bones)):
        var stage = Stage()
        var doll = stage.doll(Vec3f(0.0, 3.0, 0.0), bones[k])
        stage.start()
        stage.push(doll[1])
        for _ in range(20):
            stage.tick()
            _ = skin_runtime_tick(stage.skin, stage.frame, FIXED_DT)
        assert_equal(stage.owners(), 0)
        var rows = stage.rows()
        if k == 0: first = rows.copy()
        for i in range(24): assert_equal(rows[i], first[i], String("bone ", k, " row ", i))
        stage^.close()


def test_a_frame_halfway_between_two_ticks() raises:
    var stage = Stage()
    var doll = stage.doll(Vec3f(0.0, 3.0, 0.0), _limb_bone(1.0))
    stage.start()
    stage.push(doll[1])
    for _ in range(20): stage.tick()
    var f0 = ecs_frame(stage.world.raw(), doll[0].raw()); var b0 = stage.body(doll[1])
    stage.tick()
    var f1 = ecs_frame(stage.world.raw(), doll[0].raw()); var b1 = stage.body(doll[1])
    assert_true(b0[0].distance(b1[0]) > 0.01)
    assert_equal(skin_runtime_show(stage.skin, stage.frame, 0.5), 1)
    _check_on_body(
        stage.rows(), f0.at.lerp(f1.at, 0.5), f0.turn.slerp(f1.turn, 0.5), b0[0].lerp(b1[0], 0.5), b0[1].slerp(b1[1], 0.5))
    assert_equal(skin_runtime_show(stage.skin, stage.frame, 1.0), 1)
    _check_lands(stage, doll[0], doll[1])
    stage^.close()


def test_a_copy_falls_and_comes_to_rest() raises:
    var stage = Stage()
    var template = stage.doll(Vec3f(0.0, 3.0, 0.0), _limb_bone(1.0), hidden=True)
    var role = StaticString("doll")
    assert_true(ecs_bind_role(
        stage.world, _test_alloc, _test_free, ecs_role_hash_bytes(role.unsafe_ptr(), role.byte_length()), template[0].raw()))
    stage.start()
    var body = sim_spawn(stage.world, "doll", Vec3f(5.0, 1.0, 0.0), 0.7).value()
    var limb = Entity.INVALID
    var bones = stage.world.query[Read[RagdollBone]]()
    for row in bones.read_iter(stage.world): limb = row.entity()
    assert_true(limb.is_valid() and limb != template[1])
    _ = scene_step_simulation(stage.world, 0.0, 1, None, False)
    stage.tick()
    assert_equal(sim_body_of(stage.physics, template[1]), INVALID_BODY)
    stage.push(limb)
    for _ in range(600): stage.tick()
    var before = stage.body(limb)
    for _ in range(60): stage.tick()
    var after = stage.body(limb)
    _ = skin_runtime_tick(stage.skin, stage.frame, FIXED_DT)
    assert_true(after[0].y < 0.6, String("the limb rests at ", after[0].y))
    assert_true(before[0].distance(after[0]) < 1e-3)
    _check_lands(stage, body, limb)
    stage^.close()


def test_a_limb_that_goes_away_leaves_its_bone_to_the_clip() raises:
    var stage = Stage()
    var doll = stage.doll(Vec3f(0.0, 3.0, 0.0), _limb_bone(1.0))
    stage.start()
    stage.push(doll[1])
    for _ in range(20):
        stage.tick()
        _ = skin_runtime_tick(stage.skin, stage.frame, FIXED_DT)
    assert_equal(stage.owners(), 1)
    assert_true(stage.world.despawn(doll[1]))
    stage.tick()
    assert_equal(stage.owners(), 0)
    assert_equal(skin_runtime_show(stage.skin, stage.frame, 1.0), 1)
    var pose = PoseBuffer(0)
    assert_true(skin_runtime_sample_pose(stage.skin, 0, pose))
    var turn = pose.get_bone(1).rot
    assert_almost_equal(stage.rows()[16], 2.0 * turn.z * turn.w, atol=1e-5)
    assert_almost_equal(stage.rows()[18], Float32(0.0), atol=1e-6)
    stage^.close()


def test_the_17th_ragdoll_stays_on_its_clip() raises:
    var stage = Stage()
    var half = Float32(0.70710678)
    var bone = RagdollBone(1, 0.0, -0.5, 0.0, 0.0, 0.0, half, half, 1.0)  # A quarter turn about Z
    var bodies = List[Entity]()
    for i in range(SKIN_RAGDOLL_CAPACITY + 1):
        bodies.append(stage.doll(Vec3f(3.0 * Float32(i), 3.0, 0.0), bone)[0])
    stage.start()
    for round in range(2):
        for _ in range(2): stage.tick()
        _ = skin_runtime_show(stage.skin, stage.frame, 1.0)  # The clip stays at its start, where it turns nothing.
        var turned = 0
        for pose in range(16 + SKIN_RAGDOLL_CAPACITY):
            if pose == 0 or pose >= 16: turned += Int(_f32p(stage.state, OFF_TILT)[unsafe_offset=pose] > 0.9)
        assert_equal((turned, stage.owners()), (SKIN_RAGDOLL_CAPACITY, SKIN_RAGDOLL_CAPACITY))
        if round == 0:  # The last one takes the place of one that goes away.
            var taken = Entity.from_raw(skin_runtime_ragdolls(stage.skin)[3].owner)
            assert_equal(stage.world.despawn_recursive(taken), 2)
            for pose in range(80): _f32p(stage.state, OFF_TILT)[unsafe_offset=pose] = 0.0
    assert_equal(len(bodies), SKIN_RAGDOLL_CAPACITY + 1)
    stage^.close()


def test_unbound_hull_and_dead_pose_are_skipped() raises:
    var stage = Stage()
    var doll = stage.doll(Vec3f(0.0, 3.0, 0.0), _limb_bone(1.0))
    stage.start()
    var at = Vec3f(0.0, 0.0, 0.0)
    var yaw = Float32(0.0)
    assert_true(sim_ragdoll_pose(stage.world, doll[0], at, yaw))
    var limb_body = body_handle_index(sim_body_of(stage.physics, doll[1]))
    stage.physics.u32_col(stage.physics.off_shape)[unsafe_offset=limb_body] = SHAPE_HULL
    stage.physics.u64_col(stage.physics.off_hull)[unsafe_offset=limb_body] = 0
    sim_sync_skins(stage.world, stage.skin, stage.blend, stage.physics)
    assert_equal(stage.owners(), 0)
    assert_true(stage.world.despawn(doll[1]))
    assert_true(not sim_ragdoll_pose(stage.world, doll[1], at, yaw))
    stage^.close()


def test_an_heir_goes_on_from_the_pose_of_the_dead() raises:
    for handed in [True, False]:
        var stage = Stage()
        var foe = stage.doll(Vec3f(0.0, 3.0, 0.0), None)[0]
        stage.start()
        for _ in range(30):
            stage.tick()
            _ = skin_runtime_tick(stage.skin, stage.frame, FIXED_DT)
        var pose = skin_runtime_pose(stage.skin, foe.raw())
        var before = _f32p(stage.state, OFF_TILT)[unsafe_offset=pose]
        assert_true(before > 0.3)

        var heir = stage.doll(Vec3f(0.0, 3.0, 0.0), None)[0]
        var animator = SceneAnimator.default(0)
        animator.clip_index = 1  # It turns the joint the other way.
        assert_true(stage.world.insert(heir, animator))
        if handed: assert_true(sim_hand_pose(stage.world, foe, heir))
        assert_equal(stage.world.despawn_recursive(foe), 2)
        stage.tick()
        _ = skin_runtime_show(stage.skin, stage.frame, 1.0)
        pose = skin_runtime_pose(stage.skin, heir.raw())
        var after = _f32p(stage.state, OFF_TILT)[unsafe_offset=pose]
        assert_almost_equal(after, before if handed else Float32(0.0), atol=0.02)
        for _ in range(30):
            stage.tick()
            _ = skin_runtime_tick(stage.skin, stage.frame, FIXED_DT)
        assert_true(_f32p(stage.state, OFF_TILT)[unsafe_offset=pose] < -0.3)  # It plays its own clip.

        for _ in range(4): assert_true(sim_hand_pose(stage.world, foe, heir))
        assert_false(sim_hand_pose(stage.world, foe, heir))
        stage.tick()
        assert_true(sim_hand_pose(stage.world, foe, heir))
        stage^.close()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
