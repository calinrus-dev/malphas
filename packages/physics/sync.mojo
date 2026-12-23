"""Bulk position sync between caller SoA buffers and bodies, with no writes for sleeping ones."""

from math.vec import Vec3f
from .types import BODY_COORD_LIMIT, BODY_FLAG_DIRTY_OUT, _vec3_within, body_handle_index
from .world import PhysicsWorld, physics_is_alive, physics_set_position


def physics_sync_from_soa(
    mut world: PhysicsWorld,
    handles: Pointer[UInt64, ImmAnyOrigin],
    src_px: Pointer[Float32, ImmAnyOrigin],
    src_py: Pointer[Float32, ImmAnyOrigin],
    src_pz: Pointer[Float32, ImmAnyOrigin],
    dirty_bits: Pointer[UInt64, ImmAnyOrigin],
    count: Int,
) -> Int:
    """Teleports the bodies whose dirty bit is set to the caller's positions."""
    var synced = 0
    for i in range(count):
        if ((dirty_bits[unsafe_offset=i >> 6] >> UInt64(i & 63)) & 1) == 0:
            continue
        var pos = Vec3f(src_px[unsafe_offset=i], src_py[unsafe_offset=i], src_pz[unsafe_offset=i])
        if not physics_is_alive(world, handles[unsafe_offset=i]) or not _vec3_within(pos, BODY_COORD_LIMIT):
            continue
        physics_set_position(world, handles[unsafe_offset=i], pos)
        synced += 1
    return synced


def physics_sync_to_soa(
    mut world: PhysicsWorld,
    handles: Pointer[UInt64, ImmAnyOrigin],
    dst_px: Pointer[Float32, MutUntrackedOrigin],
    dst_py: Pointer[Float32, MutUntrackedOrigin],
    dst_pz: Pointer[Float32, MutUntrackedOrigin],
    dst_dirty_bits: Pointer[UInt64, MutUntrackedOrigin],
    count: Int,
) -> Int:
    """Bulk-copies the bodies that moved since the last sync. A body that falls asleep is written
    once more with its resting position, then costs no writes until it wakes."""
    var written = 0
    var wpx = world.f32_col(world.off_px)
    var wpy = world.f32_col(world.off_py)
    var wpz = world.f32_col(world.off_pz)
    var wfl = world.u32_col(world.off_flags)

    for i in range(count):
        var h = handles[unsafe_offset=i]
        if not physics_is_alive(world, h):
            continue
        var idx = body_handle_index(h)
        var flg = wfl[unsafe_offset=idx]
        if (flg & BODY_FLAG_DIRTY_OUT) == 0:
            continue
        dst_px[unsafe_offset=i] = wpx[unsafe_offset=idx]
        dst_py[unsafe_offset=i] = wpy[unsafe_offset=idx]
        dst_pz[unsafe_offset=i] = wpz[unsafe_offset=idx]
        dst_dirty_bits[unsafe_offset=i >> 6] |= UInt64(1) << UInt64(i & 63)
        wfl[unsafe_offset=idx] = flg & ~BODY_FLAG_DIRTY_OUT
        written += 1

    world.stats.sync_written = UInt32(written)
    return written


def physics_sync_from_spans[ho: ImmOrigin, xo: ImmOrigin, yo: ImmOrigin, zo: ImmOrigin, do: ImmOrigin](
    mut world: PhysicsWorld,
    handles: Span[UInt64, ho],
    src_px: Span[Float32, xo],
    src_py: Span[Float32, yo],
    src_pz: Span[Float32, zo],
    dirty_bits: Span[UInt64, do],
) -> Int:
    var n = min(len(handles), min(len(src_px), min(len(src_py), len(src_pz))))
    if n <= 0 or len(dirty_bits) * 64 < n:
        return 0
    return physics_sync_from_soa(
        world,
        Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(handles.unsafe_ptr())),
        Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(src_px.unsafe_ptr())),
        Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(src_py.unsafe_ptr())),
        Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(src_pz.unsafe_ptr())),
        Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(dirty_bits.unsafe_ptr())),
        n,
    )


def physics_sync_to_spans[ho: ImmOrigin, xo: MutOrigin, yo: MutOrigin, zo: MutOrigin, do: MutOrigin](
    mut world: PhysicsWorld,
    handles: Span[UInt64, ho],
    dst_px: Span[Float32, xo],
    dst_py: Span[Float32, yo],
    dst_pz: Span[Float32, zo],
    dst_dirty_bits: Span[UInt64, do],
) -> Int:
    var n = min(len(handles), min(len(dst_px), min(len(dst_py), len(dst_pz))))
    if n <= 0 or len(dst_dirty_bits) * 64 < n:
        return 0
    return physics_sync_to_soa(
        world,
        Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(handles.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(dst_px.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(dst_py.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(dst_pz.unsafe_ptr())),
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dst_dirty_bits.unsafe_ptr())),
        n,
    )
