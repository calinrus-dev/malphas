from ecs.archetype import entity_index
from ecs.slab import (
    COL_PACKED_META, COL_YAW, COMP_DISABLED, COMP_PREFAB, COMP_RENDER,
    DIRTY_CH_EDITOR, DIRTY_CH_RENDER, DIRTY_CH_XFORM, slab_col_f32, slab_col_u32,
    slab_header, slab_mark_row_epoch, unpack_mesh_asset_id,
)
from ecs.world import EcsWorld, ecs_get_pos_checked, ecs_is_alive, ecs_set_local_pos
from input import InputActionMap


# Exact generation-zero handles saved in main.mscene. Never follow a recycled index.
comptime CUBE: UInt64 = 2
comptime SPHERE: UInt64 = 3


def _matches(world: EcsWorld, entity: UInt64, mesh: UInt32) -> Bool:
    if not ecs_is_alive(world, entity):
        return False
    var rec = world.entities()[unsafe_offset=Int(entity_index(entity))]
    var mask = slab_header(rec.slab_ptr)[].comp_mask
    if (mask & (COMP_DISABLED | COMP_PREFAB)) != 0 or (mask & COMP_RENDER) == 0:
        return False
    var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
    return unpack_mesh_asset_id(meta) == mesh


def Spin(mut world: EcsWorld, dt: Float32):
    """Turn the cube one radian per second about its local Y axis."""
    if not _matches(world, CUBE, 0):
        return
    var rec = world.entities()[unsafe_offset=Int(entity_index(CUBE))]
    var row = Int(rec.row_in_slab)
    var angles = slab_col_f32(rec.slab_ptr, COL_YAW)
    var yaw = angles[unsafe_offset=row] + dt
    comptime turn = Float32(6.28318530718)
    angles[unsafe_offset=row] = yaw - turn if yaw >= turn else yaw
    slab_mark_row_epoch(rec.slab_ptr, row, world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)


def MoveWithInput(mut world: EcsWorld, keys: InputActionMap, dt: Float32):
    """Move along X (D/A) and negative Z (W/S) at two units per second."""
    var move = keys.axis_2d(0, 1, True)
    if (move[0] == 0 and move[1] == 0) or not _matches(world, SPHERE, 1):
        return
    var x: Float32 = 0
    var y: Float32 = 0
    var z: Float32 = 0
    if ecs_get_pos_checked(world, SPHERE, x, y, z):
        var step = 2 * dt
        # The checked setter marks the transform channel consumed by the GPU upload ring.
        ecs_set_local_pos(world, SPHERE, x + step * move[0], y, z - step * move[1])


def tick(mut world: EcsWorld, keys: InputActionMap, dt: Float32):
    if dt > 0:
        Spin(world, dt)
        MoveWithInput(world, keys, dt)
