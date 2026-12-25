"""Bulk position sync between caller SoA buffers and bodies, with no writes for sleeping ones."""

from std.bit import pop_count
from std.memory import pack_bits
from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import TileBool
from .broadphase import LANES
from .types import BODY_COORD_LIMIT, BODY_FLAG_ALIVE, BODY_FLAG_DIRTY_OUT, _vec3_within, body_handle_index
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


@always_inline
def _copy_lanes(dst: Pointer[Float32, MutUntrackedOrigin], i: Int, lanes: TileBool, v: TileF32):
    dst.unsafe_store[width=TILE_WIDTH](i, lanes.select(v, dst.unsafe_load[width=TILE_WIDTH](i)))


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

    for first in range(0, count, TILE_WIDTH):
        var base = body_handle_index(handles[unsafe_offset=first])
        var bits = UInt64(0)
        if (
            count - first >= TILE_WIDTH and base + TILE_WIDTH <= world.high_water
            and handles.unsafe_load[width=TILE_WIDTH](first).cast[DType.uint32]().eq(LANES + UInt32(base)).reduce_and()
        ):
            # Eight bodies in a row, as they come from a world filled in order
            var f = wfl.unsafe_load[width=TILE_WIDTH](base)
            var gen = (handles.unsafe_load[width=TILE_WIDTH](first) >> 32).cast[DType.uint32]()
            var moved = (
                (f & (BODY_FLAG_ALIVE | BODY_FLAG_DIRTY_OUT)).eq(BODY_FLAG_ALIVE | BODY_FLAG_DIRTY_OUT)
                & world.u32_col(world.off_gen).unsafe_load[width=TILE_WIDTH](base).eq(gen)
            )
            bits = UInt64(pack_bits(moved))
            if bits != 0:
                _copy_lanes(dst_px, first, moved, wpx.unsafe_load[width=TILE_WIDTH](base))
                _copy_lanes(dst_py, first, moved, wpy.unsafe_load[width=TILE_WIDTH](base))
                _copy_lanes(dst_pz, first, moved, wpz.unsafe_load[width=TILE_WIDTH](base))
                wfl.unsafe_store[width=TILE_WIDTH](base, moved.select(f & ~BODY_FLAG_DIRTY_OUT, f))
        else:
            comptime for k in range(TILE_WIDTH):
                var i = first + k
                if i >= count or not physics_is_alive(world, handles[unsafe_offset=i]):
                    continue
                var idx = body_handle_index(handles[unsafe_offset=i])
                var flg = wfl[unsafe_offset=idx]
                if (flg & BODY_FLAG_DIRTY_OUT) == 0:
                    continue
                dst_px[unsafe_offset=i] = wpx[unsafe_offset=idx]
                dst_py[unsafe_offset=i] = wpy[unsafe_offset=idx]
                dst_pz[unsafe_offset=i] = wpz[unsafe_offset=idx]
                wfl[unsafe_offset=idx] = flg & ~BODY_FLAG_DIRTY_OUT
                bits |= UInt64(1) << UInt64(k)
        if bits != 0:
            dst_dirty_bits[unsafe_offset=first >> 6] |= bits << UInt64(first & 63)
            written += Int(pop_count(bits))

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
