"""Sanctum demo prefab catalog and default showcase scene population."""

from std.sys import size_of
from ecs import World
from ecs.archetype import INVALID_ENTITY, REL_ISA, entity_index, make_schema_pair
from ecs.slab import (
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COMP_HIERARCHY,
    COMP_RENDER,
    COMP_TRANSFORM,
    COMP_VELOCITY,
    COMP_WORLD,
    slab_col_f32,
)
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_is_alive, ecs_spawn_archetype
from scene.scene_state import scene_set_root

comptime PREFAB_MONOLITH: UInt32 = 1
comptime PREFAB_AMBER: UInt32 = 2
comptime PREFAB_EMERALD: UInt32 = 3
comptime PREFAB_PEDESTAL: UInt32 = 4
comptime PREFAB_WALL_CRIMSON: UInt32 = 5
comptime PREFAB_WALL_TEAL: UInt32 = 6
comptime PREFAB_WALL_BACK: UInt32 = 7
comptime PREFAB_COLUMN: UInt32 = 8
comptime PREFAB_LIGHT_CANOPY: UInt32 = 9
comptime PREFAB_CHROME_ORB: UInt32 = 10
comptime PREFAB_GOLD_ORB: UInt32 = 11
comptime SANCTUM_PREFAB_COUNT: Int = 11


@fieldwise_init
struct SanctumPrefab(TrivialRegisterPassable):
    """32-byte Sanctum showcase entity template (mesh, material, component mask, scale, yaw)."""

    var prefab_id: UInt32
    var material_id: UInt16
    var mesh_asset_id: UInt16
    var default_comp_mask: UInt64
    var scale_x: Float32
    var scale_y: Float32
    var scale_z: Float32
    var default_yaw: Float32


def sanctum_prefab_spec(prefab_id: UInt32) -> SanctumPrefab:
    """Pure lookup of Sanctum showcase prefab defaults (clamps invalid IDs to PREFAB_MONOLITH)."""
    comptime BASE_DYN = COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    comptime BASE_STATIC = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    if prefab_id == PREFAB_AMBER:
        return SanctumPrefab(PREFAB_AMBER, 2, 1, BASE_DYN, 1.26, 1.36, 1.26, 0.28)
    if prefab_id == PREFAB_EMERALD:
        return SanctumPrefab(PREFAB_EMERALD, 3, 2, BASE_DYN, 1.12, 1.12, 1.12, -0.36)
    if prefab_id == PREFAB_PEDESTAL:
        return SanctumPrefab(PREFAB_PEDESTAL, 4, 3, BASE_STATIC, 9.20, 0.78, 9.60, 0.00)
    if prefab_id == PREFAB_WALL_CRIMSON:
        return SanctumPrefab(PREFAB_WALL_CRIMSON, 6, 6, BASE_STATIC, 0.76, 4.80, 8.80, 0.00)
    if prefab_id == PREFAB_WALL_TEAL:
        return SanctumPrefab(PREFAB_WALL_TEAL, 7, 7, BASE_STATIC, 0.52, 4.80, 8.80, 0.00)
    if prefab_id == PREFAB_WALL_BACK:
        return SanctumPrefab(PREFAB_WALL_BACK, 9, 8, BASE_STATIC, 8.40, 4.80, 0.76, 0.00)
    if prefab_id == PREFAB_COLUMN:
        return SanctumPrefab(PREFAB_COLUMN, 5, 4, BASE_STATIC, 0.68, 4.46, 0.68, 0.00)
    if prefab_id == PREFAB_LIGHT_CANOPY:
        return SanctumPrefab(PREFAB_LIGHT_CANOPY, 8, 5, BASE_STATIC, 3.60, 0.18, 2.40, 0.00)
    if prefab_id == PREFAB_CHROME_ORB:
        return SanctumPrefab(PREFAB_CHROME_ORB, 10, 9, BASE_STATIC, 3.68, 0.04, 3.28, 0.00)
    if prefab_id == PREFAB_GOLD_ORB:
        return SanctumPrefab(PREFAB_GOLD_ORB, 2, 10, BASE_STATIC, 5.12, 0.27, 3.38, 0.00)
    return SanctumPrefab(PREFAB_MONOLITH, 1, 0, BASE_DYN, 2.06, 2.12, 1.38, -0.14)


