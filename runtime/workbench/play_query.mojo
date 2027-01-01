"""JSON replies about a Play session for agents: its state, state hash, role kinematics and Console pages."""

from abi.host import FrameState
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import COL_VEL_X, COL_VEL_Y, COL_VEL_Z, slab_col_f32, slab_has_col, slab_header
from ecs.world import ecs_get_telemetry
from scene.scene_refs import MAX_SCENE_ROLE_SLOTS, ecs_resolve_role, ecs_role_bindings, ecs_role_hash_bytes
from sim_runtime import TapeMode
from sim_runtime.replay import ecs_world_state_hash_fnv64, sim_state_hash
from workbench.project_systems import systems_status
from workbench.scene_query import _error, _number, role_name
from workbench.state import (
    EDITOR_MODE_EDIT, EDITOR_MODE_PAUSED, LOG_CAP, LOG_ERR, LOG_WARN, EditorWorldState, editor_log_at, editor_log_count,
)
from workbench.state_fmt import LabelText, fmt_bytes, fmt_f32, fmt_json_text, fmt_str, fmt_u64, text_ptr

comptime LOG_NEWEST: UInt32 = 0xFFFFFFFF  # Default offset: the page that ends at the newest line.
comptime LOG_PAGE_LINES: UInt32 = 16  # Fits one reply even if every byte needs an escape.


def _vector(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, x: Float32, y: Float32, z: Float32):
    fmt_str(buf, pos, cap, "[")
    _number(buf, pos, cap, x, 4); fmt_str(buf, pos, cap, ",")
    _number(buf, pos, cap, y, 4); fmt_str(buf, pos, cap, ",")
    _number(buf, pos, cap, z, 4)
    fmt_str(buf, pos, cap, "]")


def ai_serialize_play_state_json(
    state: EditorWorldState, frame: FrameState, role: LabelText[32],
    out_buf: Pointer[UInt8, MutUntrackedOrigin], capacity: Int,
):
    """Emit the session state, a hash of the game and the kinematics of `role`, or of every bound role if it is empty."""
    var cap = min(capacity, 4094)
    var pos = 0
    var playing = state.mode != EDITOR_MODE_EDIT
    fmt_str(out_buf, pos, cap, '{"ok":true,"tool":"play_state","playing":')
    fmt_str(out_buf, pos, cap, "true" if playing else "false")
    fmt_str(out_buf, pos, cap, ',"paused":')
    fmt_str(out_buf, pos, cap, "true" if state.mode == EDITOR_MODE_PAUSED else "false")
    fmt_str(out_buf, pos, cap, ',"tick":')
    fmt_u64(out_buf, pos, cap, state.clock.ticks)
    fmt_str(out_buf, pos, cap, ',"pending_ticks":')
    fmt_u64(out_buf, pos, cap, UInt64(state.pie_steps))
    fmt_str(out_buf, pos, cap, ',"generation":')
    fmt_u64(out_buf, pos, cap, UInt64(state.systems_generation))
    fmt_str(out_buf, pos, cap, ',"systems_status":"')
    fmt_str(out_buf, pos, cap, systems_status(state, frame)[0])
    fmt_str(out_buf, pos, cap, '","tape":{"mode":"')  # The last one after it ended. `mismatch_tick` is 0 unless a replay differs.
    match state.tape.mode:
        case TapeMode.idle: fmt_str(out_buf, pos, cap, "idle")
        case TapeMode.recording: fmt_str(out_buf, pos, cap, "recording")
        case TapeMode.recorded: fmt_str(out_buf, pos, cap, "recorded")
        case TapeMode.replaying: fmt_str(out_buf, pos, cap, "replaying")
        case TapeMode.replayed: fmt_str(out_buf, pos, cap, "replayed")
        case TapeMode.diverged: fmt_str(out_buf, pos, cap, "diverged")
    fmt_str(out_buf, pos, cap, '","file":"'); fmt_bytes(out_buf, pos, cap, state.tape_file.ptr(), state.tape_file.length)
    fmt_str(out_buf, pos, cap, '","ticks":'); fmt_u64(out_buf, pos, cap, UInt64(state.tape.ticks))
    fmt_str(out_buf, pos, cap, ',"bytes":'); fmt_u64(out_buf, pos, cap, UInt64(state.tape.size()))
    fmt_str(out_buf, pos, cap, ',"mismatch_tick":'); fmt_u64(out_buf, pos, cap, UInt64(state.tape.mismatch))
    fmt_str(out_buf, pos, cap, '},"state_hash":"')  # As text, because many JSON readers round integers above 2^53.
    var hash = sim_state_hash(state.ecs, state.physics, state.skin, state.clock.ticks) if playing else ecs_world_state_hash_fnv64(state.ecs)
    fmt_u64(out_buf, pos, cap, hash)
    fmt_str(out_buf, pos, cap, '","error_count":')
    fmt_u64(out_buf, pos, cap, UInt64(state.log_errors))
    fmt_str(out_buf, pos, cap, ',"roles":[')
    var wanted = ecs_role_hash_bytes(role.ptr(), role.length) if role.length > 0 else UInt64(0)
    var bindings = ecs_role_bindings(state.ecs)
    ref raw = state.ecs.raw()
    var first = True
    for slot in range(MAX_SCENE_ROLE_SLOTS):
        var bound = bindings.get_role(slot)
        if bound == 0 or (wanted != 0 and bound != wanted):
            continue
        var eid = ecs_resolve_role(state.ecs, bound)
        if eid == INVALID_ENTITY:
            continue
        if not first: fmt_str(out_buf, pos, cap, ",")
        first = False
        fmt_str(out_buf, pos, cap, '{"role":"')
        if wanted != 0:
            fmt_json_text(out_buf, pos, cap, role.ptr(), role.length)
        else:
            role_name(state, bound, out_buf, pos, cap)
        fmt_str(out_buf, pos, cap, '","entity_id":')
        fmt_u64(out_buf, pos, cap, UInt64(entity_index(eid)))
        var tel = ecs_get_telemetry(raw, eid)
        fmt_str(out_buf, pos, cap, ',"position":')
        _vector(out_buf, pos, cap, tel.world_x, tel.world_y, tel.world_z)
        var rec = raw.entities()[unsafe_offset=Int(entity_index(eid))]
        var row = Int(rec.row_in_slab)
        var moves = slab_has_col(slab_header(rec.slab_ptr)[], COL_VEL_X)  # No Velocity column reads as zero.
        fmt_str(out_buf, pos, cap, ',"velocity":')
        _vector(
            out_buf, pos, cap,
            slab_col_f32(rec.slab_ptr, COL_VEL_X)[unsafe_offset=row] if moves else Float32(0),
            slab_col_f32(rec.slab_ptr, COL_VEL_Y)[unsafe_offset=row] if moves else Float32(0),
            slab_col_f32(rec.slab_ptr, COL_VEL_Z)[unsafe_offset=row] if moves else Float32(0),
        )
        fmt_str(out_buf, pos, cap, "}")
    fmt_str(out_buf, pos, cap, "]}")
    if pos < capacity:
        out_buf[unsafe_offset=pos] = 0


