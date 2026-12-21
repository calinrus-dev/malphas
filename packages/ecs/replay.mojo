"""Freestanding deterministic tick replay stream & FNV-64 ECS world checksums.

Strict Layer-1 freestanding Mojo 1.3 (`packages/ecs`, depends only on `ecs`/`math`):
zero OS, Python, FFI, or coroutine imports; canonical little-endian binary codec
into caller buffers; pointer-free deterministic FNV-1a 64-bit world hashing in slot order.
"""

from std.memory import bitcast
from std.sys import size_of
from ecs.archetype import make_entity_id
from ecs.slab import (
    COL_DATA_0, COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z, COL_PACKED_META,
    COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z, COL_VEL_X, COL_VEL_Y, COL_VEL_Z,
    COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z, COL_YAW,
    slab_col_f32, slab_col_u32, slab_has_col, slab_header,
)
from ecs.world_core import EcsWorld

comptime REPLAY_MAGIC: UInt64 = 0x3130303050524C4D  # "MLRP0001"
comptime REPLAY_VERSION: UInt32 = 1
comptime REPLAY_HEADER_BYTES: Int = 64
comptime REPLAY_EVENT_BYTES: Int = 32
comptime REPLAY_CHECKPOINT_BYTES: Int = 24
comptime REPLAY_FNV64_OFFSET: UInt64 = 0xCBF29CE484222325
comptime REPLAY_FNV64_PRIME: UInt64 = 0x100000001B3


enum ReplayStatus(Copyable, Movable, Equatable):
    """Typed status codes for freestanding replay encode, decode, and verification."""
    case ok
    case err_null
    case err_magic
    case err_version
    case err_overflow
    case err_corrupt
    case err_mismatch


@fieldwise_init
struct ReplayHeader(Copyable, Movable, TrivialRegisterPassable):
    """64-byte deterministic binary replay header (1 cache line, zero hidden padding)."""
    var magic: UInt64
    var version: UInt32
    var fixed_dt: Float32
    var seed: UInt64
    var tick_count: UInt32
    var checkpoint_interval: UInt32
    var event_count: UInt32
    var checkpoint_count: UInt32
    var initial_hash: UInt64
    var final_hash: UInt64
    var payload_hash: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(
            REPLAY_MAGIC, REPLAY_VERSION, Float32(1.0 / 60.0), 0,
            0, 0, 0, 0, REPLAY_FNV64_OFFSET, REPLAY_FNV64_OFFSET, REPLAY_FNV64_OFFSET,
        )


@fieldwise_init
struct ReplayTickEvent(Copyable, Movable, TrivialRegisterPassable):
    """32-byte fixed-layout deterministic tick input snapshot."""
    var tick: UInt32
    var action_mask: UInt32
    var axis_x: Float32
    var axis_y: Float32
    var pointer_x: Float32
    var pointer_y: Float32
    var buttons: UInt32
    var pad: UInt32

    @staticmethod
    @always_inline
    def empty(tick: UInt32 = 0) -> Self:
        return Self(tick, 0, 0.0, 0.0, 0.0, 0.0, 0, 0)


@fieldwise_init
struct ReplayCheckpoint(Copyable, Movable, TrivialRegisterPassable):
    """24-byte deterministic FNV-64 simulation state checkpoint."""
    var tick: UInt32
    var alive_count: UInt32
    var state_hash: UInt64
    var sim_time: Float32
    var pad: UInt32

    @staticmethod
    @always_inline
    def empty(tick: UInt32 = 0) -> Self:
        return Self(tick, 0, 0, 0.0, 0)


@always_inline
def replay_fnv64_mix_u8(h: UInt64, b: UInt8) -> UInt64:
    return (h ^ UInt64(b)) * REPLAY_FNV64_PRIME

