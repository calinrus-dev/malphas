"""Standalone isolated test & 10k-body stress gate for malphas_physics (math + physics only)."""
from std.benchmark import keep
from std.memory import OpaquePointer

from std.ffi import external_call
from std.math import atan2, sqrt
from std.sys import size_of
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true, TestSuite
from math.vec import HALF_PI, QUARTER_PI, Vec3f
from math.xform import Quat
from physics import (
    INVALID_BODY,
    BodyDesc,
    JOINT_DISTANCE,
    JOINT_FIXED,
    JOINT_HINGE,
    PHYS_EVENT_COLLISION,
    PHYS_EVENT_TRIGGER,
    SHAPE_BOX,
    SHAPE_CAPSULE,
    SHAPE_PLANE,
    SHAPE_SPHERE,
    BodyKind,
    ShapeKind,
    JointKind,
    PhysicsEventKind,
    SphereShape,
    BoxShape,
    CapsuleShape,
    PlaneShape,
    ColliderShape,
    collider_shape_kind,
    compute_shape_inv_inertia,
    shape_world_aabb_extents,
    physics_sync_from_spans,
    physics_sync_to_spans,
    body_kind_from_u32,
    body_kind_to_u32,
    compute_local_inv_inertia,
    shape_kind_from_u32,
    shape_kind_to_u32,
    PhysicsFixedStepper,
    PhysicsJointBank,
    PhysicsWorld,
    TriMeshTriangle,
    body_handle_index,
    physics_apply_angular_impulse,
    physics_apply_impulse,
    physics_apply_impulse_at_point,
    physics_collect_events,
    physics_despawn_body,
    physics_get_angular_velocity,
    physics_get_orientation,
    physics_get_position,
    physics_get_velocity,
    physics_is_alive,
    physics_is_sleeping,
    physics_joint_add,
    physics_joint_bank_destroy,
    physics_joint_bank_init,
    physics_overlap_sphere,
    physics_raycast,
    physics_set_angular_velocity,
    physics_set_orientation,
    physics_set_position,
    physics_set_trigger,
    physics_set_velocity,
    physics_solve_joints,
    physics_spawn_body,
    physics_spherecast,
    physics_step,
    physics_step_fixed,
    physics_stepper_destroy,
    physics_stepper_init,
    physics_stepper_interp_pos,
    physics_sync_from_soa,
    physics_sync_to_soa,
    physics_trimesh_raycast,
    physics_trimesh_resolve_sphere,
    physics_world_destroy,
    physics_world_init,
    verify_constraint_layouts,
    verify_physics_layouts,
    world_inv_inertia_mul,
)
from physics.spatial import (
    Aabb32,
    INVALID_SPATIAL_SLOT,
    SpatialGrid,
    spatial_destroy,
    spatial_init,
    spatial_insert_entity,
    spatial_query_aabb_simd,
    spatial_query_sphere_simd,
    spatial_remove_entity,
    spatial_update_entity,
    verify_spatial_layouts,
)


def _test_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(max(align_bytes, UInt32(64))), Int((size_bytes + 63) & ~63))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def _test_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C") -> None:
    _ = size_bytes
    external_call["free", NoneType](ptr)


def test_gravity_bounce_stacking_and_sleep_zero_write() raises:
    verify_physics_layouts()
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 256), Int32(0))

    var floor_h = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.3, 0.7))
    assert_true(floor_h != INVALID_BODY)

    var s1 = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0.0, 3.0, 0.0), 0.5, 1.0, 0.4, 0.6, 101))
    var b1 = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(2.0, 1.0, 0.0), Vec3f(0.5, 0.5, 0.5), 2.0, 0.0, 0.8, 102))
    var b2 = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(2.0, 2.2, 0.0), Vec3f(0.5, 0.5, 0.5), 1.0, 0.0, 0.8, 103))
    var cap = physics_spawn_body(w, BodyDesc.dynamic_capsule(Vec3f(-2.0, 2.0, 0.0), 0.4, 0.6, 1.5, 0.1, 0.7, 104))

    for _ in range(240):
        physics_step(w, Float32(1.0 / 60.0))

    # All bodies settle onto y=0 floor (sphere y~=0.5, box1 y~=0.5, box2 stacked y~=1.5, capsule y~=1.0)
    var p_s1 = physics_get_position(w, s1)
    var p_b1 = physics_get_position(w, b1)
    var p_b2 = physics_get_position(w, b2)
    var p_cap = physics_get_position(w, cap)
    assert_almost_equal(p_s1.y, Float32(0.5), atol=0.05)
    assert_almost_equal(p_b1.y, Float32(0.5), atol=0.05)
    assert_almost_equal(p_b2.y, Float32(1.5), atol=0.08)
    assert_almost_equal(p_cap.y, Float32(1.0), atol=0.06)

    # Bodies should have entered sleeping island
    assert_true(physics_is_sleeping(w, s1))
    assert_true(physics_is_sleeping(w, b1))
    assert_true(physics_is_sleeping(w, b2))
    assert_true(physics_is_sleeping(w, cap))

    # The first sync after falling asleep delivers the resting poses. Later ones write nothing.
    var handles: List[UInt64] = [s1, b1, b2, cap]
    var px: List[Float32] = [0.0, 0.0, 0.0, 0.0]
    var py: List[Float32] = [0.0, 0.0, 0.0, 0.0]
    var pz: List[Float32] = [0.0, 0.0, 0.0, 0.0]
    var dirty: List[UInt64] = [0]
    for expected in [4, 0]:
        var written_sleep = physics_sync_to_soa(
            w,
            Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(handles.unsafe_ptr())),
            Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(px.unsafe_ptr())),
            Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(py.unsafe_ptr())),
            Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pz.unsafe_ptr())),
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dirty.unsafe_ptr())),
            4,
        )
        assert_equal(written_sleep, expected)
        assert_equal(py[2], p_b2.y)

    # Impulse wakes sphere and writes exactly 1 body back
    physics_apply_impulse(w, s1, Vec3f(3.0, 4.0, 0.0))
    assert_false(physics_is_sleeping(w, s1))
    physics_step(w, Float32(1.0 / 60.0))
    var written_awake = physics_sync_to_soa(
        w,
        Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(handles.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(px.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(py.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pz.unsafe_ptr())),
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dirty.unsafe_ptr())),
        4,
    )
    assert_equal(written_awake, 1)
    assert_true(px[0] > 0.01 and py[0] > 0.5)
    keep(handles); keep(px); keep(py); keep(pz); keep(dirty)

    # Generational ABA safety on despawn
    assert_true(physics_despawn_body(w, cap))
    assert_false(physics_is_alive(w, cap))
    var cap2 = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(-2.0, 2.0, 0.0), 0.5))
    assert_true(physics_is_alive(w, cap2))
    assert_false(physics_is_alive(w, cap))

    physics_world_destroy(w, _test_free)


def test_wide_floor_and_regular_contacts() raises:
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 64), Int32(0))
    w.gravity_y = 0
    var small = Vec3f(0.5, 0.5, 0.5)
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0, 0, 0), Vec3f(12, 0.5, 12)))
    # Both ends of the floor contact a box. A third sits beyond its edge.
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(-11, 0.95, -11), small))
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(11, 0.95, 0), small))
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(13, 0.95, 0), small))
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(64, 0, 0), small))
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(64, 0.95, 0), small))
    physics_step(w, 1.0 / 60.0)
    # A face contact has four points
    assert_equal(w.stats.contact_count, UInt32(12))
    for i in range(12):
        var k = i // 4
        var c = w.contacts_ptr()[unsafe_offset=i]
        assert_equal(c.body_a, UInt32(k + 1 if k < 2 else 5))
        assert_equal(c.body_b, UInt32(0 if k < 2 else 4))
    physics_world_destroy(w, _test_free)


