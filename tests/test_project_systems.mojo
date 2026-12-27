"""Exercise the template with only the public packages and a held WASD chord."""
from std.memory import OpaquePointer

from std.ffi import external_call, OwnedDLHandle
from std.sys import argv, size_of
from std.testing import assert_almost_equal, assert_equal, assert_true
from ecs import World
from ecs.archetype import INVALID_ENTITY, entity_index
from scene.scene_refs import (
    ROLE_MOVE, ROLE_SPIN, ecs_bind_role, ecs_ensure_authored_mesh_cid, ecs_ensure_role_bindings_cid,
    ecs_resolve_role, ecs_set_authored_mesh, verify_scene_ref_layouts,
)
from scene.scene_runtime import scene_step_simulation, scene_world_init
from scene.scene_state import scene_set_root
from ecs.slab import (
    COL_YAW, COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD,
    slab_clear_channel, slab_col_f32, slab_header,
)
from ecs.world import (
    EcsWorld, ecs_despawn, ecs_get_telemetry, ecs_spawn_archetype,
    ecs_world_destroy, ecs_world_snapshot_load, ecs_world_snapshot_save,
)
from input import INPUT_EVENT_KEY, INPUT_EVENT_KEY_UP, InputActionMap
from sim_runtime.project_layout import project_layout_hash
from systems import MoveWithInput, tick


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var alignment = max(UInt64(64), UInt64(align))
    var bytes = (size + alignment - 1) & ~(alignment - 1)
    var ptr = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](alignment, bytes)
    if Int(ptr) == 0:
        return None
    _ = external_call["memset", Int](ptr, Int32(0), bytes)
    return ptr


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _mesh(mut world: EcsWorld, mesh_id: UInt32, x: Float32) -> UInt64:
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY | COMP_RENDER
    return ecs_spawn_archetype(world, _alloc, _free, mask, 0, 1, x, 0.65, 0, mesh_asset_id=mesh_id)


def _yaw(world: EcsWorld, entity: UInt64) -> Float32:
    var rec = world.entities()[unsafe_offset=Int(entity_index(entity))]
    return slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)]