@always_inline
def replay_fnv64_mix_u32(h_in: UInt64, v: UInt32) -> UInt64:
    var h = replay_fnv64_mix_u8(h_in, UInt8(v & 0xFF))
    h = replay_fnv64_mix_u8(h, UInt8((v >> 8) & 0xFF))
    h = replay_fnv64_mix_u8(h, UInt8((v >> 16) & 0xFF))
    return replay_fnv64_mix_u8(h, UInt8((v >> 24) & 0xFF))

@always_inline
def replay_fnv64_mix_u64(h_in: UInt64, v: UInt64) -> UInt64:
    return replay_fnv64_mix_u32(replay_fnv64_mix_u32(h_in, UInt32(v & 0xFFFFFFFF)), UInt32((v >> 32) & 0xFFFFFFFF))

@always_inline
def replay_fnv64_mix_f32(h_in: UInt64, v: Float32) -> UInt64:
    """Mixes IEEE-754 Float32 bits with canonical +0.0 and quiet NaN normalization."""
    var bits = bitcast[DType.uint32, 1](v)
    if bits == 0x80000000:
        bits = 0
    elif (bits & 0x7F800000) == 0x7F800000 and (bits & 0x007FFFFF) != 0:
        bits = 0x7FC00000
    return replay_fnv64_mix_u32(h_in, bits)

@always_inline
def _fnv64_bytes(ptr: Pointer[UInt8, ImmAnyOrigin], byte_len: Int) -> UInt64:
    var h = REPLAY_FNV64_OFFSET
    for i in range(byte_len):
        h = replay_fnv64_mix_u8(h, ptr[unsafe_offset=i])
    return h


@always_inline
def _put_u32_le(dst: Pointer[UInt8, MutUntrackedOrigin], off: Int, v: UInt32):
    dst[unsafe_offset=off + 0] = UInt8(v & 0xFF)
    dst[unsafe_offset=off + 1] = UInt8((v >> 8) & 0xFF)
    dst[unsafe_offset=off + 2] = UInt8((v >> 16) & 0xFF)
    dst[unsafe_offset=off + 3] = UInt8((v >> 24) & 0xFF)

@always_inline
def _put_u64_le(dst: Pointer[UInt8, MutUntrackedOrigin], off: Int, v: UInt64):
    _put_u32_le(dst, off, UInt32(v & 0xFFFFFFFF))
    _put_u32_le(dst, off + 4, UInt32((v >> 32) & 0xFFFFFFFF))

@always_inline
def _put_f32_le(dst: Pointer[UInt8, MutUntrackedOrigin], off: Int, v: Float32):
    _put_u32_le(dst, off, bitcast[DType.uint32, 1](v))

@always_inline
def _get_u32_le(src: Pointer[UInt8, ImmAnyOrigin], off: Int) -> UInt32:
    return (
        UInt32(src[unsafe_offset=off + 0]) | (UInt32(src[unsafe_offset=off + 1]) << 8)
        | (UInt32(src[unsafe_offset=off + 2]) << 16) | (UInt32(src[unsafe_offset=off + 3]) << 24)
    )

@always_inline
def _get_u64_le(src: Pointer[UInt8, ImmAnyOrigin], off: Int) -> UInt64:
    return UInt64(_get_u32_le(src, off)) | (UInt64(_get_u32_le(src, off + 4)) << 32)

@always_inline
def _get_f32_le(src: Pointer[UInt8, ImmAnyOrigin], off: Int) -> Float32:
    return bitcast[DType.float32, 1](_get_u32_le(src, off))


@always_inline
def _mix_vec3_cols(h_in: UInt64, slab: UInt64, row: Int, cx: Int, cy: Int, cz: Int) -> UInt64:
    var h = replay_fnv64_mix_f32(h_in, slab_col_f32(slab, cx)[unsafe_offset=row])
    h = replay_fnv64_mix_f32(h, slab_col_f32(slab, cy)[unsafe_offset=row])
    return replay_fnv64_mix_f32(h, slab_col_f32(slab, cz)[unsafe_offset=row])