def test_wide_dynamic_pairs_in_both_orders() raises:
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 64), Int32(0))
    w.gravity_y = 0
    var large = Vec3f(12, 0.5, 1)
    var small = Vec3f(0.5, 0.5, 0.5)
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(11, 0.95, 0), small))
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0, 0, 0), large))
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0, 10, 0), large))
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(11, 10.95, 0), small))
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0, 20, 0), large))
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(22, 20.95, 0), large))
    physics_step(w, 1.0 / 60.0)
    assert_equal(w.stats.contact_count, UInt32(12))
    for i in range(12):
        var c = w.contacts_ptr()[unsafe_offset=i]
        assert_equal(c.body_a, UInt32(i // 4 * 2))
        assert_equal(c.body_b, UInt32(i // 4 * 2 + 1))
    physics_world_destroy(w, _test_free)


def test_wide_body_wakes_and_its_slot_is_reused() raises:
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 64), Int32(0))
    w.gravity_y = 0
    var slab = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0, 0, 0), Vec3f(12, 0.5, 1)))
    for _ in range(120):
        physics_step(w, 1.0 / 60.0)
    assert_true(physics_is_sleeping(w, slab))
    _ = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(11, 0.95, 0), 0.5))
    physics_step(w, 1.0 / 60.0)
    assert_equal(w.stats.contact_count, UInt32(1))
    assert_false(physics_is_sleeping(w, slab))

    assert_true(physics_despawn_body(w, slab))
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(11, 0, 0), Vec3f(0.5, 0.5, 0.5)))
    physics_step(w, 1.0 / 60.0)
    assert_equal(w.stats.contact_count, UInt32(1))
    assert_equal(w.stats.broadphase_pairs, UInt32(1))
    physics_world_destroy(w, _test_free)


def test_many_large_boxes_keep_late_bodies() raises:
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 64), Int32(0))
    w.gravity_y = 0
    for i in range(18):
        var center = Vec3f(Float32(i * 16), 0, 0)
        _ = physics_spawn_body(w, BodyDesc.static_box(center, Vec3f(3.25, 3.25, 3.25)))
    _ = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(256, 6.25, 0), Vec3f(3.25, 3.25, 3.25)))
    _ = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(272, 3.5, 0), 0.5))
    physics_step(w, 1.0 / 60.0)
    # Four points for the box, one for the sphere
    assert_equal(w.stats.contact_count, UInt32(5))
    for i in range(5):
        var c = w.contacts_ptr()[unsafe_offset=i]
        assert_equal(c.body_a, UInt32(18 + i // 4))
        assert_equal(c.body_b, UInt32(16 + i // 4))
    physics_world_destroy(w, _test_free)


def test_raycast_overlap_and_10k_sleeping_scale() raises:
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 10240), Int32(0))

    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0)))
    var target = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0.0, 2.0, -5.0), Vec3f(1.0, 1.0, 1.0), 0.2, 0.5, 777))
    var hit = physics_raycast(w, Vec3f(0.0, 2.0, 0.0), Vec3f(0.0, 0.0, -1.0), 20.0)
    assert_equal(hit.hit, UInt32(1))
    assert_equal(hit.body_handle, target)
    assert_equal(hit.user_entity_id, UInt64(777))
    assert_almost_equal(hit.distance, Float32(4.0), atol=1e-4)
    assert_almost_equal(hit.normal.z, Float32(1.0), atol=1e-4)

    var out_ov: List[UInt64] = [0, 0, 0, 0]
    var n_ov = physics_overlap_sphere(
        w,
        Vec3f(0.0, 2.0, -4.5),
        1.0,
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_ov.unsafe_ptr())),
        4,
    )
    assert_equal(n_ov, 1)
    assert_equal(out_ov[0], target)
    keep(out_ov)

    # 10,000 dynamic bodies bulk spawn + step + sync benchmark gate
    var count = 10000
    var handles = List[UInt64](capacity=count)
    var px = List[Float32](capacity=count)
    var py = List[Float32](capacity=count)
    var pz = List[Float32](capacity=count)
    var dirty = List[UInt64](capacity=(count + 63) // 64)
    for _ in range((count + 63) // 64):
        dirty.append(0)
    for i in range(count):
        var gx = Float32(i % 100) * 3.0
        var gz = Float32(i // 100) * 3.0
        handles.append(physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(gx, 0.5, gz), 0.5, 1.0, 0.0, 0.8)))
        px.append(gx); py.append(0.5); pz.append(gz)

    # Step 40 frames until all 10,000 resting spheres fall asleep cleanly
    for _ in range(40):
        physics_step(w, Float32(1.0 / 60.0))

    assert_equal(w.stats.sleeping_count, UInt32(count))
    assert_equal(w.stats.active_dynamic, UInt32(0))
    for expected in [count, 0]:
        var sync_sleep = physics_sync_to_soa(
            w,
            Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(handles.unsafe_ptr())),
            Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(px.unsafe_ptr())),
            Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(py.unsafe_ptr())),
            Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pz.unsafe_ptr())),
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dirty.unsafe_ptr())),
            count,
        )
        assert_equal(sync_sleep, expected)

    # Dirty-push 3 bodies from caller SoA -> wakes exactly those 3
    for i in range(len(dirty)):
        dirty[i] = 0
    dirty[0] = UInt64(0b1011)
    py[0] = 2.0; py[1] = 2.0; py[3] = 2.0
    var pushed = physics_sync_from_soa(
        w,
        Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(handles.unsafe_ptr())),
        Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(px.unsafe_ptr())),
        Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(py.unsafe_ptr())),
        Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(pz.unsafe_ptr())),
        Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(dirty.unsafe_ptr())),
        count,
    )
    assert_equal(pushed, 3)
    keep(handles); keep(px); keep(py); keep(pz); keep(dirty)
    assert_true(body_kind_from_u32(body_kind_to_u32(BodyKind.dynamic)) == BodyKind.dynamic)
    assert_true(shape_kind_from_u32(shape_kind_to_u32(ShapeKind.capsule)) == ShapeKind.capsule)
    physics_step(w, Float32(1.0 / 60.0))
    assert_equal(w.stats.active_dynamic, UInt32(3))

    physics_world_destroy(w, _test_free)


def test_trigger_pairs_emit_once_without_stopping_fall() raises:
    var box = BodyDesc.kinematic_box(Vec3f(0, -0.5, 0), Vec3f(1, 0.5, 1), 0, 0.5, 10)
    var plane = BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0), 0, 0.5, 10)
    for floor in [box, plane]:
        var is_plane = floor.shape_kind == SHAPE_PLANE
        var x = Float32(5) if is_plane else Float32(0)
        var sphere = BodyDesc.dynamic_sphere(Vec3f(x, 0.51, 0), 0.5, 1, 0, 0.5, 11)
        sphere.vel.y = -2
        for floor_trigger in [True, False]:
            for ball_trigger in [False, True]:
                var w = PhysicsWorld.empty()
                assert_equal(physics_world_init(w, _test_alloc, 64), Int32(0))
                var bank = PhysicsJointBank.empty()
                assert_equal(physics_joint_bank_init(bank, _test_alloc, 16, 16), Int32(0))
                var ground = physics_spawn_body(w, floor)
                var ball = physics_spawn_body(w, sphere)
                assert_true(physics_set_trigger(w, ground, floor_trigger))
                assert_true(physics_set_trigger(w, ball, ball_trigger))
                var trigger = floor_trigger or ball_trigger

                physics_step(w, 1.0 / 60.0)
                assert_equal(physics_collect_events(w, bank), 1)
                var event = bank.events()[unsafe_offset=0]
                assert_equal(event.kind, PHYS_EVENT_TRIGGER if trigger else PHYS_EVENT_COLLISION)
                assert_equal(min(event.entity_a, event.entity_b), UInt64(10))
                assert_equal(max(event.entity_a, event.entity_b), UInt64(11))
                assert_equal(event.impulse == 0, trigger)
                var vy = Float32(-2.16170) if trigger else Float32(0)
                assert_almost_equal(physics_get_velocity(w, ball).y, vy, atol=0.001)
                for _ in range(59):
                    physics_step(w, 1.0 / 60.0)
                    if trigger and not is_plane:
                        var overlaps = physics_get_position(w, ball).y >= -1.5
                        assert_equal(physics_collect_events(w, bank), 1 if overlaps else 0)
                var y = physics_get_position(w, ball).y
                if trigger:
                    # v' = -g - c v from y = 0.51, v = -2 with c = 0.05, after 1 s
                    assert_almost_equal(y, Float32(-6.26509), atol=1e-4)
                else:
                    assert_almost_equal(y, Float32(0.5), atol=0.05)
                physics_joint_bank_destroy(bank, _test_free)
                physics_world_destroy(w, _test_free)


