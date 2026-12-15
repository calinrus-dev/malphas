from std.utils import StaticTuple
from abi.host import (
    AI_STATE_IDLE,
    AI_STATE_STREAMING,
    AI_STATE_THINKING,
    AI_STATE_TOOL_WAIT,
    AiBridgeTable,
    AiStatus,
    AllocPagesFn,
    FrameState,
    FreePagesFn,
)
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.slab import (
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COL_YAW,
    COMP_DISABLED,
    COMP_PREFAB,
    COMP_RENDER,
    COMP_VELOCITY,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_has_col,
    slab_header,
    slab_mark_row_epoch,
)
from ecs.world import (
    PREFAB_AMBER,
    PREFAB_EMERALD,
    PREFAB_MONOLITH,
    PREFAB_PEDESTAL,
    ecs_despawn_recursive,
    ecs_get_telemetry,
    ecs_is_alive,
    ecs_set_local_pos,
    ecs_spawn_from_prefab,
    ecs_spawn_next_workbench_entity,
    ecs_transition_component,
)
from ui.ui import ui_parse_f32_bytes, ui_parse_hex_color, ui_set_theme
from editor.inspector import inspector_write_field_f32
from editor.play_session import pie_enter, pie_stop, pie_toggle_pause, scene_load_default, scene_save_default
from editor.scene_tree import scene_is_hidden, scene_toggle_visibility
from editor.state import (
    AI_ROLE_ASSISTANT,
    AI_ROLE_TOOL,
    EDITOR_MODE_EDIT,
    LOG_INFO,
    LOG_WARN,
    VIEW_MODE_2D,
    VIEW_MODE_3D,
    VIEW_MODE_UI,
    EditorWorldState,
    ai_chat_append_bytes,
    ai_chat_append_str,
    editor_set_custom_accent,
    editor_set_status,
    fmt_bytes,
    fmt_f32,
    fmt_i32,
    fmt_str,
    fmt_string,
    fmt_u64,
    prefab_display_name,
)
from editor.undo import undo_apply_redo, undo_apply_undo, undo_push


# =========================================================================
# Freestanding Zero-Alloc Minimal JSON Field Extractors
# =========================================================================
def _json_find_val_start(
    ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, key: StringSlice
) -> Int:
    var kb = key.as_bytes()
    var klen = len(kb)
    if klen == 0 or length < klen + 4:
        return -1
    var i = 0
    while i + klen + 2 < length:
        if ptr[unsafe_offset=i] == 34:  # '"'
            var ok = True
            for j in range(klen):
                if ptr[unsafe_offset=i + 1 + j] != kb[j]:
                    ok = False
                    break
            if ok and ptr[unsafe_offset=i + 1 + klen] == 34:
                var p = i + 2 + klen
                while p < length and (ptr[unsafe_offset=p] == 32 or ptr[unsafe_offset=p] == 9 or ptr[unsafe_offset=p] == 10 or ptr[unsafe_offset=p] == 13):
                    p += 1
                if p < length and ptr[unsafe_offset=p] == 58:  # ':'
                    p += 1
                    while p < length and (ptr[unsafe_offset=p] == 32 or ptr[unsafe_offset=p] == 9 or ptr[unsafe_offset=p] == 10 or ptr[unsafe_offset=p] == 13):
                        p += 1
                    return p
        i += 1
    return -1


def _json_get_str(
    ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, key: StringSlice,
    out_buf: Pointer[UInt8, MutUntrackedOrigin], out_cap: Int,
) -> Int:
    var p = _json_find_val_start(ptr, length, key)
    if p < 0 or p >= length or ptr[unsafe_offset=p] != 34:
        return -1
    p += 1
    var w = 0
    while p < length and ptr[unsafe_offset=p] != 34:
        if ptr[unsafe_offset=p] == 92 and p + 1 < length:
            p += 1
        if w + 1 < out_cap:
            out_buf[unsafe_offset=w] = ptr[unsafe_offset=p]
            w += 1
        p += 1
    if out_cap > 0:
        out_buf[unsafe_offset=w] = 0
    return w