def ecs_world_state_hash_fnv64(world: EcsWorld) -> UInt64:
    """Deterministic FNV-1a 64-bit world hash over alive entities and planar simulation state.

    Scans entity slots in ascending index order (1..next_entity_index), hashing alive count,
    entity handles, component masks, and canonicalized IEEE-754 local/world transforms,
    velocities, render scale/yaw/meta, and scalar data while ignoring transient pointers.
    """
    var h = replay_fnv64_mix_u32(REPLAY_FNV64_OFFSET, world.alive_entity_count)
    guard world.entities_ptr != 0 else:
        return h

    var ents = world.entities()
    var limit = Int(world.next_entity_index)
    if limit > Int(world.max_entities):
        limit = Int(world.max_entities)

    for idx in range(1, limit):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive() or rec.slab_ptr == 0:
            continue
        var slab = rec.slab_ptr
        var hdr = slab_header(slab)[]
        var row = Int(rec.row_in_slab)

        h = replay_fnv64_mix_u64(h, make_entity_id(UInt32(idx), rec.generation))
        h = replay_fnv64_mix_u64(h, hdr.comp_mask)
        if slab_has_col(hdr, COL_LOCAL_X):
            h = _mix_vec3_cols(h, slab, row, COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z)
        if slab_has_col(hdr, COL_WORLD_X):
            h = _mix_vec3_cols(h, slab, row, COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z)
        if slab_has_col(hdr, COL_VEL_X):
            h = _mix_vec3_cols(h, slab, row, COL_VEL_X, COL_VEL_Y, COL_VEL_Z)
        if slab_has_col(hdr, COL_SCALE_X):
            h = _mix_vec3_cols(h, slab, row, COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z)
            h = replay_fnv64_mix_f32(h, slab_col_f32(slab, COL_YAW)[unsafe_offset=row])
            h = replay_fnv64_mix_u32(h, slab_col_u32(slab, COL_PACKED_META)[unsafe_offset=row])
        if slab_has_col(hdr, COL_DATA_0):
            h = replay_fnv64_mix_f32(h, slab_col_f32(slab, COL_DATA_0)[unsafe_offset=row])

    return h


@always_inline
def replay_encoded_size(event_count: Int, checkpoint_count: Int) -> Int:
    """Exact byte length of a canonical encoded replay stream, or -1 on invalid counts."""
    guard event_count >= 0 and checkpoint_count >= 0 else:
        return -1
    return REPLAY_HEADER_BYTES + event_count * REPLAY_EVENT_BYTES + checkpoint_count * REPLAY_CHECKPOINT_BYTES