def test_joints_triggers_fixed_stepper_spherecast_and_trimesh() raises:
    verify_constraint_layouts()
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 128), Int32(0))
    var bank = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(bank, _test_alloc, 64, 128), Int32(0))
    var stepper = PhysicsFixedStepper.empty()
    assert_equal(physics_stepper_init(stepper, _test_alloc, 128, Float32(1.0 / 60.0), 4), Int32(0))

    # 1. Fixed + Distance joints hold tethered dynamic body near rest_length=2.0 below static anchor
    var anchor = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0.0, 6.0, 0.0), Vec3f(0.2, 0.2, 0.2), 0.1, 0.5, 100))
    var bob = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0.0, 4.0, 0.0), 0.35, 1.0, 0.1, 0.5, 101))
    var j_idx = physics_joint_add(bank, JOINT_DISTANCE, anchor, bob, Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0), 2.0, 0.92, 0.3)
    assert_true(j_idx >= 0)

    # 2. Trigger volume detects overlapping kinematic/dynamic body and emits PHYS_EVENT_TRIGGER
    var trig = physics_spawn_body(w, BodyDesc.kinematic_box(Vec3f(0.0, 3.8, 0.0), Vec3f(1.5, 1.5, 1.5), 0.0, 0.0, 200))
    assert_true(physics_set_trigger(w, trig, True))

    # Run deterministic fixed-timestep accumulator (30 frames @ 120Hz -> 15 fixed 60Hz substeps + smooth alpha)
    var total_sub = 0
    for _ in range(30):
        total_sub += physics_step_fixed(w, stepper, bank, Float32(1.0 / 120.0))
    assert_true(total_sub >= 14 and total_sub <= 16)
    var bpos = physics_get_position(w, bob)
    var ipos = physics_stepper_interp_pos(w, stepper, body_handle_index(bob))
    var dist_from_anchor = abs(6.0 - bpos.y)
    assert_true(dist_from_anchor > 1.75 and dist_from_anchor < 2.45)
    assert_true(abs(ipos.y - bpos.y) < 0.25)

    # Verify trigger event emitted for entity 200 <-> 101
    var saw_trigger = False
    for ei in range(bank.event_count):
        var ev = bank.events()[unsafe_offset=ei]
        if ev.kind == PHYS_EVENT_TRIGGER and ((ev.entity_a == 200 and ev.entity_b == 101) or (ev.entity_a == 101 and ev.entity_b == 200)):
            saw_trigger = True
    assert_true(saw_trigger)

    # 3. Swept SphereCast catches target that a thin ray beside it would miss
    var target = physics_spawn_body(w, BodyDesc.static_box(Vec3f(5.0, 1.0, 0.0), Vec3f(0.5, 0.5, 0.5), 0.2, 0.5, 300))
    assert_true(physics_is_alive(w, target))
    var sc_hit = physics_spherecast(w, Vec3f(5.0, 1.8, -5.0), Vec3f(0.0, 0.0, 1.0), 0.45, 20.0)
    assert_equal(sc_hit.hit, UInt32(1))
    assert_equal(sc_hit.user_entity_id, UInt64(300))

    # 4. Möller-Trumbore TriMesh raycast + closest-point sphere penetration resolution
    var tris = List[TriMeshTriangle](capacity=2)
    tris.append(TriMeshTriangle(Vec3f(-4.0, 0.0, -4.0), Vec3f(4.0, 0.0, -4.0), Vec3f(4.0, 0.0, 4.0)))
    tris.append(TriMeshTriangle(Vec3f(-4.0, 0.0, -4.0), Vec3f(4.0, 0.0, 4.0), Vec3f(-4.0, 0.0, 4.0)))
    var tp = Pointer[TriMeshTriangle, ImmAnyOrigin](unsafe_from_address=Int(tris.unsafe_ptr()))
    var thit = physics_trimesh_raycast(tp, 2, Vec3f(0.5, 3.0, 0.5), Vec3f(0.0, -1.0, 0.0), 10.0)
    assert_equal(thit.hit, UInt32(1))
    assert_almost_equal(thit.distance, Float32(3.0), atol=1e-4)
    assert_almost_equal(thit.normal.y, Float32(1.0), atol=1e-4)

    var sph_c = Vec3f(0.5, 0.2, 0.5)
    var resolved = physics_trimesh_resolve_sphere(tp, 2, sph_c, Float32(0.5))
    assert_true(resolved >= 1)
    assert_almost_equal(sph_c.y, Float32(0.5), atol=1e-4)
    _ = tris[0]

    physics_stepper_destroy(stepper, _test_free)
    physics_joint_bank_destroy(bank, _test_free)
    physics_world_destroy(w, _test_free)


def _sphere_impact_world() raises -> PhysicsWorld:
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 16), Int32(0))
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0), 0, 0.7, 1))
    var sphere = BodyDesc.dynamic_sphere(Vec3f(0, 0.51, 0), 0.5, 1, 0, 0.5, 2)
    sphere.vel = Vec3f(0, -2, 0)
    _ = physics_spawn_body(w, sphere)
    return w^


def test_fixed_step_events() raises:
    from physics import PhysicsEvent

    var dt = Float32(1.0 / 60.0)
    var stepper = PhysicsFixedStepper.empty()
    assert_equal(physics_stepper_init(stepper, _test_alloc, 16, dt, 4), Int32(0))
    var bank = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(bank, _test_alloc, 16, 16), Int32(0))
    var w = _sphere_impact_world()
    var expected = List[PhysicsEvent]()
    for _ in range(2):
        assert_equal(physics_step_fixed(w, stepper, bank, dt), 1)
        assert_equal(bank.event_count, 1)
        assert_equal(bank.events()[].kind, PHYS_EVENT_COLLISION)
        expected.append(bank.events()[])
    assert_true(expected[0].impulse != expected[1].impulse)
    physics_world_destroy(w, _test_free)

    for cap in range(2, 0, -1):
        w = _sphere_impact_world()
        bank.event_cap = cap
        assert_equal(physics_step_fixed(w, stepper, bank, 2 * dt), 2)
        assert_equal(bank.event_count, cap)
        # Compare each complete 64-byte event, including its position in the sequence.
        var actual = bank.events().unsafe_bitcast[UInt64]()
        var reference = expected.unsafe_ptr().unsafe_bitcast[UInt64]()
        for i in range(cap * 8):
            assert_equal(actual[unsafe_offset=i], reference[unsafe_offset=i])
        assert_equal(physics_collect_events(w, bank), 1)
        assert_equal(bank.events()[].impulse, expected[1].impulse)
        physics_world_destroy(w, _test_free)

    w = _sphere_impact_world()
    assert_equal(physics_step_fixed(w, stepper, bank, dt), 1)
    assert_equal(bank.event_count, 1)
    assert_equal(physics_step_fixed(w, stepper, bank, dt / 2), 0)
    assert_equal(bank.event_count, 0)
    physics_world_destroy(w, _test_free)
    physics_joint_bank_destroy(bank, _test_free)
    physics_stepper_destroy(stepper, _test_free)


def test_ccd_sweep_and_character_controller() raises:
    from physics import (
        CharacterConfig,
        CharacterState,
        physics_move_character,
        physics_sweep_sphere,
        physics_world_init_in_buffer,
        physics_world_required_bytes,
    )

    var nbytes = physics_world_required_bytes(64)
    var buf = List[UInt8](length=Int(nbytes), fill=UInt8(0))
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init_in_buffer(w, Int(buf.unsafe_ptr()), nbytes, 64), Int32(0))

    # Ground plane at y=0, thin wall at z=5 (thickness 0.2), and 0.22m step at x=2
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.0, 0.8, 1))
    var wall = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0.0, 2.0, 5.0), Vec3f(5.0, 2.0, 0.1), 0.0, 0.5, 2))
    _ = physics_spawn_body(w, BodyDesc.static_box(Vec3f(3.0, 0.11, 0.0), Vec3f(1.0, 0.11, 2.0), 0.0, 0.8, 3))

    # 1. CCD anti-tunneling: fast 100m sweep catches the thin 0.2m wall cleanly
    var sweep = physics_sweep_sphere(w, Vec3f(0.0, 1.0, 0.0), Vec3f(0.0, 1.0, 100.0), Float32(0.25))
    assert_equal(sweep.hit, UInt32(1))
    assert_equal(sweep.body, wall)
    assert_true(sweep.toi > Float32(0.04) and sweep.toi < Float32(0.055))
    assert_almost_equal(sweep.normal.z, Float32(-1.0), atol=1e-4)

    # 2. Character controller: lands on ground, slides along wall, and steps up 0.22m ledge
    var cfg = CharacterConfig.humanoid()
    var ch = CharacterState.at(Vec3f(0.0, 1.2, 0.0))
    physics_move_character(w, cfg, ch, Vec3f(0.0, -0.5, 0.0))
    assert_equal(ch.grounded, UInt32(1))
    assert_almost_equal(ch.position.y, Float32(cfg.half_height + cfg.radius + cfg.skin_width), atol=0.05)

    # Walk into the 0.22m step (+X) -> auto-step climbs smoothly onto y ~= 0.22 + 0.9
    var y_before = ch.position.y
    physics_move_character(w, cfg, ch, Vec3f(2.4, 0.0, 0.0))
    assert_equal(ch.grounded, UInt32(1))
    assert_true(ch.position.x > Float32(1.9))
    assert_true(ch.position.y > y_before + Float32(0.15))
    _ = buf[0]


