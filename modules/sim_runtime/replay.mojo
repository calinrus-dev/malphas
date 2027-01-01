"""Freestanding deterministic tick replay stream and FNV-64 ECS world checksums.

Lives in `modules/sim_runtime`: canonical little-endian binary codec into caller buffers
and pointer-free deterministic FNV-1a 64-bit world hashing in entity slot order.
"""

from std.memory import bitcast
from std.reflection import reflect
from std.sys import size_of
from input import FNV64_OFFSET_BASIS, fnv1a_64_mix_u8, fnv1a_64_mix_u32, fnv1a_64_mix_u64
from anim_runtime.skin_runtime import SKIN_RUNTIME_POSES, SkinRuntime, _has_pose, skin_runtime_get_slot, skin_runtime_state
from ecs import World
from ecs.archetype import INVALID_ENTITY, make_entity_id
from ecs.planar_meta import schema_hash_of
from ecs.registry import COMP_FLAG_INCOMPLETE, STORAGE_SPARSE_SET, STORAGE_TABLE_PLANAR_SOA
from ecs.slab import (
    COL_DATA_0, COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z, COL_PACKED_META,
    COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z, COL_VEL_X, COL_VEL_Y, COL_VEL_Z,
    COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z, COL_YAW,
    slab_col_f32, slab_col_u32, slab_has_col, slab_header,
)
from ecs.world import (
    EcsWorld, ecs_find_component_by_hash, ecs_get_dynamic_blob, ecs_get_planar_leaf_ptr, ecs_get_sparse_component,
    ecs_has_component,
)
from ecs.world_memory import _raw_bytes
from ecs.world_storage import ecs_hash_resource
from physics import (
    BODY_FLAG_ALIVE, BODY_FLAG_DYNAMIC, BODY_FLAG_KINEMATIC, BODY_FLAG_SLEEPING, BODY_FLAG_TRIGGER, PhysicsWorld,
)
from scene.scene_components import LevelColliderRef
from scene.scene_refs import AuthoredMeshRef, MeshAssetRef

comptime REPLAY_MAGIC: UInt64 = 0x3130303050524C4D  # "MLRP0001"
comptime REPLAY_VERSION: UInt32 = 1
comptime REPLAY_HEADER_BYTES: Int = 64
comptime REPLAY_EVENT_BYTES: Int = 32
comptime REPLAY_CHECKPOINT_BYTES: Int = 24


enum ReplayStatus(Copyable, Movable, Equatable):
    """Typed status codes for freestanding replay encode, decode, and verification."""
    case ok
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
            0, 0, 0, 0, FNV64_OFFSET_BASIS, FNV64_OFFSET_BASIS, FNV64_OFFSET_BASIS,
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
    return fnv1a_64_mix_u8(h, b)


@always_inline
def replay_fnv64_mix_u32(h_in: UInt64, v: UInt32) -> UInt64:
    return fnv1a_64_mix_u32(h_in, v)


@always_inline
def replay_fnv64_mix_u64(h_in: UInt64, v: UInt64) -> UInt64:
    return fnv1a_64_mix_u64(h_in, v)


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
def _fnv64_records(data: Span[UInt8, _]) -> UInt64:
    """FNV-1a over the bytes of records whose fields are all 4-byte words."""
    var h = FNV64_OFFSET_BASIS
    for off in range(0, len(data), 4):
        h = replay_fnv64_mix_u32(h, _get_u32_le(data, off))
    return h