def _json_get_f32(
    ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, key: StringSlice, mut out_val: Float32
) -> Bool:
    var p = _json_find_val_start(ptr, length, key)
    if p < 0 or p >= length:
        return False
    var e = p
    while e < length:
        var c = ptr[unsafe_offset=e]
        if (c >= 48 and c <= 57) or c == 45 or c == 43 or c == 46:
            e += 1
        else:
            break
    if e <= p:
        return False
    return ui_parse_f32_bytes(
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(ptr) + p), e - p, out_val
    )


def _json_get_u32(
    ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, key: StringSlice, mut out_val: UInt32
) -> Bool:
    var p = _json_find_val_start(ptr, length, key)
    if p < 0 or p >= length:
        return False
    var acc: UInt64 = 0
    var digits = 0
    while p < length and ptr[unsafe_offset=p] >= 48 and ptr[unsafe_offset=p] <= 57:
        acc = acc * 10 + UInt64(ptr[unsafe_offset=p] - 48)
        digits += 1
        p += 1
    if digits == 0:
        return False
    out_val = UInt32(acc & 0xFFFFFFFF)
    return True


def _bytes_eq(ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, lit: StringSlice) -> Bool:
    var b = lit.as_bytes()
    if length != len(b):
        return False
    for i in range(length):
        if ptr[unsafe_offset=i] != b[i]:
            return False
    return True


def _resolve_entity_arg(
    state: EditorWorldState, ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int
) -> UInt64:
    var idx_u32: UInt32 = 0
    if _json_get_u32(ptr, length, "entity_id", idx_u32) and idx_u32 > 0 and idx_u32 < state.ecs.max_entities:
        var rec = state.ecs.entities()[unsafe_offset=Int(idx_u32)]
        if rec.is_alive():
            return make_entity_id(idx_u32, rec.generation)
        return INVALID_ENTITY
    return state.selected_entity_id


# =========================================================================
# Live Scene JSON Serialization & Real-Time Tool Execution
# =========================================================================
def ai_serialize_scene_json(
    state: EditorWorldState, frame: FrameState,
    out_buf: Pointer[UInt8, MutUntrackedOrigin], cap: Int,
) -> Int:
    var pos = 0
    fmt_str(out_buf, pos, cap, "{\"ok\":true,\"view_mode\":\"")
    fmt_str(out_buf, pos, cap, "3d" if state.view_mode == VIEW_MODE_3D else ("2d" if state.view_mode == VIEW_MODE_2D else "ui"))
    fmt_str(out_buf, pos, cap, "\",\"theme\":\"")
    fmt_str(out_buf, pos, cap, "light" if state.ui_ctx.theme.is_light else "dark")
    fmt_str(out_buf, pos, cap, "\",\"sirius_gi\":")
    fmt_u64(out_buf, pos, cap, UInt64(1 if frame.sirius_guiding_enabled != 0 else 0))
    fmt_str(out_buf, pos, cap, ",\"selected\":")
    fmt_u64(out_buf, pos, cap, UInt64(entity_index(state.selected_entity_id)))
    fmt_str(out_buf, pos, cap, ",\"alive\":")
    fmt_u64(out_buf, pos, cap, UInt64(state.ecs.alive_entity_count))
    fmt_str(out_buf, pos, cap, ",\"cam\":[")
    fmt_f32(out_buf, pos, cap, state.ecs.cam_yaw, 2); fmt_str(out_buf, pos, cap, ",")
    fmt_f32(out_buf, pos, cap, state.ecs.cam_pitch, 2); fmt_str(out_buf, pos, cap, ",")
    fmt_f32(out_buf, pos, cap, state.ecs.cam_dist, 2)
    fmt_str(out_buf, pos, cap, "],\"entities\":[")

    var ents = state.ecs.entities()
    var archs = state.ecs.archetypes()
    var lim = min(Int(state.ecs.next_entity_index), Int(state.ecs.max_entities))
    var emitted = 0
    for idx in range(1, lim):
        if emitted >= 24 or pos + 96 >= cap:
            break
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive():
            continue
        var arch = archs[unsafe_offset=Int(rec.archetype_idx)]
        if (arch.comp_mask & COMP_PREFAB) != 0:
            continue
        var eid = make_entity_id(UInt32(idx), rec.generation)
        var tel = ecs_get_telemetry(state.ecs, eid)
        if emitted > 0:
            fmt_str(out_buf, pos, cap, ",")
        fmt_str(out_buf, pos, cap, "{\"id\":"); fmt_u64(out_buf, pos, cap, UInt64(idx))
        fmt_str(out_buf, pos, cap, ",\"name\":\""); fmt_string(out_buf, pos, cap, prefab_display_name(tel.prefab_id))
        fmt_str(out_buf, pos, cap, "\",\"pos\":[")
        fmt_f32(out_buf, pos, cap, tel.local_x, 2); fmt_str(out_buf, pos, cap, ",")
        fmt_f32(out_buf, pos, cap, tel.local_y, 2); fmt_str(out_buf, pos, cap, ",")
        fmt_f32(out_buf, pos, cap, tel.local_z, 2)
        fmt_str(out_buf, pos, cap, "],\"hidden\":")
        fmt_u64(out_buf, pos, cap, UInt64(1 if (arch.comp_mask & COMP_DISABLED) != 0 else 0))
        fmt_str(out_buf, pos, cap, "}")
        emitted += 1
    fmt_str(out_buf, pos, cap, "]}")
    if pos < cap:
        out_buf[unsafe_offset=pos] = 0
    return pos