def test_full_collider_geometry_sweeps_raycast_overlap_and_character() raises:
    from physics import (
        CharacterConfig,
        CharacterState,
        physics_move_character,
        physics_sweep_sphere,
    )

    # 1. Sphere sweep (r=0.1) from X=-2..2 at Z=0 across capsule (r=0.5, half_h=1.0) at origin:
    #    both Y=0 and Y=0.8 must hit at t = 0.35 +- 0.001, and X ray at Y=1.4, Z=0.4 must miss cap.
    var w_cap = PhysicsWorld.empty()
    assert_equal(physics_world_init(w_cap, _test_alloc, 16), Int32(0))
    var cap = physics_spawn_body(w_cap, BodyDesc.static_capsule(Vec3f(0.0, 0.0, 0.0), 0.5, 1.0))
    var sw0 = physics_sweep_sphere(w_cap, Vec3f(-2.0, 0.0, 0.0), Vec3f(2.0, 0.0, 0.0), Float32(0.1))
    assert_equal(sw0.hit, UInt32(1))
    assert_equal(sw0.body, cap)
    assert_almost_equal(sw0.toi, Float32(0.35), atol=0.001)

    var sw8 = physics_sweep_sphere(w_cap, Vec3f(-2.0, 0.8, 0.0), Vec3f(2.0, 0.8, 0.0), Float32(0.1))
    assert_equal(sw8.hit, UInt32(1))
    assert_equal(sw8.body, cap)
    assert_almost_equal(sw8.toi, Float32(0.35), atol=0.001)

    var cap_ray = physics_raycast(w_cap, Vec3f(-2.0, 1.4, 0.4), Vec3f(1.0, 0.0, 0.0), Float32(4.0))
    assert_equal(cap_ray.hit, UInt32(0))
    physics_world_destroy(w_cap, _test_free)

    # 2a. Humanoid moving from (-2, 0, 0) by (4, 0, 0) toward waist-high bar (0.2, 0.1, 1): X <= -0.55
    var w_bar = PhysicsWorld.empty()
    assert_equal(physics_world_init(w_bar, _test_alloc, 16), Int32(0))
    _ = physics_spawn_body(w_bar, BodyDesc.static_box(Vec3f(0.0, 0.0, 0.0), Vec3f(0.2, 0.1, 1.0)))
    var cfg = CharacterConfig.humanoid()
    var ch = CharacterState.at(Vec3f(-2.0, 0.0, 0.0))
    physics_move_character(w_bar, cfg, ch, Vec3f(4.0, 0.0, 0.0))
    assert_true(ch.position.x <= Float32(-0.55))
    physics_world_destroy(w_bar, _test_free)

    # 2b. Radius-0.5 sweep at Y=Z=1.4 must miss a box of half-extent 1 (rounded corner clearance)
    var w_box = PhysicsWorld.empty()
    assert_equal(physics_world_init(w_box, _test_alloc, 16), Int32(0))
    _ = physics_spawn_body(w_box, BodyDesc.static_box(Vec3f(0.0, 0.0, 0.0), Vec3f(1.0, 1.0, 1.0)))
    var sw_corner = physics_sweep_sphere(w_box, Vec3f(-2.0, 1.4, 1.4), Vec3f(2.0, 1.4, 1.4), Float32(0.5))
    assert_equal(sw_corner.hit, UInt32(0))
    var sc_corner = physics_spherecast(w_box, Vec3f(-2.0, 1.4, 1.4), Vec3f(1.0, 0.0, 0.0), Float32(0.5), Float32(4.0))
    assert_equal(sc_corner.hit, UInt32(0))
    physics_world_destroy(w_box, _test_free)

    # 2c. Spheres of radii 1 and 0.1 at (0, 0, 0) and (0.9, 0.9, 0) must have zero overlaps
    var w_ov = PhysicsWorld.empty()
    assert_equal(physics_world_init(w_ov, _test_alloc, 16), Int32(0))
    _ = physics_spawn_body(w_ov, BodyDesc.static_sphere(Vec3f(0.0, 0.0, 0.0), Float32(1.0)))
    var ov_out: List[UInt64] = [0, 0, 0, 0]
    var n_ov = physics_overlap_sphere(
        w_ov,
        Vec3f(0.9, 0.9, 0.0),
        Float32(0.1),
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ov_out.unsafe_ptr())),
        4,
    )
    assert_equal(n_ov, 0)
    keep(ov_out)
    physics_world_destroy(w_ov, _test_free)


def test_hinge_joint_explicit_axis_vs_fixed() raises:
    var dt = Float32(1.0 / 60.0)

    # 1. Z hinge with Vy=1, stiffness=0.92, damping=0.3: angular travel in XY and pivot distance ~ 1
    var w1 = PhysicsWorld.empty()
    assert_equal(physics_world_init(w1, _test_alloc, 16), Int32(0))
    w1.gravity_y = Float32(0.0)
    var b1 = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(b1, _test_alloc, 16, 16), Int32(0))
    var piv1 = physics_spawn_body(w1, BodyDesc.static_box(Vec3f(0.0, 2.0, 0.0), Vec3f(0.1, 0.1, 0.1)))
    var sph1 = physics_spawn_body(w1, BodyDesc.dynamic_sphere(Vec3f(1.0, 2.0, 0.0), Float32(0.1), Float32(1.0)))
    physics_set_velocity(w1, sph1, Vec3f(0.0, 1.0, 0.0))
    var j1 = physics_joint_add(
        b1, JOINT_HINGE, piv1, sph1, Vec3f(0.0, 0.0, 0.0), Vec3f(-1.0, 0.0, 0.0),
        Float32(0.0), Float32(0.92), Float32(0.3), Vec3f(0.0, 0.0, 1.0),
    )
    assert_true(j1 >= 0)
    for _ in range(60):
        physics_step(w1, dt)
        physics_solve_joints(w1, b1, dt, 4)
    var p1 = physics_get_position(w1, sph1)
    var rel1 = p1 - Vec3f(0.0, 2.0, 0.0)
    var dist1 = sqrt(rel1.length_sq())
    var ang1 = atan2(rel1.y, rel1.x)
    assert_almost_equal(dist1, Float32(1.0), atol=0.02)
    assert_almost_equal(rel1.z, Float32(0.0), atol=0.01)
    assert_true(ang1 > Float32(0.4))
    physics_joint_bank_destroy(b1, _test_free)
    physics_world_destroy(w1, _test_free)

    # 2. Z hinge with Vz=1: stays in pivot plane (z ~= 0)
    var w2 = PhysicsWorld.empty()
    assert_equal(physics_world_init(w2, _test_alloc, 16), Int32(0))
    w2.gravity_y = Float32(0.0)
    var b2 = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(b2, _test_alloc, 16, 16), Int32(0))
    var piv2 = physics_spawn_body(w2, BodyDesc.static_box(Vec3f(0.0, 2.0, 0.0), Vec3f(0.1, 0.1, 0.1)))
    var sph2 = physics_spawn_body(w2, BodyDesc.dynamic_sphere(Vec3f(1.0, 2.0, 0.0), Float32(0.1), Float32(1.0)))
    physics_set_velocity(w2, sph2, Vec3f(0.0, 0.0, 1.0))
    var j2 = physics_joint_add(
        b2, JOINT_HINGE, piv2, sph2, Vec3f(0.0, 0.0, 0.0), Vec3f(-1.0, 0.0, 0.0),
        Float32(0.0), Float32(0.92), Float32(0.3), Vec3f(0.0, 0.0, 1.0),
    )
    assert_true(j2 >= 0)
    for _ in range(60):
        physics_step(w2, dt)
        physics_solve_joints(w2, b2, dt, 4)
    var p2 = physics_get_position(w2, sph2)
    assert_almost_equal(p2.z, Float32(0.0), atol=0.01)
    assert_almost_equal(sqrt((p2 - Vec3f(0.0, 2.0, 0.0)).length_sq()), Float32(1.0), atol=0.02)
    physics_joint_bank_destroy(b2, _test_free)
    physics_world_destroy(w2, _test_free)

    # 3. Fixed joint with Vy=1: retains original offset (1, 0, 0) within solver tolerance
    var w3 = PhysicsWorld.empty()
    assert_equal(physics_world_init(w3, _test_alloc, 16), Int32(0))
    w3.gravity_y = Float32(0.0)
    var b3 = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(b3, _test_alloc, 16, 16), Int32(0))
    var piv3 = physics_spawn_body(w3, BodyDesc.static_box(Vec3f(0.0, 2.0, 0.0), Vec3f(0.1, 0.1, 0.1)))
    var sph3 = physics_spawn_body(w3, BodyDesc.dynamic_sphere(Vec3f(1.0, 2.0, 0.0), Float32(0.1), Float32(1.0)))
    physics_set_velocity(w3, sph3, Vec3f(0.0, 1.0, 0.0))
    var j3 = physics_joint_add(
        b3, JOINT_FIXED, piv3, sph3, Vec3f(0.0, 0.0, 0.0), Vec3f(-1.0, 0.0, 0.0),
        Float32(0.0), Float32(0.92), Float32(0.3),
    )
    assert_true(j3 >= 0)
    for _ in range(60):
        physics_step(w3, dt)
        physics_solve_joints(w3, b3, dt, 4)
    var p3 = physics_get_position(w3, sph3)
    assert_almost_equal(p3.x, Float32(1.0), atol=0.01)
    assert_almost_equal(p3.y, Float32(2.0), atol=0.01)
    assert_almost_equal(p3.z, Float32(0.0), atol=0.01)
    physics_joint_bank_destroy(b3, _test_free)
    physics_world_destroy(w3, _test_free)