def scene_spawn_from_prefab(
    mut world: World,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    prefab_id: UInt32,
    parent_entity: UInt64,
    lx: Float32,
    ly: Float32,
    lz: Float32,
    yaw_override: Float32 = 999.0,
) -> UInt64:
    """Spawns a Sanctum showcase prefab entity tagged with (IsA, prefab_id) schema pair."""
    var pf = sanctum_prefab_spec(prefab_id)
    var pair = make_schema_pair(REL_ISA, pf.prefab_id)
    var eff_yaw = pf.default_yaw if yaw_override > 900.0 else yaw_override
    return ecs_spawn_archetype(
        world.raw_mut(), alloc_fn, free_fn,
        pf.default_comp_mask, pair, parent_entity,
        lx, ly, lz, 0.0, 0.0, 0.0,
        pf.scale_x, pf.scale_y, pf.scale_z,
        eff_yaw, UInt32(pf.material_id), 0.0, UInt32(pf.mesh_asset_id),
    )


def scene_populate_default_scene(
    mut world: World,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    extra_ring_count: Int = 0,
) -> UInt64:
    """Populates the default Sanctum showcase hierarchy and records its root in SceneState."""
    var root = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_PEDESTAL, INVALID_ENTITY, 0.0, -0.05, 0.25)
    scene_set_root(world, root)
    var e1 = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_MONOLITH, root, 0.0, 1.44, -0.42)
    _ = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_AMBER, root, -2.26, 0.74, 0.20)
    _ = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_EMERALD, root, 2.22, 0.855, 0.0)

    if extra_ring_count >= 1:
        _ = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_WALL_CRIMSON, root, -3.72, 2.43, 0.0)
    if extra_ring_count >= 2:
        _ = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_WALL_TEAL, root, 3.62, 2.43, 0.0)
    if extra_ring_count >= 3:
        _ = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_WALL_BACK, root, 0.0, 2.43, -3.35)
    if extra_ring_count >= 4:
        _ = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_LIGHT_CANOPY, root, 0.0, 4.65, -0.40)
    if extra_ring_count >= 5:
        _ = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_COLUMN, root, -2.52, 2.28, -2.42)
    if extra_ring_count >= 6:
        _ = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_COLUMN, root, 2.52, 2.28, -2.42)
    if extra_ring_count >= 7:
        _ = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_CHROME_ORB, root, 0.0, 0.015, -0.35)
    if extra_ring_count >= 8:
        _ = scene_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_GOLD_ORB, root, -0.1291, 0.186, -0.35)

    for i in range(8, extra_ring_count):
        var pf_id = UInt32(((i - 8) % 3) + 1)
        var angle = Float32(i) * 0.78539816
        var rx = Float32(-1.8 + Float32((i - 8) % 4) * 1.20)
        var rz = Float32(-0.95 if (i - 8) < 4 else 0.95)
        var ry = Float32(0.55 + Float32(i % 2) * 0.35)
        var child = scene_spawn_from_prefab(world, alloc_fn, free_fn, pf_id, e1, rx, ry, rz, angle)
        if ecs_is_alive(world.raw(), child):
            var rec = world.raw().entities()[unsafe_offset=Int(entity_index(child))]
            var r = Int(rec.row_in_slab)
            slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = 0.48
            slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = 0.48
            slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = 0.48
    return e1


def verify_scene_prefab_layouts():
    comptime assert size_of[SanctumPrefab]() == 32, "SanctumPrefab must be 32 bytes"