def ai_execute_tool_json(
    mut state: EditorWorldState,
    mut frame: FrameState,
    req_ptr: Pointer[UInt8, ImmutAnyOrigin],
    req_len: Int,
    out_res: Pointer[UInt8, MutUntrackedOrigin],
    out_cap: Int,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Int32:
    """Deterministic real-time AI -> Live ECS / Inspector / Editor tool executor with automatic Undo."""
    var tname_arr = StaticTuple[UInt8, 48](fill=0)
    var tp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=tname_arr)))
    var tlen = _json_get_str(req_ptr, req_len, "tool", tp, 48)
    var pos = 0
    if tlen <= 0:
        fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"missing_tool\"}")
        return 0

    var tim = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(tp))
    var ok: Int32 = 1

    if _bytes_eq(tim, tlen, "inspect_scene"):
        _ = ai_serialize_scene_json(state, frame, out_res, out_cap)
    elif _bytes_eq(tim, tlen, "spawn_entity"):
        var pbuf = StaticTuple[UInt8, 24](fill=0)
        var pp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=pbuf)))
        var plen = _json_get_str(req_ptr, req_len, "prefab", pp, 24)
        var pim = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(pp))
        var pf_id: UInt32 = 0
        if plen > 0:
            if _bytes_eq(pim, plen, "monolith"): pf_id = PREFAB_MONOLITH
            elif _bytes_eq(pim, plen, "amber"): pf_id = PREFAB_AMBER
            elif _bytes_eq(pim, plen, "emerald"): pf_id = PREFAB_EMERALD
            elif _bytes_eq(pim, plen, "pedestal"): pf_id = PREFAB_PEDESTAL
        var px: Float32 = 0.0; var py: Float32 = 0.72; var pz: Float32 = 0.0; var yaw: Float32 = 0.0
        var gx = _json_get_f32(req_ptr, req_len, "x", px)
        var gy = _json_get_f32(req_ptr, req_len, "y", py)
        var gz = _json_get_f32(req_ptr, req_len, "z", pz)
        var has_pos = gx or gy or gz
        _ = _json_get_f32(req_ptr, req_len, "yaw", yaw)
        var spawned = ecs_spawn_from_prefab(state.ecs, alloc_fn, free_fn, pf_id, state.ecs.root_entity_id, px, py, pz, yaw) if pf_id != 0 else ecs_spawn_next_workbench_entity(state.ecs, alloc_fn, free_fn)
        if spawned != INVALID_ENTITY:
            if has_pos and pf_id == 0:
                ecs_set_local_pos(state.ecs, spawned, px, py, pz)
                state.ecs.waves_dirty = 1
            var sc_u: Float32 = 1.0
            if _json_get_f32(req_ptr, req_len, "scale", sc_u):
                var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(spawned))]
                var hdr = slab_header(rec.slab_ptr)[]
                if (hdr.comp_mask & COMP_RENDER) != 0 and slab_has_col(hdr, COL_SCALE_X):
                    var r = Int(rec.row_in_slab)
                    var sv = max(sc_u, Float32(0.08))
                    slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = sv
                    slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = sv
                    slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = sv
                    slab_mark_row_epoch(rec.slab_ptr, r, state.ecs.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
            state.selected_entity_id = spawned
            if state.mode == EDITOR_MODE_EDIT:
                _ = undo_push(state.undo, state.ecs, spawned, alloc_fn, free_fn, 0)
            state.layout_dirty = 1
            fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"spawn_entity\",\"entity_id\":")
            fmt_u64(out_res, pos, out_cap, UInt64(entity_index(spawned)))
            fmt_str(out_res, pos, out_cap, "}")
        else:
            ok = 0
            fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"spawn_failed\"}")
        _ = pbuf[0]
    elif _bytes_eq(tim, tlen, "delete_entity"):
        var eid = _resolve_entity_arg(state, req_ptr, req_len)
        if ecs_is_alive(state.ecs, eid) and eid != state.ecs.root_entity_id and ecs_despawn_recursive(state.ecs, eid) > 0:
            state.selected_entity_id = state.ecs.root_entity_id
            if state.mode == EDITOR_MODE_EDIT:
                _ = undo_push(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn, 0)
            state.layout_dirty = 1
            fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"delete_entity\"}")
        else:
            ok = 0
            fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"invalid_or_root_entity\"}")
    elif _bytes_eq(tim, tlen, "set_transform"):
        var eid = _resolve_entity_arg(state, req_ptr, req_len)
        var tel = ecs_get_telemetry(state.ecs, eid)
        if tel.alive != 0:
            var nx = tel.local_x; var ny = tel.local_y; var nz = tel.local_z
            _ = _json_get_f32(req_ptr, req_len, "x", nx)
            _ = _json_get_f32(req_ptr, req_len, "y", ny)
            _ = _json_get_f32(req_ptr, req_len, "z", nz)
            ecs_set_local_pos(state.ecs, eid, nx, ny, nz)
            state.ecs.waves_dirty = 1
            var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
            var hdr = slab_header(rec.slab_ptr)[]
            if (hdr.comp_mask & COMP_RENDER) != 0 and slab_has_col(hdr, COL_SCALE_X):
                var r = Int(rec.row_in_slab)
                var su: Float32 = 0.0
                if _json_get_f32(req_ptr, req_len, "scale", su):
                    var sv = max(su, Float32(0.08))
                    slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = sv
                    slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = sv
                    slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = sv
                var yw: Float32 = 0.0
                if _json_get_f32(req_ptr, req_len, "yaw", yw):
                    slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=r] = yw
                slab_mark_row_epoch(rec.slab_ptr, r, state.ecs.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
            if state.mode == EDITOR_MODE_EDIT:
                _ = undo_push(state.undo, state.ecs, eid, alloc_fn, free_fn, 0)
            state.layout_dirty = 1
            fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"set_transform\",\"entity_id\":")
            fmt_u64(out_res, pos, out_cap, UInt64(entity_index(eid)))
            fmt_str(out_res, pos, out_cap, "}")
        else:
            ok = 0
            fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"entity_not_found\"}")
    elif _bytes_eq(tim, tlen, "set_field"):
        var eid = _resolve_entity_arg(state, req_ptr, req_len)
        var cid: UInt32 = 0; var fidx: UInt32 = 0; var fval: Float32 = 0.0
        if _json_get_u32(req_ptr, req_len, "comp_id", cid) and _json_get_u32(req_ptr, req_len, "field_idx", fidx) and _json_get_f32(req_ptr, req_len, "value", fval):
            if inspector_write_field_f32(state.ecs, eid, Int(cid), Int(fidx), fval):
                if state.mode == EDITOR_MODE_EDIT:
                    _ = undo_push(state.undo, state.ecs, eid, alloc_fn, free_fn, 0)
                state.layout_dirty = 1
                fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"set_field\"}")
            else:
                ok = 0
                fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"field_write_failed\"}")
        else:
            ok = 0
            fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"missing_field_args\"}")
    elif _bytes_eq(tim, tlen, "toggle_velocity"):
        var eid = _resolve_entity_arg(state, req_ptr, req_len)
        var tel = ecs_get_telemetry(state.ecs, eid)
        if tel.alive != 0 and ecs_transition_component(state.ecs, alloc_fn, free_fn, eid, COMP_VELOCITY, tel.has_velocity):
            if state.mode == EDITOR_MODE_EDIT:
                _ = undo_push(state.undo, state.ecs, eid, alloc_fn, free_fn, 0)
            state.layout_dirty = 1
            fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"toggle_velocity\"}")
        else:
            ok = 0
            fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"velocity_toggle_failed\"}")
    elif _bytes_eq(tim, tlen, "set_selection"):
        var eid = _resolve_entity_arg(state, req_ptr, req_len)
        if ecs_is_alive(state.ecs, eid):
            state.selected_entity_id = eid
            state.layout_dirty = 1
            fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"set_selection\",\"entity_id\":")
            fmt_u64(out_res, pos, out_cap, UInt64(entity_index(eid)))
            fmt_str(out_res, pos, out_cap, "}")
        else:
            ok = 0
            fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"entity_not_found\"}")
    elif _bytes_eq(tim, tlen, "set_visibility"):
        var eid = _resolve_entity_arg(state, req_ptr, req_len)
        var want: UInt32 = 2
        _ = _json_get_u32(req_ptr, req_len, "visible", want)
        var cur_hidden = scene_is_hidden(state, eid)
        var need_toggle = (want == 2) or (want == 1 and cur_hidden) or (want == 0 and not cur_hidden)
        if ecs_is_alive(state.ecs, eid):
            if need_toggle:
                _ = scene_toggle_visibility(state, eid, alloc_fn, free_fn)
            fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"set_visibility\"}")
        else:
            ok = 0
            fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"entity_not_found\"}")
    elif _bytes_eq(tim, tlen, "set_camera"):
        _ = _json_get_f32(req_ptr, req_len, "yaw", state.ecs.cam_yaw)
        _ = _json_get_f32(req_ptr, req_len, "pitch", state.ecs.cam_pitch)
        _ = _json_get_f32(req_ptr, req_len, "dist", state.ecs.cam_dist)
        _ = _json_get_f32(req_ptr, req_len, "target_x", state.ecs.cam_target_x)
        _ = _json_get_f32(req_ptr, req_len, "target_y", state.ecs.cam_target_y)
        _ = _json_get_f32(req_ptr, req_len, "target_z", state.ecs.cam_target_z)
        _ = _json_get_f32(req_ptr, req_len, "ortho_zoom", state.ortho_zoom)
        state.layout_dirty = 1
        fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"set_camera\"}")
    elif _bytes_eq(tim, tlen, "set_view_mode"):
        var mbuf = StaticTuple[UInt8, 16](fill=0)
        var mp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=mbuf)))
        var mlen = _json_get_str(req_ptr, req_len, "mode", mp, 16)
        var mim = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(mp))
        if _bytes_eq(mim, mlen, "2d") or _bytes_eq(mim, mlen, "2D"):
            state.view_mode = VIEW_MODE_2D
        elif _bytes_eq(mim, mlen, "ui") or _bytes_eq(mim, mlen, "UI"):
            state.view_mode = VIEW_MODE_UI
        else:
            state.view_mode = VIEW_MODE_3D
        state.layout_dirty = 1
        fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"set_view_mode\"}")
        _ = mbuf[0]
    elif _bytes_eq(tim, tlen, "set_theme"):
        var l_u32: UInt32 = 2
        if _json_get_u32(req_ptr, req_len, "light", l_u32):
            ui_set_theme(state.ui_ctx, l_u32 != 0, state.ui_ctx.theme.accent_id, state.custom_accent_rgba)
        var hbuf = StaticTuple[UInt8, 16](fill=0)
        var hp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=hbuf)))
        var hlen = _json_get_str(req_ptr, req_len, "accent_hex", hp, 16)
        if hlen > 0:
            var parsed: UInt32 = 0
            if ui_parse_hex_color(Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(hp)), hlen, parsed):
                editor_set_custom_accent(state, parsed)
        state.layout_dirty = 1
        fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"set_theme\"}")
        _ = hbuf[0]
    elif _bytes_eq(tim, tlen, "undo"):
        var did = state.mode == EDITOR_MODE_EDIT and undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn)
        if did: state.layout_dirty = 1
        fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"undo\"}" if did else "{\"ok\":false,\"error\":\"nothing_to_undo\"}")
        ok = 1 if did else 0
    elif _bytes_eq(tim, tlen, "redo"):
        var did = state.mode == EDITOR_MODE_EDIT and undo_apply_redo(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn)
        if did: state.layout_dirty = 1
        fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"redo\"}" if did else "{\"ok\":false,\"error\":\"nothing_to_redo\"}")
        ok = 1 if did else 0
    elif _bytes_eq(tim, tlen, "play_toggle"):
        if state.mode == EDITOR_MODE_EDIT:
            _ = pie_enter(state, alloc_fn, free_fn)
        else:
            _ = pie_stop(state, alloc_fn, free_fn)
        fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"play_toggle\"}")
    elif _bytes_eq(tim, tlen, "save_scene"):
        var saved = scene_save_default(state, frame, alloc_fn, free_fn)
        ok = 1 if saved else 0
        fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"save_scene\"}" if saved else "{\"ok\":false,\"error\":\"save_failed\"}")
    elif _bytes_eq(tim, tlen, "load_scene"):
        var loaded = scene_load_default(state, frame, alloc_fn, free_fn)
        ok = 1 if loaded else 0
        fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\"load_scene\"}" if loaded else "{\"ok\":false,\"error\":\"load_failed\"}")
    else:
        ok = 0
        fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"unknown_tool\"}")

    if ok != 0:
        state.ai.tool_exec_count += 1
    var log_arr = StaticTuple[UInt8, 96](fill=0)
    var lp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=log_arr)))
    var ln = 0
    fmt_str(lp, ln, 96, "AI tool: "); fmt_bytes(lp, ln, 96, tim, tlen)
    fmt_str(lp, ln, 96, " -> OK" if ok != 0 else " -> ERR")
    ai_chat_append_bytes(state, AI_ROLE_TOOL, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(lp)), ln)
    editor_set_status(state, "AI executed scene tool" if ok != 0 else "AI tool error", LOG_INFO if ok != 0 else LOG_WARN)
    _ = tname_arr[0]
    _ = log_arr[0]
    return ok