def test_analytical_inertia_and_offcenter_impulse() raises:
    # 1. Analytical local inverse inertia tensors
    var inv_sph = compute_local_inv_inertia(SHAPE_SPHERE, 0.5, 0.5, 0.5, 2.0)
    assert_almost_equal(inv_sph.x, Float32(5.0), atol=1e-4)
    assert_almost_equal(inv_sph.y, Float32(5.0), atol=1e-4)
    assert_almost_equal(inv_sph.z, Float32(5.0), atol=1e-4)

    var inv_box = compute_local_inv_inertia(SHAPE_BOX, 1.0, 0.5, 0.25, 3.0)
    assert_almost_equal(inv_box.x, Float32(3.2), atol=1e-4)
    assert_almost_equal(inv_box.y, Float32(1.0 / 1.0625), atol=1e-4)
    assert_almost_equal(inv_box.z, Float32(0.8), atol=1e-4)

    var inv_cap0 = compute_local_inv_inertia(SHAPE_CAPSULE, 0.5, 0.0, 0.5, 2.0)
    assert_almost_equal(inv_cap0.x, Float32(5.0), atol=1e-3)
    assert_almost_equal(inv_cap0.y, Float32(5.0), atol=1e-3)
    var inv_cap = compute_local_inv_inertia(SHAPE_CAPSULE, 0.5, 1.0, 0.5, 2.0)
    assert_almost_equal(inv_cap.x, inv_cap.z, atol=1e-5)
    assert_true(inv_cap.y > inv_cap.x)

    var inv_stat = compute_local_inv_inertia(SHAPE_BOX, 1.0, 1.0, 1.0, 0.0)
    assert_almost_equal(inv_stat.x, Float32(0.0), atol=1e-6)
    assert_almost_equal(inv_stat.y, Float32(0.0), atol=1e-6)
    assert_almost_equal(inv_stat.z, Float32(0.0), atol=1e-6)

    # World inverse inertia tensor rotation (90 deg Z maps local X -> world Y, local Y -> world -X)
    var q90z = Quat.from_axis_angle(Vec3f(0.0, 0.0, 1.0), HALF_PI)
    var w_tx = world_inv_inertia_mul(q90z, inv_box, Vec3f(1.0, 0.0, 0.0))
    var w_ty = world_inv_inertia_mul(q90z, inv_box, Vec3f(0.0, 1.0, 0.0))
    assert_almost_equal(w_tx.x, inv_box.y, atol=1e-4)
    assert_almost_equal(w_ty.y, inv_box.x, atol=1e-4)

    # 2. Off-center impulse imparts both linear and angular velocity and rotates quaternion
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 16), Int32(0))
    w.gravity_y = Float32(0.0)
    var box = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0.0, 5.0, 0.0), Vec3f(1.0, 0.5, 0.5), 2.0))
    physics_apply_impulse_at_point(w, box, Vec3f(0.0, 2.0, 0.0), Vec3f(1.0, 5.0, 0.0))
    var lin_v = physics_get_velocity(w, box)
    var ang_v = physics_get_angular_velocity(w, box)
    var exp_iz = compute_local_inv_inertia(SHAPE_BOX, 1.0, 0.5, 0.5, 2.0).z
    assert_almost_equal(lin_v.y, Float32(1.0), atol=1e-4)
    assert_almost_equal(ang_v.z, Float32(2.0) * exp_iz, atol=1e-4)

    for _ in range(30):
        physics_step(w, Float32(1.0 / 60.0))
    var q_after = physics_get_orientation(w, box)
    var x_axis = q_after.rotate_vec3(Vec3f(1.0, 0.0, 0.0))
    assert_true(q_after.z > Float32(0.2))
    assert_true(x_axis.y > Float32(0.4))
    assert_almost_equal(q_after.dot(q_after), Float32(1.0), atol=1e-4)

    physics_apply_angular_impulse(w, box, Vec3f(0.0, 0.0, -2.0))
    assert_true(physics_get_angular_velocity(w, box).z < ang_v.z)
    physics_set_angular_velocity(w, box, Vec3f(0.0, 3.0, 0.0))
    assert_almost_equal(physics_get_angular_velocity(w, box).y, Float32(3.0), atol=1e-5)
    physics_world_destroy(w, _test_free)


def test_tilted_box_tips_flat_and_rolling_sphere() raises:
    # 1. Tilted dynamic box dropped onto floor tips over, settles flat, and sleeps cleanly
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 32), Int32(0))
    _ = physics_spawn_body(w, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.0, 0.8))
    var box = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0.0, 0.8, 0.0), Vec3f(0.5, 0.25, 0.5), 2.0, 0.0, 0.7))
    physics_set_orientation(w, box, Quat.from_axis_angle(Vec3f(0.0, 0.0, 1.0), Float32(0.42)))

    for _ in range(300):
        physics_step(w, Float32(1.0 / 60.0))

    var p_box = physics_get_position(w, box)
    var q_box = physics_get_orientation(w, box)
    var up = q_box.rotate_vec3(Vec3f(0.0, 1.0, 0.0))
    assert_almost_equal(p_box.y, Float32(0.25), atol=0.04)
    assert_true(abs(up.y) > Float32(0.995))
    assert_true(abs(q_box.w) > Float32(0.995))
    assert_true(physics_is_sleeping(w, box))
    physics_world_destroy(w, _test_free)

    # 2. Sphere sliding on high-friction floor acquires rolling angular velocity wz ~= -vx / r
    var w2 = PhysicsWorld.empty()
    assert_equal(physics_world_init(w2, _test_alloc, 32), Int32(0))
    _ = physics_spawn_body(w2, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.0, 0.85))
    var r = Float32(0.5)
    var sdesc = BodyDesc.dynamic_sphere(Vec3f(0.0, r, 0.0), r, 1.0, 0.0, 0.85)
    sdesc.vel = Vec3f(4.0, 0.0, 0.0)
    sdesc.linear_damping = 0.0
    sdesc.angular_damping = 0.0
    var sph = physics_spawn_body(w2, sdesc)

    for _ in range(30):
        physics_step(w2, Float32(1.0 / 60.0))

    var sv = physics_get_velocity(w2, sph)
    var sw = physics_get_angular_velocity(w2, sph)
    var sq = physics_get_orientation(w2, sph)
    assert_true(sv.x > Float32(2.0) and sv.x < Float32(3.5))
    assert_almost_equal(sw.z, -sv.x / r, atol=0.15)
    assert_true(abs(sq.w) < Float32(0.99))
    physics_world_destroy(w2, _test_free)


