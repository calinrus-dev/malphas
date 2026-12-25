"""Applies animation keyframe transform curves onto live ECS transform/render slabs."""

from animation.curves import (
    CURVE_EASE_IN_OUT,
    WRAP_LOOP,
    CurveInterp,
    CurveWrap,
    TransformKeyframe,
    eval_transform_curve,
)
from ecs.archetype import entity_index
from ecs.slab import (
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COL_YAW,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_has_col,
    slab_header,
    slab_mark_row_epoch,
)
from ecs.world_core import EcsWorld, ecs_is_alive
from ecs.world_mutate import ecs_set_local_pos


def ecs_apply_transform_curve(
    mut world: EcsWorld,
    entity_id: UInt64,
    keys: Pointer[TransformKeyframe, ImmAnyOrigin],
    key_count: Int,
    time_s: Float32,
    interp_mode: CurveInterp = CURVE_EASE_IN_OUT,
    wrap_mode: CurveWrap = WRAP_LOOP,
) -> Bool:
    """Evaluates a TransformKeyframe track and writes local pos/scale/yaw into a live ECS entity."""
    if not ecs_is_alive(world, entity_id) or key_count <= 0:
        return False
    var k = eval_transform_curve(keys, key_count, time_s, interp_mode, wrap_mode)
    ecs_set_local_pos(world, entity_id, k.px, k.py, k.pz)
    var rec = world.entities()[unsafe_offset=Int(entity_index(entity_id))]
    var row = Int(rec.row_in_slab)
    var hdr = slab_header(rec.slab_ptr)[]
    if slab_has_col(hdr, COL_SCALE_X):
        slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=row] = k.sx
        slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=row] = k.sy
        slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=row] = k.sz
    if slab_has_col(hdr, COL_YAW):
        slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=row] = k.yaw
    slab_mark_row_epoch(rec.slab_ptr, row, world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
    world.waves_dirty = 1
    return True