def replay_encode(
    header: ReplayHeader,
    events_ptr: Optional[Pointer[ReplayTickEvent, ImmAnyOrigin]],
    event_count: Int,
    checkpoints_ptr: Optional[Pointer[ReplayCheckpoint, ImmAnyOrigin]],
    checkpoint_count: Int,
    out_buf: Optional[Pointer[UInt8, MutUntrackedOrigin]],
    out_cap: Int,
    mut out_written: Int,
) -> ReplayStatus:
    """Serializes header, tick events, and checkpoints into a caller-provided byte buffer."""
    out_written = 0
    guard out_buf else:
        return ReplayStatus.err_null
    var dst = out_buf.value()
    guard event_count >= 0 and checkpoint_count >= 0 else:
        return ReplayStatus.err_corrupt
    guard event_count == 0 or Bool(events_ptr) else:
        return ReplayStatus.err_null
    guard checkpoint_count == 0 or Bool(checkpoints_ptr) else:
        return ReplayStatus.err_null

    var total = replay_encoded_size(event_count, checkpoint_count)
    guard total >= REPLAY_HEADER_BYTES and total <= out_cap else:
        return ReplayStatus.err_overflow
    var off = REPLAY_HEADER_BYTES
    if event_count > 0:
        var evs = events_ptr.value()
        for i in range(event_count):
            var ev = evs[unsafe_offset=i]
            _put_u32_le(dst, off + 0, ev.tick); _put_u32_le(dst, off + 4, ev.action_mask)
            _put_f32_le(dst, off + 8, ev.axis_x); _put_f32_le(dst, off + 12, ev.axis_y)
            _put_f32_le(dst, off + 16, ev.pointer_x); _put_f32_le(dst, off + 20, ev.pointer_y)
            _put_u32_le(dst, off + 24, ev.buttons); _put_u32_le(dst, off + 28, ev.pad)
            off += REPLAY_EVENT_BYTES
    if checkpoint_count > 0:
        var cps = checkpoints_ptr.value()
        for i in range(checkpoint_count):
            var cp = cps[unsafe_offset=i]
            _put_u32_le(dst, off + 0, cp.tick); _put_u32_le(dst, off + 4, cp.alive_count)
            _put_u64_le(dst, off + 8, cp.state_hash); _put_f32_le(dst, off + 16, cp.sim_time)
            _put_u32_le(dst, off + 20, cp.pad)
            off += REPLAY_CHECKPOINT_BYTES
    var pay_ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(dst) + REPLAY_HEADER_BYTES)
    var payload_hash = _fnv64_bytes(pay_ptr, total - REPLAY_HEADER_BYTES)
    _put_u64_le(dst, 0, REPLAY_MAGIC); _put_u32_le(dst, 8, REPLAY_VERSION)
    _put_f32_le(dst, 12, header.fixed_dt); _put_u64_le(dst, 16, header.seed)
    _put_u32_le(dst, 24, header.tick_count); _put_u32_le(dst, 28, header.checkpoint_interval)
    _put_u32_le(dst, 32, UInt32(event_count)); _put_u32_le(dst, 36, UInt32(checkpoint_count))
    _put_u64_le(dst, 40, header.initial_hash); _put_u64_le(dst, 48, header.final_hash)
    _put_u64_le(dst, 56, payload_hash)
    out_written = total
    return ReplayStatus.ok


def replay_decode(
    in_buf: Optional[Pointer[UInt8, ImmAnyOrigin]],
    in_len: Int,
    mut out_header: ReplayHeader,
    out_events: Optional[Pointer[ReplayTickEvent, MutUntrackedOrigin]],
    event_cap: Int,
    out_checkpoints: Optional[Pointer[ReplayCheckpoint, MutUntrackedOrigin]],
    checkpoint_cap: Int,
) -> ReplayStatus:
    """Deserializes and FNV-64-verifies a canonical replay buffer into caller storage."""
    out_header = ReplayHeader.empty()
    guard in_buf else:
        return ReplayStatus.err_null
    var src = in_buf.value()
    guard in_len >= REPLAY_HEADER_BYTES else:
        return ReplayStatus.err_corrupt

    var magic = _get_u64_le(src, 0)
    guard magic == REPLAY_MAGIC else:
        return ReplayStatus.err_magic
    var version = _get_u32_le(src, 8)
    guard version == REPLAY_VERSION else:
        return ReplayStatus.err_version

    var ev_cnt = Int(_get_u32_le(src, 32))
    var cp_cnt = Int(_get_u32_le(src, 36))
    var total = replay_encoded_size(ev_cnt, cp_cnt)
    guard total >= REPLAY_HEADER_BYTES and in_len >= total else:
        return ReplayStatus.err_corrupt

    var pay_ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(src) + REPLAY_HEADER_BYTES)
    var actual_payload_hash = _fnv64_bytes(pay_ptr, total - REPLAY_HEADER_BYTES)
    guard actual_payload_hash == _get_u64_le(src, 56) else:
        return ReplayStatus.err_corrupt

    guard ev_cnt <= event_cap and cp_cnt <= checkpoint_cap else:
        return ReplayStatus.err_overflow
    guard ev_cnt == 0 or Bool(out_events) else:
        return ReplayStatus.err_null
    guard cp_cnt == 0 or Bool(out_checkpoints) else:
        return ReplayStatus.err_null

    var off = REPLAY_HEADER_BYTES
    if ev_cnt > 0:
        var dst_evs = out_events.value()
        for i in range(ev_cnt):
            dst_evs[unsafe_offset=i] = ReplayTickEvent(
                _get_u32_le(src, off + 0), _get_u32_le(src, off + 4),
                _get_f32_le(src, off + 8), _get_f32_le(src, off + 12),
                _get_f32_le(src, off + 16), _get_f32_le(src, off + 20),
                _get_u32_le(src, off + 24), _get_u32_le(src, off + 28),
            )
            off += REPLAY_EVENT_BYTES

    if cp_cnt > 0:
        var dst_cps = out_checkpoints.value()
        for i in range(cp_cnt):
            dst_cps[unsafe_offset=i] = ReplayCheckpoint(
                _get_u32_le(src, off + 0), _get_u32_le(src, off + 4),
                _get_u64_le(src, off + 8), _get_f32_le(src, off + 16),
                _get_u32_le(src, off + 20),
            )
            off += REPLAY_CHECKPOINT_BYTES

    out_header = ReplayHeader(
        magic, version, _get_f32_le(src, 12), _get_u64_le(src, 16),
        _get_u32_le(src, 24), _get_u32_le(src, 28), UInt32(ev_cnt), UInt32(cp_cnt),
        _get_u64_le(src, 40), _get_u64_le(src, 48), actual_payload_hash,
    )
    return ReplayStatus.ok