def ai_serialize_log_json(
    state: EditorWorldState, out_buf: Pointer[UInt8, MutUntrackedOrigin], capacity: Int,
    offset: UInt32 = LOG_NEWEST, limit: UInt32 = LOG_PAGE_LINES,
) -> Int:
    """Emit Console lines from line `offset`, or the newest page by default, oldest first. Return zero on error."""
    var cap = min(capacity, 4094)
    if limit == 0 or limit > UInt32(LOG_CAP):
        return _error(out_buf, cap, '{"ok":false,"error":"invalid_page"}')
    var total = Int(state.log_total)
    var kept = total - editor_log_count(state)  # The oldest line still in the ring.
    var at = min(max(Int(offset) if offset != LOG_NEWEST else total - Int(limit), kept), total)
    var last = min(at + Int(limit), total)
    var pos = 0
    fmt_str(out_buf, pos, cap, '{"ok":true,"tool":"read_log","total":')
    fmt_u64(out_buf, pos, cap, UInt64(total))
    fmt_str(out_buf, pos, cap, ',"lines":[')
    var first = True
    while at < last:
        var start = pos
        var line = editor_log_at(state, at - kept)
        if not first: fmt_str(out_buf, pos, cap, ",")
        fmt_str(out_buf, pos, cap, '{"line":')
        fmt_u64(out_buf, pos, cap, UInt64(at))
        fmt_str(out_buf, pos, cap, ',"time_s":')
        fmt_f32(out_buf, pos, cap, line.time_s, 2)
        fmt_str(out_buf, pos, cap, ',"level":"')
        fmt_str(out_buf, pos, cap, "error" if line.level == LOG_ERR else ("warning" if line.level == LOG_WARN else "info"))
        fmt_str(out_buf, pos, cap, '","text":"')
        fmt_json_text(out_buf, pos, cap, text_ptr(line.text), Int(line.length))
        fmt_str(out_buf, pos, cap, '"}')
        # Roll back a line that leaves no room for the closing `next_offset`.
        if pos + len(StaticString('],"next_offset":4294967295}').as_bytes()) >= cap:
            pos = start
            break
        first = False
        at += 1
    fmt_str(out_buf, pos, cap, '],"next_offset":')
    fmt_u64(out_buf, pos, cap, UInt64(at))
    fmt_str(out_buf, pos, cap, "}")
    out_buf[unsafe_offset=pos] = 0
    return pos