@always_inline
def _put_u32_le[o: MutOrigin, //](dst: Span[UInt8, o], off: Int, v: UInt32):
    dst[off + 0] = UInt8(v & 0xFF)
    dst[off + 1] = UInt8((v >> 8) & 0xFF)
    dst[off + 2] = UInt8((v >> 16) & 0xFF)
    dst[off + 3] = UInt8((v >> 24) & 0xFF)


@always_inline
def _put_u64_le[o: MutOrigin, //](dst: Span[UInt8, o], off: Int, v: UInt64):
    _put_u32_le(dst, off, UInt32(v & 0xFFFFFFFF))
    _put_u32_le(dst, off + 4, UInt32((v >> 32) & 0xFFFFFFFF))


@always_inline
def _put_f32_le[o: MutOrigin, //](dst: Span[UInt8, o], off: Int, v: Float32):
    _put_u32_le(dst, off, bitcast[DType.uint32, 1](v))


@always_inline
def _get_u32_le(src: Span[UInt8, _], off: Int) -> UInt32:
    return (
        UInt32(src[off + 0]) | (UInt32(src[off + 1]) << 8)
        | (UInt32(src[off + 2]) << 16) | (UInt32(src[off + 3]) << 24)
    )


@always_inline
def _get_u64_le(src: Span[UInt8, _], off: Int) -> UInt64:
    return UInt64(_get_u32_le(src, off)) | (UInt64(_get_u32_le(src, off + 4)) << 32)


@always_inline
def _get_f32_le(src: Span[UInt8, _], off: Int) -> Float32:
    return bitcast[DType.float32, 1](_get_u32_le(src, off))


@always_inline
def _mix_vec3_cols(h_in: UInt64, slab: UInt64, row: Int, cx: Int, cy: Int, cz: Int) -> UInt64:
    var h = replay_fnv64_mix_f32(h_in, slab_col_f32(slab, cx)[unsafe_offset=row])
    h = replay_fnv64_mix_f32(h, slab_col_f32(slab, cy)[unsafe_offset=row])
    return replay_fnv64_mix_f32(h, slab_col_f32(slab, cz)[unsafe_offset=row])


def _mix_bytes(h: UInt64, bytes: Span[UInt8, _]) -> UInt64:
    var mixed = h
    for b in bytes:
        mixed = replay_fnv64_mix_u8(mixed, b)
    return mixed


def _sum_relations(raw: EcsWorld) -> UInt64:
    """Adds up the edges, because their order depends on which ones were removed before."""
    var total = UInt64(0)
    for i in range(Int(raw.relations.edge_used)):
        var edge = raw.relations.edges()[unsafe_offset=i]
        if edge.alive == 0: continue
        var h = replay_fnv64_mix_u64(FNV64_OFFSET_BASIS, raw.relations.types()[unsafe_offset=Int(edge.rel_id) - 1].name_hash)
        h = replay_fnv64_mix_u64(replay_fnv64_mix_u64(h, edge.source_entity), edge.target_entity)
        total += replay_fnv64_mix_u32(h, edge.payload_u32)
    return total


def _sum_components(raw: EcsWorld, entity: UInt64) -> UInt64:
    """Adds up the components from id 8 on, as ids follow registration. Padding and the ids of a session do not enter."""
    comptime MESH_ASSET_HASH = schema_hash_of[MeshAssetRef]()
    comptime MATERIAL_OFFSET = reflect[MeshAssetRef].field_offset[name="material"]()
    comptime LEVEL_REF_HASH = schema_hash_of[LevelColliderRef]()
    comptime SHAPE_OFFSET = reflect[LevelColliderRef].field_offset[name="shape_id"]()
    var total = UInt64(0)
    for cid in range(8, Int(raw.comp_count)):
        var desc = raw.comp_descs()[unsafe_offset=cid]
        var sparse = desc.storage_kind == STORAGE_SPARSE_SET
        var value = ecs_get_sparse_component(raw, entity, cid) if sparse else UInt64(0)
        if value == 0 and (sparse or not ecs_has_component(raw, entity, cid)):
            continue
        var h = replay_fnv64_mix_u64(FNV64_OFFSET_BASIS, desc.name_hash)
        var fields = Int(desc.field_desc_count) if (desc.flags & COMP_FLAG_INCOMPLETE) == 0 else 0
        if not sparse:
            value = ecs_get_dynamic_blob(raw, entity, cid)
        for k in range(fields):
            var field = raw.field_descs()[unsafe_offset=Int(desc.field_desc_start) + k]
            if desc.name_hash == MESH_ASSET_HASH and Int(field.byte_offset) == MATERIAL_OFFSET: continue
            if desc.name_hash == LEVEL_REF_HASH and Int(field.byte_offset) == SHAPE_OFFSET: continue
            var at = value + UInt64(field.byte_offset) if value != 0 else UInt64(0)
            if desc.storage_kind == STORAGE_TABLE_PLANAR_SOA:
                at = ecs_get_planar_leaf_ptr(raw, entity, cid, k)
            if at != 0:
                h = _mix_bytes(h, Span(unsafe_ptr=_raw_bytes(at), length=Int(field.byte_size)))
            else:  # A cold column that nobody wrote reads as zeros.
                for _ in range(Int(field.byte_size)): h = replay_fnv64_mix_u8(h, 0)
        total += h
    return total


def _mix_bodies(h_in: UInt64, physics: PhysicsWorld) -> UInt64:
    comptime KEPT = BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_KINEMATIC | BODY_FLAG_SLEEPING | BODY_FLAG_TRIGGER
    var h = h_in
    var columns: Array[Int, 14] = [
        physics.off_px, physics.off_py, physics.off_pz, physics.off_qx, physics.off_qy, physics.off_qz, physics.off_qw,
        physics.off_vx, physics.off_vy, physics.off_vz, physics.off_wx, physics.off_wy, physics.off_wz,
        physics.off_sleep_timer,
    ]
    for idx in range(Int(physics.high_water)):
        var flags = physics.u32_col(physics.off_flags)[unsafe_offset=idx] & KEPT
        h = replay_fnv64_mix_u32(h, flags)
        if (flags & BODY_FLAG_ALIVE) == 0: continue
        h = replay_fnv64_mix_u64(h, physics.u64_col(physics.off_entity)[unsafe_offset=idx])
        for c in range(len(columns)):
            h = replay_fnv64_mix_f32(h, physics.f32_col(columns[c])[unsafe_offset=idx])
    return h


def _sum_resources(raw: EcsWorld) -> UInt64:
    """Adds up the resources of a project that are `Hashable`, as slots follow registration."""
    var total = UInt64(0)
    for i in range(Int(raw.resource_count)): total += ecs_hash_resource(raw, i)
    return total


def _sum_poses(skin: SkinRuntime) -> UInt64:
    """Adds up the poses by entity, as which instance one gets follows the session. A slot without an entity goes by number."""
    var total = UInt64(0)
    for pose in range(SKIN_RUNTIME_POSES):
        if not _has_pose(skin, pose): continue
        var owner = skin_runtime_get_slot(skin, pose).owner
        var h = replay_fnv64_mix_u64(FNV64_OFFSET_BASIS, owner if owner != INVALID_ENTITY else UInt64(pose))
        var state = skin_runtime_state(skin, pose)
        for i in range(len(state)): h = replay_fnv64_mix_f32(h, state[i])
        total += h
    return total


def sim_state_hash(world: World, physics: PhysicsWorld, skin: SkinRuntime, tick: UInt64) -> UInt64:
    """Hash of a game after `tick` ticks, to compare runs of one binary. It leaves out resources that are not `Hashable`, and
    state that only shows in a later tick: contacts, joint impulses, queued motions, crossed cues and pending
    triggers."""
    var h = replay_fnv64_mix_u64(ecs_world_state_hash_fnv64(world), _sum_resources(world.raw()))
    h = _mix_bodies(replay_fnv64_mix_u64(h, tick), physics)
    return replay_fnv64_mix_u64(h, _sum_poses(skin))


def ecs_world_state_hash_fnv64(world: World) -> UInt64:
    """Hash of the live entities, their components and their relations. GPU slots, epochs and the mesh slots of a session
    do not enter."""
    ref raw = world.raw()
    var h = replay_fnv64_mix_u32(FNV64_OFFSET_BASIS, raw.alive_entity_count)
    guard raw.entities_ptr != 0 else:
        return h
    h = replay_fnv64_mix_u64(h, _sum_relations(raw))
    var authored_cid = ecs_find_component_by_hash(raw, schema_hash_of[AuthoredMeshRef]())
    var asset_cid = ecs_find_component_by_hash(raw, schema_hash_of[MeshAssetRef]())

    var ents = raw.entities()
    var limit = Int(raw.next_entity_index)
    if limit > Int(raw.max_entities):
        limit = Int(raw.max_entities)

    for idx in range(1, limit):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive() or rec.slab_ptr == 0:
            continue
        var slab = rec.slab_ptr
        var hdr = slab_header(slab)[]
        var row = Int(rec.row_in_slab)

        var entity = make_entity_id(UInt32(idx), raw.generation_of(idx))
        h = replay_fnv64_mix_u64(h, entity)
        h = replay_fnv64_mix_u64(h, hdr.comp_mask & 0xFF)
        h = replay_fnv64_mix_u64(h, _sum_components(raw, entity))
        if slab_has_col(hdr, COL_LOCAL_X):
            h = _mix_vec3_cols(h, slab, row, COL_LOCAL_X, COL_LOCAL_Y, COL_LOCAL_Z)
        if slab_has_col(hdr, COL_WORLD_X):
            h = _mix_vec3_cols(h, slab, row, COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z)
        if slab_has_col(hdr, COL_VEL_X):
            h = _mix_vec3_cols(h, slab, row, COL_VEL_X, COL_VEL_Y, COL_VEL_Z)
        if slab_has_col(hdr, COL_SCALE_X):
            h = _mix_vec3_cols(h, slab, row, COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z)
            h = replay_fnv64_mix_f32(h, slab_col_f32(slab, COL_YAW)[unsafe_offset=row])
            if not ecs_has_component(raw, entity, asset_cid):
                var meta = slab_col_u32(slab, COL_PACKED_META)[unsafe_offset=row]
                var named = ecs_has_component(raw, entity, authored_cid)
                h = replay_fnv64_mix_u32(h, meta & ~(UInt32(0xFFF) << 16) if named else meta)
        if slab_has_col(hdr, COL_DATA_0):
            h = replay_fnv64_mix_f32(h, slab_col_f32(slab, COL_DATA_0)[unsafe_offset=row])

    return h


@always_inline
def replay_encoded_size(event_count: Int, checkpoint_count: Int) -> Int:
    """Exact byte length of a canonical encoded replay stream, or -1 on invalid counts."""
    guard event_count >= 0 and checkpoint_count >= 0 else:
        return -1
    return REPLAY_HEADER_BYTES + event_count * REPLAY_EVENT_BYTES + checkpoint_count * REPLAY_CHECKPOINT_BYTES


def replay_encode[o: MutOrigin, //](
    header: ReplayHeader,
    events: Span[ReplayTickEvent, _],
    checkpoints: Span[ReplayCheckpoint, _],
    dst: Span[UInt8, o],
    mut out_written: Int,
) -> ReplayStatus:
    """Serializes header, tick events, and checkpoints into a caller-provided byte buffer."""
    out_written = 0
    var total = replay_encoded_size(len(events), len(checkpoints))
    guard total <= len(dst) else:
        return ReplayStatus.err_overflow
    var off = REPLAY_HEADER_BYTES
    for i in range(len(events)):
        var ev = events[i]
        _put_u32_le(dst, off + 0, ev.tick); _put_u32_le(dst, off + 4, ev.action_mask)
        _put_f32_le(dst, off + 8, ev.axis_x); _put_f32_le(dst, off + 12, ev.axis_y)
        _put_f32_le(dst, off + 16, ev.pointer_x); _put_f32_le(dst, off + 20, ev.pointer_y)
        _put_u32_le(dst, off + 24, ev.buttons); _put_u32_le(dst, off + 28, ev.pad)
        off += REPLAY_EVENT_BYTES
    for i in range(len(checkpoints)):
        var cp = checkpoints[i]
        _put_u32_le(dst, off + 0, cp.tick); _put_u32_le(dst, off + 4, cp.alive_count)
        _put_u64_le(dst, off + 8, cp.state_hash); _put_f32_le(dst, off + 16, cp.sim_time)
        _put_u32_le(dst, off + 20, cp.pad)
        off += REPLAY_CHECKPOINT_BYTES
    var payload_hash = _fnv64_records(dst[REPLAY_HEADER_BYTES:total])
    _put_u64_le(dst, 0, REPLAY_MAGIC); _put_u32_le(dst, 8, REPLAY_VERSION)
    _put_f32_le(dst, 12, header.fixed_dt); _put_u64_le(dst, 16, header.seed)
    _put_u32_le(dst, 24, header.tick_count); _put_u32_le(dst, 28, header.checkpoint_interval)
    _put_u32_le(dst, 32, UInt32(len(events))); _put_u32_le(dst, 36, UInt32(len(checkpoints)))
    _put_u64_le(dst, 40, header.initial_hash); _put_u64_le(dst, 48, header.final_hash)
    _put_u64_le(dst, 56, payload_hash)
    out_written = total
    return ReplayStatus.ok


def replay_decode[eo: MutOrigin, co: MutOrigin, //](
    src: Span[UInt8, _],
    mut out_header: ReplayHeader,
    out_events: Span[ReplayTickEvent, eo],
    out_checkpoints: Span[ReplayCheckpoint, co],
) -> ReplayStatus:
    """Deserializes and FNV-64-verifies a canonical replay buffer into caller storage."""
    out_header = ReplayHeader.empty()
    guard len(src) >= REPLAY_HEADER_BYTES else:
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
    guard total >= REPLAY_HEADER_BYTES and len(src) >= total else:
        return ReplayStatus.err_corrupt

    var actual_payload_hash = _fnv64_records(src[REPLAY_HEADER_BYTES:total])
    guard actual_payload_hash == _get_u64_le(src, 56) else:
        return ReplayStatus.err_corrupt

    guard ev_cnt <= len(out_events) and cp_cnt <= len(out_checkpoints) else:
        return ReplayStatus.err_overflow

    var off = REPLAY_HEADER_BYTES
    for i in range(ev_cnt):
        out_events[i] = ReplayTickEvent(
            _get_u32_le(src, off + 0), _get_u32_le(src, off + 4),
            _get_f32_le(src, off + 8), _get_f32_le(src, off + 12),
            _get_f32_le(src, off + 16), _get_f32_le(src, off + 20),
            _get_u32_le(src, off + 24), _get_u32_le(src, off + 28),
        )
        off += REPLAY_EVENT_BYTES

    for i in range(cp_cnt):
        out_checkpoints[i] = ReplayCheckpoint(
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
    recorded: Span[ReplayCheckpoint, _], replayed: Span[ReplayCheckpoint, _], mut out_first_mismatch_tick: UInt32
) -> ReplayStatus:
    """Compares recorded vs replayed tick checkpoints and reports the first diverging tick."""
    out_first_mismatch_tick = 0
    var shared = min(len(recorded), len(replayed))
    for i in range(shared):
        var rec = recorded[i]
        var rep = replayed[i]
        if rec.tick != rep.tick or rec.alive_count != rep.alive_count or rec.state_hash != rep.state_hash:
            out_first_mismatch_tick = rec.tick
            return ReplayStatus.err_mismatch

    if len(recorded) != len(replayed):
        out_first_mismatch_tick = recorded[shared].tick if len(recorded) > shared else replayed[shared].tick
        return ReplayStatus.err_mismatch

    return ReplayStatus.ok


def verify_replay_layouts():
    """Compile-time ABI layout assertions for replay binary records."""
    comptime assert size_of[ReplayHeader]() == REPLAY_HEADER_BYTES, "ReplayHeader must be 64 bytes"
    comptime assert size_of[ReplayTickEvent]() == REPLAY_EVENT_BYTES, "ReplayTickEvent must be 32 bytes"
    comptime assert size_of[ReplayCheckpoint]() == REPLAY_CHECKPOINT_BYTES, "ReplayCheckpoint must be 24 bytes"
