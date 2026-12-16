"""Freestanding keyframe scalar & transform property curve tracks (Step, Linear, EaseInOut, Cubic Hermite)."""

from std.sys import size_of
from math.vec import Vec3f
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

comptime CURVE_STEP: UInt32 = 0
comptime CURVE_LINEAR: UInt32 = 1
comptime CURVE_EASE_IN_OUT: UInt32 = 2
comptime CURVE_CUBIC_HERMITE: UInt32 = 3

comptime WRAP_CLAMP: UInt32 = 0
comptime WRAP_LOOP: UInt32 = 1
comptime WRAP_PING_PONG: UInt32 = 2


@fieldwise_init
struct ScalarKeyframe(Copyable, Movable, TrivialRegisterPassable):
    """16-byte scalar animation keyframe with incoming/outgoing Hermite tangents."""
    var time_s: Float32
    var value: Float32
    var in_tangent: Float32
    var out_tangent: Float32


@fieldwise_init
struct TransformKeyframe(Copyable, Movable, TrivialRegisterPassable):
    """32-byte 3D transform keyframe (position + uniform/non-uniform scale + yaw)."""
    var time_s: Float32
    var px: Float32
    var py: Float32
    var pz: Float32
    var sx: Float32
    var sy: Float32
    var sz: Float32
    var yaw: Float32


@always_inline
def curve_wrap_time(time_s: Float32, duration_s: Float32, wrap_mode: UInt32) -> Float32:
    if duration_s <= Float32(1e-6):
        return Float32(0.0)
    if wrap_mode == WRAP_CLAMP:
        return min(max(time_s, Float32(0.0)), duration_s)
    var cycles = time_s / duration_s
    var fl = Float32(Int32(cycles) - Int32(1 if Float32(Int32(cycles)) > cycles else 0))
    var frac = min(max(cycles - fl, Float32(0.0)), Float32(1.0))
    if wrap_mode == WRAP_PING_PONG:
        var cyc_i = Int32(fl)
        if (cyc_i & 1) != 0:
            return (Float32(1.0) - frac) * duration_s
    return frac * duration_s


@always_inline
def _smoothstep_t(t: Float32) -> Float32:
    var u = min(max(t, Float32(0.0)), Float32(1.0))
    return u * u * (Float32(3.0) - Float32(2.0) * u)


def eval_scalar_curve(
    keys: Pointer[ScalarKeyframe, ImmutAnyOrigin],
    key_count: Int,
    time_s: Float32,
    interp_mode: UInt32 = CURVE_LINEAR,
    wrap_mode: UInt32 = WRAP_CLAMP,
) -> Float32:
    """Evaluates a sorted scalar keyframe track in O(log K) with Step/Linear/EaseInOut/Hermite."""
    if key_count <= 0:
        return Float32(0.0)
    if key_count == 1:
        return keys[unsafe_offset=0].value
    var t0 = keys[unsafe_offset=0].time_s
    var t_end = keys[unsafe_offset=key_count - 1].time_s
    var t = t0 + curve_wrap_time(time_s - t0, max(t_end - t0, Float32(0.0)), wrap_mode)
    if t <= t0:
        return keys[unsafe_offset=0].value
    if t >= t_end:
        return keys[unsafe_offset=key_count - 1].value

    # Binary search largest index lo with keys[lo].time_s <= t
    var lo = 0
    var hi = key_count - 1
    while lo + 1 < hi:
        var mid = (lo + hi) >> 1
        if keys[unsafe_offset=mid].time_s <= t:
            lo = mid
        else:
            hi = mid
    var k0 = keys[unsafe_offset=lo]
    var k1 = keys[unsafe_offset=lo + 1]
    if interp_mode == CURVE_STEP:
        return k0.value
    var span = max(k1.time_s - k0.time_s, Float32(1e-6))
    var u = min(max((t - k0.time_s) / span, Float32(0.0)), Float32(1.0))
    if interp_mode == CURVE_LINEAR:
        return k0.value + (k1.value - k0.value) * u
    if interp_mode == CURVE_EASE_IN_OUT:
        var s = _smoothstep_t(u)
        return k0.value + (k1.value - k0.value) * s
    # Cubic Hermite spline
    var u2 = u * u
    var u3 = u2 * u
    var h00 = Float32(2.0) * u3 - Float32(3.0) * u2 + Float32(1.0)
    var h10 = u3 - Float32(2.0) * u2 + u
    var h01 = Float32(-2.0) * u3 + Float32(3.0) * u2
    var h11 = u3 - u2
    return h00 * k0.value + h10 * (k0.out_tangent * span) + h01 * k1.value + h11 * (k1.in_tangent * span)


def eval_transform_curve(
    keys: Pointer[TransformKeyframe, ImmutAnyOrigin],
    key_count: Int,
    time_s: Float32,
    interp_mode: UInt32 = CURVE_EASE_IN_OUT,
    wrap_mode: UInt32 = WRAP_LOOP,
) -> TransformKeyframe:
    """Evaluates a 3D transform keyframe track (position, scale, yaw) in O(log K)."""
    if key_count <= 0:
        return TransformKeyframe(0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 0.0)
    if key_count == 1:
        return keys[unsafe_offset=0]
    var t0 = keys[unsafe_offset=0].time_s
    var t_end = keys[unsafe_offset=key_count - 1].time_s
    var t = t0 + curve_wrap_time(time_s - t0, max(t_end - t0, Float32(0.0)), wrap_mode)
    if t <= t0:
        return keys[unsafe_offset=0]
    if t >= t_end:
        return keys[unsafe_offset=key_count - 1]

    var lo = 0
    var hi = key_count - 1
    while lo + 1 < hi:
        var mid = (lo + hi) >> 1
        if keys[unsafe_offset=mid].time_s <= t:
            lo = mid
        else:
            hi = mid
    var k0 = keys[unsafe_offset=lo]
    var k1 = keys[unsafe_offset=lo + 1]
    if interp_mode == CURVE_STEP:
        return k0
    var span = max(k1.time_s - k0.time_s, Float32(1e-6))
    var u = min(max((t - k0.time_s) / span, Float32(0.0)), Float32(1.0))
    var a = _smoothstep_t(u) if (interp_mode == CURVE_EASE_IN_OUT or interp_mode == CURVE_CUBIC_HERMITE) else u
    var om = Float32(1.0) - a
    return TransformKeyframe(
        t,
        k0.px * om + k1.px * a,
        k0.py * om + k1.py * a,
        k0.pz * om + k1.pz * a,
        k0.sx * om + k1.sx * a,
        k0.sy * om + k1.sy * a,
        k0.sz * om + k1.sz * a,
        k0.yaw * om + k1.yaw * a,
    )


def ecs_apply_transform_curve(
    mut world: EcsWorld,
    entity_id: UInt64,
    keys: Pointer[TransformKeyframe, ImmutAnyOrigin],
    key_count: Int,
    time_s: Float32,
    interp_mode: UInt32 = CURVE_EASE_IN_OUT,
    wrap_mode: UInt32 = WRAP_LOOP,
) -> Bool:
    """Applies evaluated TransformKeyframe directly to a live ECS entity with dirty-mask propagation."""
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


def verify_keyframe_layouts():
    comptime assert size_of[ScalarKeyframe]() == 16, "ScalarKeyframe must be 16 bytes"
    comptime assert size_of[TransformKeyframe]() == 32, "TransformKeyframe must be 32 bytes"