def test_rotated_obb_and_capsule_queries_and_broadphase() raises:
    from physics import physics_sweep_sphere

    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 32), Int32(0))

    # 45-degree Y-rotated unit box: corners at (+-sqrt(2), +-1, 0) and (0, +-1, +-sqrt(2)),
    # while unrotated corner (0.95, 0, 0.95) lies well outside!
    var obb = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0.0, 0.0, 0.0), Vec3f(1.0, 1.0, 1.0), 0.0, 0.6, 501))
    physics_set_orientation(w, obb, Quat.from_yaw(QUARTER_PI))

    # Raycast hits rotated corner at (1.3, 0, 0) and misses old AABB corner at (0.95, 0, 0.95)
    var r_hit = physics_raycast(w, Vec3f(1.3, -2.0, 0.0), Vec3f(0.0, 1.0, 0.0), Float32(4.0))
    assert_equal(r_hit.hit, UInt32(1))
    assert_equal(r_hit.body_handle, obb)
    var r_miss = physics_raycast(w, Vec3f(0.95, -2.0, 0.95), Vec3f(0.0, 1.0, 0.0), Float32(4.0))
    assert_equal(r_miss.hit, UInt32(0))

    # Horizontal ray along -X hits rotated corner at x ~= sqrt(2) ~= 1.4142 (distance ~= 1.5858, not 2.0)
    var r_x = physics_raycast(w, Vec3f(3.0, 0.0, 0.0), Vec3f(-1.0, 0.0, 0.0), Float32(5.0))
    assert_equal(r_x.hit, UInt32(1))
    assert_almost_equal(r_x.distance, Float32(3.0) - sqrt(Float32(2.0)), atol=0.01)

    # Sphere sweep & SphereCast match rotated OBB exactly
    var sw_hit = physics_sweep_sphere(w, Vec3f(1.3, -2.0, 0.0), Vec3f(1.3, 2.0, 0.0), Float32(0.1))
    assert_equal(sw_hit.hit, UInt32(1))
    assert_equal(sw_hit.body, obb)
    var sw_miss = physics_sweep_sphere(w, Vec3f(0.95, -2.0, 0.95), Vec3f(0.95, 2.0, 0.95), Float32(0.1))
    assert_equal(sw_miss.hit, UInt32(0))

    var sc_hit = physics_spherecast(w, Vec3f(1.3, -2.0, 0.0), Vec3f(0.0, 1.0, 0.0), Float32(0.1), Float32(4.0))
    assert_equal(sc_hit.hit, UInt32(1))
    var sc_miss = physics_spherecast(w, Vec3f(0.95, -2.0, 0.95), Vec3f(0.0, 1.0, 0.0), Float32(0.1), Float32(4.0))
    assert_equal(sc_miss.hit, UInt32(0))

    # Overlap sphere matches rotated OBB
    var ov_out: List[UInt64] = [0, 0, 0, 0]
    var ov_ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ov_out.unsafe_ptr()))
    assert_equal(physics_overlap_sphere(w, Vec3f(1.3, 0.0, 0.0), Float32(0.1), ov_ptr, 4), 1)
    assert_equal(ov_out[0], obb)
    assert_equal(physics_overlap_sphere(w, Vec3f(0.95, 0.0, 0.95), Float32(0.1), ov_ptr, 4), 0)

    # Dynamic sphere dropped onto the rotated OBB corner at x=1.25 collides cleanly (broadphase + narrowphase)
    var drop = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(1.25, 1.8, 0.0), Float32(0.25), 1.0, 0.0, 0.7))
    for _ in range(90):
        physics_step(w, Float32(1.0 / 60.0))
    assert_almost_equal(physics_get_position(w, drop).y, Float32(1.25), atol=0.06)

    # 90-degree Z-rotated horizontal static capsule at (10, 0, 0) along X axis
    var cap = physics_spawn_body(w, BodyDesc.static_capsule(Vec3f(10.0, 0.0, 0.0), Float32(0.3), Float32(1.0), 0.0, 0.5, 502))
    physics_set_orientation(w, cap, Quat.from_axis_angle(Vec3f(0.0, 0.0, 1.0), HALF_PI))
    var cr_hit = physics_raycast(w, Vec3f(11.0, 2.0, 0.0), Vec3f(0.0, -1.0, 0.0), Float32(4.0))
    assert_equal(cr_hit.hit, UInt32(1))
    assert_equal(cr_hit.body_handle, cap)
    var cr_miss = physics_raycast(w, Vec3f(10.0, 1.1, 2.0), Vec3f(0.0, 0.0, -1.0), Float32(4.0))
    assert_equal(cr_miss.hit, UInt32(0))
    assert_equal(physics_overlap_sphere(w, Vec3f(11.0, 0.0, 0.0), Float32(0.1), ov_ptr, 4), 1)
    assert_equal(physics_overlap_sphere(w, Vec3f(10.0, 1.1, 0.0), Float32(0.1), ov_ptr, 4), 0)
    keep(ov_out)
    physics_world_destroy(w, _test_free)


def test_rotational_hinge_and_fixed_orientation_lock() raises:
    var dt = Float32(1.0 / 60.0)

    # 1. Off-center box on Z hinge rotates quaternion q consistently with orbital angle around Z
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 16), Int32(0))
    w.gravity_y = Float32(0.0)
    var bank = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(bank, _test_alloc, 16, 16), Int32(0))

    var piv = physics_spawn_body(w, BodyDesc.static_box(Vec3f(0.0, 2.0, 0.0), Vec3f(0.1, 0.1, 0.1)))
    var arm = physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(1.0, 2.0, 0.0), Vec3f(0.2, 0.1, 0.1), 1.0))
    physics_set_velocity(w, arm, Vec3f(0.0, 1.5, 0.0))
    var j_h = physics_joint_add(
        bank, JOINT_HINGE, piv, arm, Vec3f(0.0, 0.0, 0.0), Vec3f(-1.0, 0.0, 0.0),
        Float32(0.0), Float32(0.95), Float32(0.2), Vec3f(0.0, 0.0, 1.0),
    )
    assert_true(j_h >= 0)
    for _ in range(60):
        physics_step(w, bank, dt)

    var p = physics_get_position(w, arm)
    var q = physics_get_orientation(w, arm)
    var rel = p - Vec3f(0.0, 2.0, 0.0)
    var dist = sqrt(rel.length_sq())
    var orbit_ang = atan2(rel.y, rel.x)
    var local_x_world = q.rotate_vec3(Vec3f(1.0, 0.0, 0.0))
    var local_z_world = q.rotate_vec3(Vec3f(0.0, 0.0, 1.0))
    var quat_ang = atan2(local_x_world.y, local_x_world.x)

    assert_almost_equal(dist, Float32(1.0), atol=0.02)
    assert_almost_equal(rel.z, Float32(0.0), atol=0.01)
    assert_true(orbit_ang > Float32(0.6))
    assert_almost_equal(quat_ang, orbit_ang, atol=0.04)
    assert_almost_equal(local_z_world.z, Float32(1.0), atol=1e-3)
    physics_joint_bank_destroy(bank, _test_free)
    physics_world_destroy(w, _test_free)

    # 2. Fixed joint locks both anchor position and relative orientation against angular impulse
    var wf = PhysicsWorld.empty()
    assert_equal(physics_world_init(wf, _test_alloc, 16), Int32(0))
    wf.gravity_y = Float32(0.0)
    var bf = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(bf, _test_alloc, 16, 16), Int32(0))
    var pf = physics_spawn_body(wf, BodyDesc.static_box(Vec3f(0.0, 2.0, 0.0), Vec3f(0.1, 0.1, 0.1)))
    var cf = physics_spawn_body(wf, BodyDesc.dynamic_box(Vec3f(1.0, 2.0, 0.0), Vec3f(0.2, 0.2, 0.2), 1.0))
    var j_f = physics_joint_add(
        bf, JOINT_FIXED, pf, cf, Vec3f(0.0, 0.0, 0.0), Vec3f(-1.0, 0.0, 0.0),
        Float32(0.0), Float32(0.95), Float32(0.2),
    )
    assert_true(j_f >= 0)
    physics_apply_angular_impulse(wf, cf, Vec3f(0.5, 0.3, 1.2))
    for _ in range(60):
        physics_step(wf, bf, dt)
    var qf = physics_get_orientation(wf, cf)
    var posf = physics_get_position(wf, cf)
    assert_almost_equal(posf.x, Float32(1.0), atol=0.01)
    assert_almost_equal(posf.y, Float32(2.0), atol=0.01)
    assert_almost_equal(posf.z, Float32(0.0), atol=0.01)
    assert_true(abs(qf.w) > Float32(0.995))
    physics_joint_bank_destroy(bf, _test_free)
    physics_world_destroy(wf, _test_free)


