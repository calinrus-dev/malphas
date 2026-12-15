"""Standalone isolated test & 10k-body stress gate for malphas_physics (math + physics only)."""

from std.ffi import external_call
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true, TestSuite
from math.vec import Vec3f
from physics import (
    INVALID_BODY,
    BodyDesc,
    PhysicsWorld,
    physics_apply_impulse,
    physics_despawn_body,
    physics_get_position,
    physics_get_velocity,
    physics_is_alive,
    physics_is_sleeping,
    physics_overlap_sphere,
    physics_raycast,
    physics_set_position,
    physics_spawn_body,
    physics_step,
    physics_sync_from_soa,
    physics_sync_to_soa,
    physics_world_destroy,
    physics_world_init,
    verify_physics_layouts,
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
    assert_equal(physics_world_init(w, _test_alloc, 256, 2.0), Int32(0))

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

    # Zero-write sleeping sync gate: sleeping bodies must incur 0 sync writes
    var handles: List[UInt64] = [s1, b1, b2, cap]
    var px: List[Float32] = [0.0, 0.0, 0.0, 0.0]
    var py: List[Float32] = [0.0, 0.0, 0.0, 0.0]
    var pz: List[Float32] = [0.0, 0.0, 0.0, 0.0]
    var dirty: List[UInt64] = [0]
    var written_sleep = physics_sync_to_soa(
        w,
        Pointer[UInt64, ImmutAnyOrigin](unsafe_from_address=Int(handles.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(px.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(py.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pz.unsafe_ptr())),
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dirty.unsafe_ptr())),
        4,
    )
    assert_equal(written_sleep, 0)

    # Impulse wakes sphere and writes exactly 1 body back
    physics_apply_impulse(w, s1, Vec3f(3.0, 4.0, 0.0))
    assert_false(physics_is_sleeping(w, s1))
    physics_step(w, Float32(1.0 / 60.0))
    var written_awake = physics_sync_to_soa(
        w,
        Pointer[UInt64, ImmutAnyOrigin](unsafe_from_address=Int(handles.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(px.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(py.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pz.unsafe_ptr())),
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dirty.unsafe_ptr())),
        4,
    )
    assert_equal(written_awake, 1)
    assert_true(px[0] > 0.01 and py[0] > 0.5)

    # Generational ABA safety on despawn
    assert_true(physics_despawn_body(w, cap))
    assert_false(physics_is_alive(w, cap))
    var cap2 = physics_spawn_body(w, BodyDesc.dynamic_sphere(Vec3f(-2.0, 2.0, 0.0), 0.5))
    assert_true(physics_is_alive(w, cap2))
    assert_false(physics_is_alive(w, cap))

    physics_world_destroy(w, _test_free)


def test_raycast_overlap_and_10k_sleeping_scale() raises:
    var w = PhysicsWorld.empty()
    assert_equal(physics_world_init(w, _test_alloc, 10240, 2.0), Int32(0))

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
    var sync_sleep = physics_sync_to_soa(
        w,
        Pointer[UInt64, ImmutAnyOrigin](unsafe_from_address=Int(handles.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(px.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(py.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pz.unsafe_ptr())),
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dirty.unsafe_ptr())),
        count,
    )
    assert_equal(sync_sleep, 0)

    # Dirty-push 3 bodies from caller SoA -> wakes exactly those 3
    dirty[0] = UInt64(0b1011)
    py[0] = 2.0; py[1] = 2.0; py[3] = 2.0
    var pushed = physics_sync_from_soa(
        w,
        Pointer[UInt64, ImmutAnyOrigin](unsafe_from_address=Int(handles.unsafe_ptr())),
        Pointer[Float32, ImmutAnyOrigin](unsafe_from_address=Int(px.unsafe_ptr())),
        Pointer[Float32, ImmutAnyOrigin](unsafe_from_address=Int(py.unsafe_ptr())),
        Pointer[Float32, ImmutAnyOrigin](unsafe_from_address=Int(pz.unsafe_ptr())),
        Pointer[UInt64, ImmutAnyOrigin](unsafe_from_address=Int(dirty.unsafe_ptr())),
        count,
    )
    assert_equal(pushed, 3)
    physics_step(w, Float32(1.0 / 60.0))
    assert_equal(w.stats.active_dynamic, UInt32(3))

    physics_world_destroy(w, _test_free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