def ai_push_config(mut state: EditorWorldState, frame: FrameState):
    if frame.ai_bridge_ptr == 0:
        return
    var br = Pointer[AiBridgeTable, ImmutAnyOrigin](unsafe_from_address=Int(frame.ai_bridge_ptr))[]
    var cfg = StaticTuple[UInt8, 512](fill=0)
    var cp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=cfg)))
    var n = 0
    fmt_str(cp, n, 512, "{\"provider_id\":"); fmt_u64(cp, n, 512, UInt64(state.ai.provider_id))
    fmt_str(cp, n, 512, ",\"model\":\""); fmt_bytes(cp, n, 512, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=state.ai.model_buf))), Int(state.ai.model_len))
    fmt_str(cp, n, 512, "\",\"endpoint\":\""); fmt_bytes(cp, n, 512, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=state.ai.endpoint_buf))), Int(state.ai.endpoint_len))
    fmt_str(cp, n, 512, "\",\"key_env\":\""); fmt_bytes(cp, n, 512, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=state.ai.key_env_buf))), Int(state.ai.key_env_len))
    fmt_str(cp, n, 512, "\",\"temperature\":"); fmt_f32(cp, n, 512, state.ai.temperature, 2)
    fmt_str(cp, n, 512, ",\"max_tokens\":"); fmt_i32(cp, n, 512, state.ai.max_tokens)
    fmt_str(cp, n, 512, ",\"auto_approve\":"); fmt_u64(cp, n, 512, UInt64(state.ai.auto_approve_tools))
    fmt_str(cp, n, 512, "}")
    _ = br.configure(br.ctx, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(cp)), UInt32(n), 0)
    state.ai.config_dirty = 0
    _ = cfg[0]