def test_spatial_packed_aabb32_parity() raises:
    verify_spatial_layouts()
    assert_equal(size_of[Aabb32](), 32)
    comptime N = 2000
    var g = SpatialGrid.empty()
    assert_true(spatial_init(g, _test_alloc, 4096, Float32(4.0)))

    var mn_x = List[Float32](capacity=N); var mn_y = List[Float32](capacity=N); var mn_z = List[Float32](capacity=N)
    var mx_x = List[Float32](capacity=N); var mx_y = List[Float32](capacity=N); var mx_z = List[Float32](capacity=N)
    var alive = List[UInt8](capacity=N)
    var seed: UInt64 = 0x9E3779B97F4A7C15
    for i in range(N):
        seed = seed * 6364136223846793005 + 1442695040888963407
        var px = Float32(Int((seed >> 16) & 0xFFFF)) * Float32(0.003) - 100.0
        seed = seed * 6364136223846793005 + 1442695040888963407
        var py = Float32(Int((seed >> 16) & 0xFFFF)) * Float32(0.001) - 30.0
        seed = seed * 6364136223846793005 + 1442695040888963407
        var pz = Float32(Int((seed >> 16) & 0xFFFF)) * Float32(0.003) - 100.0
        mn_x.append(px - 0.75); mn_y.append(py - 0.75); mn_z.append(pz - 0.75)
        mx_x.append(px + 0.75); mx_y.append(py + 0.75); mx_z.append(pz + 0.75)
        alive.append(1)
        assert_true(spatial_insert_entity(g, UInt64(i + 1), mn_x[i], mn_y[i], mn_z[i], mx_x[i], mx_y[i], mx_z[i]) != UInt32(0xFFFFFFFF))

    for i in range(0, N, 5):
        mn_x[i] += 2.5; mx_x[i] += 2.5
        assert_true(spatial_update_entity(g, UInt64(i + 1), mn_x[i], mn_y[i], mn_z[i], mx_x[i], mx_y[i], mx_z[i]))
    for i in range(0, N, 11):
        alive[i] = 0
        assert_true(spatial_remove_entity(g, UInt64(i + 1)))

    var out = List[UInt64](capacity=N)
    for _ in range(N):
        out.append(0)
    var out_p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out.unsafe_ptr()))

    var qmnx = Float32(-12.0); var qmny = Float32(-10.0); var qmnz = Float32(-15.0)
    var qmxx = Float32(18.0); var qmxy = Float32(12.0); var qmxz = Float32(14.0)
    var got_aabb = spatial_query_aabb_simd(g, qmnx, qmny, qmnz, qmxx, qmxy, qmxz, out_p, N)
    var exp_aabb = 0
    for i in range(N):
        if alive[i] != 0 and mn_x[i] <= qmxx and mx_x[i] >= qmnx and mn_y[i] <= qmxy and mx_y[i] >= qmny and mn_z[i] <= qmxz and mx_z[i] >= qmnz:
            exp_aabb += 1
    assert_equal(got_aabb, UInt32(exp_aabb))

    var cx = Float32(5.0); var cy = Float32(0.0); var cz = Float32(-5.0); var r = Float32(20.0)
    var got_sph = spatial_query_sphere_simd(g, cx, cy, cz, r, out_p, N)
    var exp_sph = 0
    var r2 = r * r
    for i in range(N):
        if alive[i] != 0:
            var dx = Float32(0.0)
            if cx < mn_x[i]: dx = mn_x[i] - cx
            elif cx > mx_x[i]: dx = cx - mx_x[i]
            var dy = Float32(0.0)
            if cy < mn_y[i]: dy = mn_y[i] - cy
            elif cy > mx_y[i]: dy = cy - mx_y[i]
            var dz = Float32(0.0)
            if cz < mn_z[i]: dz = mn_z[i] - cz
            elif cz > mx_z[i]: dz = cz - mx_z[i]
            if dx * dx + dy * dy + dz * dz <= r2:
                exp_sph += 1
    assert_equal(got_sph, UInt32(exp_sph))
    spatial_destroy(g, _test_free)


def test_spatial_crowded_buckets() raises:
    # Hundreds of entities per cell, under moves, removals and reinserts, against the ids a full scan finds
    comptime N = 300
    var g = SpatialGrid.empty()
    assert_true(spatial_init(g, _test_alloc, N + 1, Float32(4.0)))
    var x = List[Float32](length=N, fill=0.0)
    var out = List[UInt64](length=N + 1, fill=0)
    var out_p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out.unsafe_ptr()))
    for i in range(N):
        x[i] = Float32(i % 60) * 0.1 - 3.0
        assert_true(spatial_insert_entity(g, UInt64(i), x[i], 0.0, 0.0, x[i] + 0.5, 1.0, 1.0) != INVALID_SPATIAL_SLOT)
    for step in range(1, 9):
        for i in range(step, N, step + 2):
            if i % 3 == 0:
                assert_true(spatial_remove_entity(g, UInt64(i)))
                assert_true(spatial_insert_entity(g, UInt64(i), x[i], 0.0, 0.0, x[i] + 0.5, 1.0, 1.0) != INVALID_SPATIAL_SLOT)
            else:
                x[i] = -x[i] if i % 2 == 0 else x[i] + 0.2
                assert_true(spatial_update_entity(g, UInt64(i), x[i], 0.0, 0.0, x[i] + 0.5, 1.0, 1.0))
        var lo = Float32(step) * 0.5 - 3.0
        var expected = 0
        for i in range(N):
            expected += Int(x[i] <= lo + 1.0 and x[i] + 0.5 >= lo)
        var n = Int(spatial_query_aabb_simd(g, lo, 0.0, 0.0, lo + 1.0, 1.0, 1.0, out_p, N))
        assert_equal(n, expected)
        var seen = List[Bool](length=N, fill=False)
        for k in range(n):
            var i = Int(out[k])
            assert_true(not seen[i] and x[i] <= lo + 1.0 and x[i] + 0.5 >= lo)
            seen[i] = True

    # The cells of this box do not fit in Int32
    var nodes = g.free_node_count
    assert_true(spatial_insert_entity(g, UInt64(N), -1e30, 0.0, 0.0, 1e30, 1.0, 1.0) != INVALID_SPATIAL_SLOT)
    assert_equal(g.large_count, 1)
    assert_equal(spatial_query_aabb_simd(g, 50.0, 0.0, 0.0, 51.0, 1.0, 1.0, out_p, N), 1)
    assert_true(spatial_remove_entity(g, UInt64(N)))
    assert_equal(g.free_node_count, nodes)
    for i in range(N):
        assert_true(spatial_remove_entity(g, UInt64(i)))
    assert_equal(g.free_node_count, g.node_capacity)
    spatial_destroy(g, _test_free)


