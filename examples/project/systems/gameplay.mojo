from ecs.archetype import INVALID_ENTITY, entity_index
from scene.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_get_authored_mesh, ecs_has_role_binding, ecs_resolve_role
from ecs.slab import (
    COL_PACKED_META, COL_YAW, COMP_DISABLED, COMP_PREFAB, COMP_RENDER,
    DIRTY_CH_EDITOR, DIRTY_CH_RENDER, DIRTY_CH_XFORM, slab_col_f32, slab_col_u32,
    slab_header, slab_mark_row_epoch, unpack_mesh_asset_id,
)
from ecs import World
from ecs.world import ecs_get_pos_checked, ecs_is_alive, ecs_set_local_pos
from input import InputActionMap


# Legacy fallback handles for scenes authored without SceneRoleBindings. Never follow a recycled index.
comptime CUBE: UInt64 = 2
comptime SPHERE: UInt64 = 3
comptime KIND_CUBE: UInt32 = 1
comptime KIND_SPHERE: UInt32 = 2


def _matches_legacy(world: World, entity: UInt64, legacy_slot: UInt32, mesh_kind: UInt32) -> Bool:
    ref raw = world.raw()
    if not ecs_is_alive(raw, entity):
        return False
    var rec = raw.entities()[unsafe_offset=Int(entity_index(entity))]
    var mask = slab_header(rec.slab_ptr)[].comp_mask
    if (mask & (COMP_DISABLED | COMP_PREFAB)) != 0 or (mask & COMP_RENDER) == 0:
        return False
    var authored = ecs_get_authored_mesh(raw, entity)
    if authored != 0:
        return authored == mesh_kind
    var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
    return unpack_mesh_asset_id(meta) == legacy_slot


def _resolve_target(world: World, role: UInt64, legacy_entity: UInt64, legacy_slot: UInt32, mesh_kind: UInt32) -> UInt64:
    ref raw = world.raw()
    if ecs_has_role_binding(raw, role):
        # Explicit authored binding exists: never silently fall back to a recycled index if deleted.
        return ecs_resolve_role(raw, role)
    return legacy_entity if _matches_legacy(world, legacy_entity, legacy_slot, mesh_kind) else INVALID_ENTITY


def Spin(mut world: World, dt: Float32):
    """Turn the bound cube one radian per second about its local Y axis."""
    var target = _resolve_target(world, ROLE_SPIN, CUBE, 0, KIND_CUBE)
    if target == INVALID_ENTITY:
        return
    ref raw = world.raw_mut()
    var rec = raw.entities()[unsafe_offset=Int(entity_index(target))]
    var row = Int(rec.row_in_slab)
    var angles = slab_col_f32(rec.slab_ptr, COL_YAW)
    var yaw = angles[unsafe_offset=row] + dt
    comptime turn = Float32(6.28318530718)
    angles[unsafe_offset=row] = yaw - turn if yaw >= turn else yaw
    slab_mark_row_epoch(rec.slab_ptr, row, raw.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)


def MoveWithInput(mut world: World, keys: InputActionMap, dt: Float32):
    """Move the bound sphere along X (D/A) and negative Z (W/S) at two units per second."""
    var move = keys.axis_2d(0, 1, True)
    if move[0] == 0 and move[1] == 0:
        return
    var target = _resolve_target(world, ROLE_MOVE, SPHERE, 1, KIND_SPHERE)
    if target == INVALID_ENTITY:
        return
    ref raw = world.raw_mut()
    var x: Float32 = 0
    var y: Float32 = 0
    var z: Float32 = 0
    if ecs_get_pos_checked(raw, target, x, y, z):
        var step = 2 * dt
        # The checked setter marks the transform channel consumed by the GPU upload ring.
        ecs_set_local_pos(raw, target, x + step * move[0], y, z - step * move[1])


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    if dt > 0:
        Spin(world, dt)
        MoveWithInput(world, keys, dt)