def replay_verify_checkpoints(
    recorded_ptr: Optional[Pointer[ReplayCheckpoint, ImmAnyOrigin]],
    recorded_count: Int,
    replayed_ptr: Optional[Pointer[ReplayCheckpoint, ImmAnyOrigin]],
    replayed_count: Int,
    mut out_first_mismatch_tick: UInt32,
) -> ReplayStatus:
    """Compares recorded vs replayed tick checkpoints and reports the first diverging tick."""
    out_first_mismatch_tick = 0
    guard recorded_count >= 0 and replayed_count >= 0 else:
        return ReplayStatus.err_corrupt
    guard recorded_count == 0 or Bool(recorded_ptr) else:
        return ReplayStatus.err_null
    guard replayed_count == 0 or Bool(replayed_ptr) else:
        return ReplayStatus.err_null

    var shared = recorded_count if recorded_count < replayed_count else replayed_count
    if shared > 0:
        var recs = recorded_ptr.value()
        var reps = replayed_ptr.value()
        for i in range(shared):
            var rec = recs[unsafe_offset=i]
            var rep = reps[unsafe_offset=i]
            if rec.tick != rep.tick or rec.alive_count != rep.alive_count or rec.state_hash != rep.state_hash:
                out_first_mismatch_tick = rec.tick
                return ReplayStatus.err_mismatch

    if recorded_count != replayed_count:
        out_first_mismatch_tick = (
            recorded_ptr.value()[unsafe_offset=shared].tick
            if recorded_count > shared
            else replayed_ptr.value()[unsafe_offset=shared].tick
        )
        return ReplayStatus.err_mismatch

    return ReplayStatus.ok


def verify_replay_layouts():
    """Compile-time ABI layout assertions for replay binary records."""
    comptime assert size_of[ReplayHeader]() == REPLAY_HEADER_BYTES, "ReplayHeader must be 64 bytes"
    comptime assert size_of[ReplayTickEvent]() == REPLAY_EVENT_BYTES, "ReplayTickEvent must be 32 bytes"
    comptime assert size_of[ReplayCheckpoint]() == REPLAY_CHECKPOINT_BYTES, "ReplayCheckpoint must be 24 bytes"