def ai_poll_and_sync(
    mut state: EditorWorldState,
    mut frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Polls host AI runtime for responses, status/tokens, and pending real-time ECS tool calls."""
    if frame.ai_bridge_ptr == 0:
        return False
    var br = Pointer[AiBridgeTable, ImmutAnyOrigin](unsafe_from_address=Int(frame.ai_bridge_ptr))[]

    if state.ai.config_dirty != 0:
        ai_push_config(state, frame)

    # Publish compact live scene JSON whenever layout changed or periodically
    if state.layout_dirty != 0 or (frame.time_seconds - state.ai.last_ctx_publish_s) > 0.75:
        var sbuf = Array[UInt8, 4096](fill=0)
        var sp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(sbuf.unsafe_ptr()))
        var sn = ai_serialize_scene_json(state, frame, sp, 4095)
        _ = br.publish_scene_ctx(br.ctx, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(sp)), UInt32(sn), 0)
        state.ai.last_ctx_publish_s = frame.time_seconds
        _ = sbuf.unsafe_ptr()

    # Poll live status & assistant response text
    var st = AiStatus.empty()
    var rbuf = Array[UInt8, 2048](fill=0)
    var rp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(rbuf.unsafe_ptr()))
    var active = br.poll_state(
        br.ctx,
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=st))),
        rp,
        2047,
    )
    if st.state != state.ai.last_status.state or st.queued_count != state.ai.last_status.queued_count:
        state.layout_dirty = 1
    state.ai.last_status = st
    if st.response_seq != state.ai.last_response_seq:
        state.ai.last_response_seq = st.response_seq
        var rlen = min(Int(st.text_len), 2047)
        if rlen > 0:
            ai_chat_append_bytes(state, AI_ROLE_ASSISTANT, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(rp)), rlen)
        state.layout_dirty = 1
    _ = rbuf.unsafe_ptr()

    # Service pending live scene / inspector / editor tool calls from AI worker OR external IPC clients
    var rid: UInt32 = 0
    var req_buf = Array[UInt8, 2048](fill=0)
    var req_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(req_buf.unsafe_ptr()))
    var serviced = False
    if br.poll_tool_req(br.ctx, Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=rid))), req_p, 2047) == 1:
        var req_len = 0
        while req_len < 2047 and req_p[unsafe_offset=req_len] != 0:
            req_len += 1
        var res_buf = Array[UInt8, 4096](fill=0)
        var res_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(res_buf.unsafe_ptr()))
        var ok_code = ai_execute_tool_json(
            state, frame, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(req_p)), req_len,
            res_p, 4095, alloc_fn, free_fn,
        )
        _ = br.submit_tool_result(br.ctx, rid, ok_code, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(res_p)))
        serviced = True
        state.layout_dirty = 1
        _ = res_buf.unsafe_ptr()
    _ = req_buf.unsafe_ptr()

    return active != 0 or serviced or st.state == AI_STATE_THINKING or st.state == AI_STATE_STREAMING or st.state == AI_STATE_TOOL_WAIT or st.queued_count > 0