def test_physics_collider_union_and_spans() raises:
    # Exhaustive ColliderShape sum type + inertia & rotated AABB parity
    var sph = ColliderShape.sphere(SphereShape(0.5))
    var bx = ColliderShape.box(BoxShape(Vec3f(1.0, 2.0, 3.0)))
    var cap = ColliderShape.capsule(CapsuleShape(0.4, 0.9))
    var pln = ColliderShape.plane(PlaneShape(Vec3f(0.0, 1.0, 0.0)))
    assert_true(collider_shape_kind(sph) == ShapeKind.sphere)
    assert_true(collider_shape_kind(bx) == ShapeKind.box)
    assert_true(collider_shape_kind(cap) == ShapeKind.capsule)
    assert_true(collider_shape_kind(pln) == ShapeKind.plane)
    assert_true(JointKind.from_u32(JointKind.hinge.to_u32()) == JointKind.hinge)
    assert_true(PhysicsEventKind.from_u32(PhysicsEventKind.trigger.to_u32()) == PhysicsEventKind.trigger)

    var inv_b = compute_shape_inv_inertia(bx, 3.0)
    assert_true(inv_b.x > 0.0 and inv_b.y > 0.0 and inv_b.z > 0.0)
    assert_equal(compute_shape_inv_inertia(pln, 3.0).x, Float32(0.0))
    var ext_c = shape_world_aabb_extents(cap, Quat.identity())
    assert_almost_equal(ext_c.y, Float32(1.3), atol=1e-5)

    # Spawn via ColliderShape + verify origin-tracked contacts_span / pos_y_span / body_shape
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 16), Int32(0))
    var floor_h = physics_spawn_body(w, BodyDesc.from_shape(BodyKind.static, pln, Vec3f(0.0, 0.0, 0.0)))
    var ball_h = physics_spawn_body(w, BodyDesc.from_shape(BodyKind.dynamic, sph, Vec3f(0.0, 0.45, 0.0), mass=1.0))
    assert_true(physics_is_alive(w, floor_h) and physics_is_alive(w, ball_h))
    var bs = w.body_shape(ball_h)
    assert_true(Bool(bs) and collider_shape_kind(bs.value()) == ShapeKind.sphere)
    physics_step(w, Float32(1.0 / 60.0))
    var contacts = w.contacts_span()
    assert_true(len(contacts) >= 1)
    assert_true(abs(contacts[0].ny) > Float32(0.5))
    assert_true(contacts[0].penetration > Float32(0.0))
    var ys = w.pos_y_span()
    assert_equal(len(ys), 2)
    assert_true(ys[1] > Float32(0.4))

    # Span-based SoA sync roundtrip
    var hs = List[UInt64](capacity=1)
    hs.append(ball_h)
    var px = List[Float32](capacity=1); px.append(0.0)
    var py = List[Float32](capacity=1); py.append(0.0)
    var pz = List[Float32](capacity=1); pz.append(0.0)
    var db = List[UInt64](capacity=1); db.append(0)
    var synced_out = physics_sync_to_spans(w, Span(hs), Span(px), Span(py), Span(pz), Span(db))
    assert_equal(synced_out, 1)
    assert_true(py[0] > Float32(0.4) and (db[0] & 1) == 1)
    px[0] = Float32(2.5)
    var synced_in = physics_sync_from_spans(w, Span(hs), Span(px), Span(py), Span(pz), Span(db))
    assert_equal(synced_in, 1)
    assert_almost_equal(physics_get_position(w, ball_h).x, Float32(2.5), atol=1e-5)

    physics_world_destroy(w, _test_free)


def test_physics_rejects_nan_inf_and_invalid_shapes() raises:
    from physics import (
        BODY_DYNAMIC,
        CharacterConfig,
        CharacterState,
        physics_move_character,
        physics_sweep_sphere,
    )

    var zero = Float32(0.0)
    var nan = zero / zero
    var inf = Float32(1.0) / zero

    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 16), Int32(0))

    # Reject invalid shape_kind (99), invalid motion_type (99), NaN/Inf, negative mass, non-positive extents
    var bad_shape = BodyDesc.dynamic_sphere(Vec3f(0.0, 2.0, 0.0), 0.5)
    bad_shape.shape_kind = 99
    assert_equal(physics_spawn_body(w, bad_shape), INVALID_BODY)

    var bad_motion = BodyDesc.dynamic_sphere(Vec3f(0.0, 2.0, 0.0), 0.5)
    bad_motion.motion_type = 99
    assert_equal(physics_spawn_body(w, bad_motion), INVALID_BODY)

    assert_equal(physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(nan, 2.0, 0.0), 0.5)), INVALID_BODY)
    assert_equal(physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0.0, inf, 0.0), 0.5)), INVALID_BODY)
    assert_equal(physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0.0, 2.0, 0.0), nan)), INVALID_BODY)
    assert_equal(physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0.0, 2.0, 0.0), 0.0)), INVALID_BODY)
    assert_equal(physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0.0, 2.0, 0.0), 0.5, mass=nan)), INVALID_BODY)
    assert_equal(physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0.0, 2.0, 0.0), 0.5, mass=-1.0)), INVALID_BODY)
    assert_equal(physics_spawn_body(w, BodyDesc.dynamic_box(Vec3f(0.0, 2.0, 0.0), Vec3f(1.0, -0.5, 1.0))), INVALID_BODY)
    assert_equal(physics_spawn_body(w, BodyDesc(BODY_DYNAMIC, SHAPE_SPHERE, Vec3f(0.0, 2.0, 0.0), Vec3f(nan, 0.0, 0.0), Vec3f(0.5, 0.5, 0.5), 1.0, 0.2, 0.5, 0.05, 0.05, 0)), INVALID_BODY)
    assert_equal(w.body_count, 0)
    assert_equal(w.high_water, 0)

    # Spawn a valid dynamic body and verify NaN/Inf setters, impulses, step, and queries never poison state
    var b = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(0.0, 5.0, 0.0), 0.5, mass=1.0))
    assert_true(physics_is_alive(w, b))
    physics_set_velocity(w, b, Vec3f(1.0, 0.0, 0.0))

    physics_set_position(w, b, Vec3f(nan, 1.0, 0.0))
    physics_set_position(w, b, Vec3f(inf, 1.0, 0.0))
    physics_set_velocity(w, b, Vec3f(0.0, nan, 0.0))
    physics_set_angular_velocity(w, b, Vec3f(0.0, 0.0, nan))
    physics_set_orientation(w, b, Quat(0.0, 0.0, 0.0, 0.0))
    physics_set_orientation(w, b, Quat(nan, 0.0, 0.0, 1.0))
    physics_apply_impulse(w, b, Vec3f(nan, 0.0, 0.0))
    physics_apply_angular_impulse(w, b, Vec3f(0.0, inf, 0.0))
    physics_apply_impulse_at_point(w, b, Vec3f(1.0, 0.0, 0.0), Vec3f(nan, 0.0, 0.0))
    physics_step(w, nan)
    physics_step(w, inf)
    physics_step(w, Float32(-0.016))

    var p = physics_get_position(w, b)
    var v = physics_get_velocity(w, b)
    var q = physics_get_orientation(w, b)
    assert_almost_equal(p.y, Float32(5.0), atol=1e-5)
    assert_almost_equal(v.x, Float32(1.0), atol=1e-5)
    assert_almost_equal(q.w, Float32(1.0), atol=1e-5)

    # Queries and character/joint APIs reject NaN/Inf and invalid kinds cleanly
    assert_equal(physics_raycast(w, Vec3f(nan, 5.0, 0.0), Vec3f(1.0, 0.0, 0.0), 10.0).hit, UInt32(0))
    assert_equal(physics_raycast(w, Vec3f(0.0, 5.0, 0.0), Vec3f(0.0, 0.0, 0.0), 10.0).hit, UInt32(0))
    assert_equal(physics_raycast(w, Vec3f(0.0, 5.0, 0.0), Vec3f(1.0, 0.0, 0.0), nan).hit, UInt32(0))
    assert_equal(physics_spherecast(w, Vec3f(0.0, 5.0, 0.0), Vec3f(1.0, 0.0, 0.0), nan, 10.0).hit, UInt32(0))
    assert_equal(physics_sweep_sphere(w, Vec3f(0.0, 5.0, 0.0), Vec3f(nan, 5.0, 0.0), 0.5).hit, UInt32(0))
    var ov_out = List[UInt64](length=4, fill=0)
    assert_equal(physics_overlap_sphere(w, Vec3f(nan, 5.0, 0.0), 1.0, Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ov_out.unsafe_ptr())), 4), 0)
    _ = ov_out[0]

    var ch = CharacterState.at(Vec3f(0.0, 2.0, 0.0))
    physics_move_character(w, CharacterConfig.humanoid(), ch, Vec3f(nan, 0.0, 0.0))
    assert_almost_equal(ch.position.x, Float32(0.0), atol=1e-5)

    var jb = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(jb, _test_alloc, 4, 4), Int32(0))
    assert_equal(physics_joint_add(jb, 99, b, b, Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0)), Int32(-1))
    assert_equal(physics_joint_add(jb, JOINT_FIXED, b, b, Vec3f(nan, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0)), Int32(-1))
    physics_joint_bank_destroy(jb, _test_free)
    physics_world_destroy(w, _test_free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