def main() raises:
    var raw_world = EcsWorld.empty()
    assert_equal(scene_world_init(raw_world, _alloc, 1, 1024, _free), Int32(0))
    var root = ecs_spawn_archetype(raw_world, _alloc, _free, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY,
                                   0, INVALID_ENTITY, 0, 0, 0)
    assert_equal(root, UInt64(1))
    scene_set_root(raw_world, root)
    assert_equal(_mesh(raw_world, 0, -1.35), UInt64(2))
    assert_equal(_mesh(raw_world, 1, 1.35), UInt64(3))
    var floor = _mesh(raw_world, 0, 0)
    var slab = raw_world.entities()[unsafe_offset=2].slab_ptr
    slab_clear_channel(slab, 0)
    slab_clear_channel(slab, 2)
    var world = World.from_raw(raw_world^)

    var keys = InputActionMap.empty()
    assert_true(keys.bind_key_axis(0, UInt32(ord("D")), UInt32(ord("A"))))
    assert_true(keys.bind_key_axis(1, UInt32(ord("W")), UInt32(ord("S"))))
    var module = OwnedDLHandle(argv()[1])
    var run = module.get_function[Int32]("malphas_system_tick")
    var layout = project_layout_hash()
    var dt = Float32(0.05)
    # A module refuses a host with other shared types and leaves its world alone. The sizes of two of them are not enough.
    for other in [layout ^ 1, UInt64(size_of[EcsWorld]()) << 32 | UInt64(size_of[InputActionMap]())]:
        assert_equal(run(UInt64(Int(Pointer(to=world.raw_mut()))), UInt64(Int(Pointer(to=keys))),
                         Pointer(to=dt).unsafe_bitcast[UInt32]()[], other), Int32(-1))
    assert_equal(_yaw(world.raw(), 2), Float32(0))
    for frame in range(20):
        keys.begin_frame(dt, 0)
        if frame == 0:
            keys.push_event(INPUT_EVENT_KEY, UInt32(ord("W")), 0, 0)
            keys.push_event(INPUT_EVENT_KEY, UInt32(ord("D")), 0, 0)
        keys.evaluate(dt)
        var rc = run(UInt64(Int(Pointer(to=world.raw_mut()))), UInt64(Int(Pointer(to=keys))),
                     Pointer(to=dt).unsafe_bitcast[UInt32]()[], layout)
        assert_equal(rc, Int32(0))
        assert_true(slab_header(slab)[].dirty_pos.changed_sim_mask != 0)
        assert_true(slab_header(slab)[].dirty_ch2_render != 0)
        _ = scene_step_simulation(world.raw_mut(), dt, UInt64(frame + 1), None, False)
        slab_clear_channel(slab, 0)
        slab_clear_channel(slab, 2)
    assert_almost_equal(_yaw(world.raw(), 2), Float32(1), atol=1e-5)
    assert_equal(_yaw(world.raw(), floor), Float32(0))
    var sphere = ecs_get_telemetry(world.raw(), 3)
    assert_almost_equal(sphere.world_x, Float32(2.764214), atol=1e-5)
    assert_almost_equal(sphere.world_y, Float32(0.65), atol=1e-5)
    assert_almost_equal(sphere.world_z, Float32(-1.414214), atol=1e-5)

    keys.begin_frame(dt, 0)
    keys.push_event(INPUT_EVENT_KEY_UP, UInt32(ord("W")), 0, 0)
    keys.push_event(INPUT_EVENT_KEY_UP, UInt32(ord("D")), 0, 0)
    keys.evaluate(dt)
    tick(world, keys, dt)
    assert_equal(ecs_get_telemetry(world.raw(), 3).local_x, sphere.local_x)
    assert_equal(ecs_get_telemetry(world.raw(), 3).local_z, sphere.local_z)

    keys.begin_frame(dt, 0)
    keys.push_event(INPUT_EVENT_KEY, UInt32(ord("A")), 0, 0)
    keys.push_event(INPUT_EVENT_KEY, UInt32(ord("S")), 0, 0)
    keys.evaluate(dt)
    # Check A/S and the sphere's upload bit independently of the cube on the same tile.
    slab_clear_channel(slab, 0)
    MoveWithInput(world, keys, dt)
    assert_true(slab_header(slab)[].dirty_pos.changed_sim_mask != 0)
    assert_true(ecs_get_telemetry(world.raw(), 3).local_x < sphere.local_x)
    assert_true(ecs_get_telemetry(world.raw(), 3).local_z > sphere.local_z)

    # Reload against the live world and held A/S keys, then fall back to the old code.
    var edited = OwnedDLHandle(argv()[2])
    var reverse = edited.get_function[Int32]("malphas_system_tick")
    var world_ptr = UInt64(Int(Pointer(to=world.raw_mut())))
    var input_ptr = UInt64(Int(Pointer(to=keys)))
    var bits = Pointer(to=dt).unsafe_bitcast[UInt32]()[]
    var before = ecs_get_telemetry(world.raw(), 3).local_x
    assert_equal(reverse(world_ptr, input_ptr, bits, layout), Int32(0))
    assert_true(ecs_get_telemetry(world.raw(), 3).local_x > before)
    assert_equal(run(world_ptr, input_ptr, bits, layout), Int32(0))
    assert_almost_equal(ecs_get_telemetry(world.raw(), 3).local_x, before, atol=1e-5)

    assert_true(ecs_despawn(world.raw_mut(), 2))
    assert_true(ecs_despawn(world.raw_mut(), 3))
    tick(world, keys, dt)
    var replacement = _mesh(world.raw_mut(), 1, 4)
    var other = _mesh(world.raw_mut(), 0, 5)
    assert_equal(entity_index(replacement), UInt32(3))
    assert_equal(entity_index(other), UInt32(2))
    tick(world, keys, dt)
    assert_equal(_yaw(world.raw(), other), Float32(0))
    assert_equal(ecs_get_telemetry(world.raw(), replacement).local_x, Float32(4))

    # Issue #212: explicit role bindings + AuthoredMeshRef survive catalog reordering and snapshot reload,
    # while stale bindings never control a replacement spawned into a reused entity slot.
    verify_scene_ref_layouts()
    var reordered_cube = _mesh(world.raw_mut(), 9, -2)
    var reordered_sphere = _mesh(world.raw_mut(), 4, 6)
    assert_true(ecs_set_authored_mesh(world.raw_mut(), _alloc, _free, reordered_cube, 1))
    assert_true(ecs_set_authored_mesh(world.raw_mut(), _alloc, _free, reordered_sphere, 2))
    assert_true(ecs_bind_role(world.raw_mut(), _alloc, _free, ROLE_SPIN, reordered_cube))
    assert_true(ecs_bind_role(world.raw_mut(), _alloc, _free, ROLE_MOVE, reordered_sphere))
    tick(world, keys, dt)
    assert_true(_yaw(world.raw(), reordered_cube) > Float32(0))
    assert_true(ecs_get_telemetry(world.raw(), reordered_sphere).local_x < Float32(6))

    var old_slot = entity_index(reordered_sphere)
    assert_true(ecs_despawn(world.raw_mut(), reordered_sphere))
    var reused_sphere = _mesh(world.raw_mut(), 4, 8)
    assert_equal(entity_index(reused_sphere), old_slot)
    assert_equal(ecs_resolve_role(world.raw(), ROLE_MOVE), INVALID_ENTITY)
    tick(world, keys, dt)
    assert_equal(ecs_get_telemetry(world.raw(), reused_sphere).local_x, Float32(8))

    assert_true(ecs_bind_role(world.raw_mut(), _alloc, _free, ROLE_MOVE, reused_sphere))
    var snap = _alloc(65536, 64).value()
    var slen = ecs_world_snapshot_save(world.raw(), UInt64(Int(snap)), 65536, True)
    assert_true(slen > 0)
    var reloaded_raw = EcsWorld.empty()
    assert_equal(scene_world_init(reloaded_raw, _alloc, 1, 1024, _free), Int32(0))
    _ = ecs_ensure_authored_mesh_cid(reloaded_raw, _alloc, _free)
    _ = ecs_ensure_role_bindings_cid(reloaded_raw, _alloc, _free)
    assert_true(ecs_world_snapshot_load(reloaded_raw, _alloc, _free, UInt64(Int(snap)), slen) > 0)
    _free(snap, 65536)
    var reloaded = World.from_raw(reloaded_raw^)
    assert_equal(ecs_resolve_role(reloaded.raw(), ROLE_SPIN), reordered_cube)
    assert_equal(ecs_resolve_role(reloaded.raw(), ROLE_MOVE), reused_sphere)
    tick(reloaded, keys, dt)
    assert_true(ecs_get_telemetry(reloaded.raw(), reused_sphere).local_x < Float32(8))
    reloaded^.destroy()

    world^.destroy()
    print("Project systems passed")
