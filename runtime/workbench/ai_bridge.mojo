from std.benchmark import keep
from std.memory import OpaquePointer
from std.utils import StaticTuple
from workbench.tool_args import find_argument as _json_find_val_start, parse_axis_arg, parse_opt_bool_arg, read_uint32
from abi.host import (
    AI_STATE_STREAMING, AI_STATE_THINKING, AI_STATE_TOOL_WAIT,
    AiBridgeTable, AiStatus, AllocPagesFn, FrameState, FreePagesFn,
)
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.slab import (
    COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z, COMP_DISABLED, COMP_PREFAB, COMP_RENDER,
    slab_col_f32, slab_has_col, slab_header,
)
from ecs.world import ecs_get_telemetry, ecs_is_alive
from scene.scene_prefabs import (
    PREFAB_AMBER, PREFAB_CHROME_ORB, PREFAB_COLUMN, PREFAB_EMERALD, PREFAB_GOLD_ORB,
    PREFAB_LIGHT_CANOPY, PREFAB_MONOLITH, PREFAB_PEDESTAL, PREFAB_WALL_BACK,
    PREFAB_WALL_CRIMSON, PREFAB_WALL_TEAL,
)
from scene.scene_refs import ecs_role_hash_bytes
from scene.scene_state import scene_root, scene_state_get
from renderer.planner import project_world_to_screen
from workbench.state_fmt import bytes_eq as _bytes_eq
from workbench.light_properties import light_property_command
from ui.ui import ui_parse_f32_bytes, ui_parse_hex_color
from workbench.documents import agent_file_action
from scene.scene_components import rhi_lookup_scene_comp_ids
from workbench.scene_query import SCENE_PAGE_SIZE, ai_serialize_scene_json
from workbench.scene_tools import scene_attachment_command, scene_choice_command
from workbench.scene_color import COLOR_ALBEDO, COLOR_EMISSION, COLOR_LIGHT
from workbench.commands import (
    CMD_SET_SCENE_CHOICE, CMD_SET_MATERIAL_PREVIEW, CMD_SET_INSPECTOR_SECTION, CMD_SET_SCENE_ICONS,
    CMD_ERR_FILE_EXISTS, CMD_ERR_SCENE_NAME, CMD_ERR_INVALID_ENTITY, CMD_ERR_NON_FINITE,
    CMD_ERR_PIE_ACTIVE, CMD_ERR_WRITES_LOCKED, CMD_ERR_UNSAVED,
    CMD_CHECKPOINT_RESTORE, CMD_CHECKPOINT_SAVE, CMD_CYCLE_MATERIAL, CMD_DELETE, CMD_DUPLICATE,
    CMD_FLAG_HAS_ACCENT, CMD_FLAG_HAS_LIGHT, CMD_FLAG_HAS_SCALE,
    CMD_FLAG_HAS_X, CMD_FLAG_HAS_Y, CMD_FLAG_HAS_YAW, CMD_FLAG_HAS_Z,
    CMD_FOCUS_SELECTED, CMD_LOAD_SCENE, CMD_NEW_SCENE, CMD_OPEN_PROJECT, CMD_SAVE_SCENE,
    CMD_ALIGN, CMD_BIND_ROLE, CMD_DISTRIBUTE, CMD_GROUP, CMD_UNGROUP, CMD_REPARENT,
    CMD_PLAY_STEP, CMD_PLAY_STOP, CMD_PLAY_TOGGLE, CMD_REDO, CMD_UNDO,
    CMD_SET_ANIM, CMD_SET_CAMERA, CMD_SET_COLOR, CMD_SET_FIELD_F32, CMD_SET_SELECTION,
    CMD_SET_SIRIUS_GI, CMD_SET_THEME, CMD_SET_TRANSFORM, CMD_SET_VIEW_MODE, CMD_SET_VISIBILITY,
    CMD_SPAWN, CMD_SPAWN_PRIMITIVE, CMD_SPAWN_CHILD, CMD_SRC_AGENT,
    CMD_TOGGLE_DATA, CMD_TOGGLE_VELOCITY, CommandResult, EditorCommand, editor_dispatch_command,
)
from workbench.hierarchy import editor_entity_icon_and_name
from workbench.state import (
    AI_ROLE_ASSISTANT, AI_ROLE_TOOL,
    CHECKPOINT_MAX_SLOTS,
    LOG_INFO,
    LOG_WARN,
    VIEW_MODE_2D, VIEW_MODE_3D, VIEW_MODE_UI,
    EditorWorldState,
    ai_chat_append_bytes,
    editor_set_status,
    fmt_bytes, fmt_f32, fmt_i32, fmt_str, fmt_u64,
)

comptime SPATIAL_GRID_W: Int = 24
comptime SPATIAL_GRID_H: Int = 12


def _json_hex4(ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, at: Int) -> Int:
    """Value of the four hexadecimal digits at `at`, or -1."""
    if at + 4 > length:
        return -1
    var value = 0
    for i in range(at, at + 4):
        var c = Int(ptr[unsafe_offset=i])
        if c >= 48 and c <= 57: value = value * 16 + c - 48
        elif (c | 32) >= 97 and (c | 32) <= 102: value = value * 16 + (c | 32) - 87
        else: return -1
    return value


def _json_get_str(
    ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan,
    out_buf: Pointer[UInt8, MutUntrackedOrigin], out_cap: Int, unique: Bool = False,
) -> Int:
    var p = _json_find_val_start(ptr, length, key, unique)
    if p < 0 or p >= length or ptr[unsafe_offset=p] != 34:
        return -1
    p += 1
    var w = 0
    while p < length and ptr[unsafe_offset=p] != 34:
        var ch = ptr[unsafe_offset=p]
        if ch == 92 and p + 1 < length:
            p += 1
            var esc = ptr[unsafe_offset=p]
            if esc == 110: ch = 10
            elif esc == 114: ch = 13
            elif esc == 116: ch = 9
            elif esc == 117:
                # Python's json.dumps writes every non-ASCII character this way.
                var code = _json_hex4(ptr, length, p + 1)
                p += 4
                if (code >> 10) == 0x36:
                    var low = -1
                    if p + 2 < length and ptr[unsafe_offset=p + 1] == 92 and ptr[unsafe_offset=p + 2] == 117:
                        low = _json_hex4(ptr, length, p + 3)
                    if (low >> 10) != 0x37:
                        return -1
                    code = 0x10000 + ((code & 0x3FF) << 10) + (low & 0x3FF)
                    p += 6
                if code <= 0 or (code >> 11) == 0x1B:
                    return -1
                var extra = 0 if code < 0x80 else (1 if code < 0x800 else (2 if code < 0x10000 else 3))
                ch = UInt8(code) if extra == 0 else UInt8(((0xFF00 >> (extra + 1)) & 0xFF) | (code >> (6 * extra)))
                while extra > 0:
                    if w + 1 < out_cap:
                        out_buf[unsafe_offset=w] = ch
                        w += 1
                    extra -= 1
                    ch = UInt8(0x80 | ((code >> (6 * extra)) & 0x3F))
            else: ch = esc
        if w + 1 < out_cap:
            out_buf[unsafe_offset=w] = ch
            w += 1
        p += 1
    if p >= length or ptr[unsafe_offset=p] != 34:
        return -1
    if out_cap > 0:
        out_buf[unsafe_offset=w] = 0
    return w


def _json_get_f32(
    ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan, mut out_val: Float32
) -> Bool:
    """Parses decimal or scientific notation (e.g. 1.5, -2.5e-3) into Float32."""
    var p = _json_find_val_start(ptr, length, key)
    if p < 0 or p >= length:
        return False
    var e = p
    var exp_pos = -1
    while e < length:
        var c = ptr[unsafe_offset=e]
        if (c >= 48 and c <= 57) or c == 45 or c == 43 or c == 46:
            e += 1
        elif (c == 101 or c == 69) and exp_pos < 0:
            exp_pos = e
            e += 1
        else:
            break
    if e <= p:
        return False
    if exp_pos < 0:
        return ui_parse_f32_bytes(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr) + p), e - p, out_val)
    var mant: Float32 = 0.0
    if not ui_parse_f32_bytes(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr) + p), exp_pos - p, mant):
        return False
    var ep = exp_pos + 1
    var neg_e = False
    if ep < e and ptr[unsafe_offset=ep] == 45:
        neg_e = True; ep += 1
    elif ep < e and ptr[unsafe_offset=ep] == 43:
        ep += 1
    var ex = 0
    var dig = 0
    while ep < e and ptr[unsafe_offset=ep] >= 48 and ptr[unsafe_offset=ep] <= 57:
        ex = ex * 10 + Int(ptr[unsafe_offset=ep] - 48)
        dig += 1; ep += 1
    if dig == 0 or ex > 35:
        return False
    var v = Float64(mant)
    for _ in range(ex):
        v = v * 0.1 if neg_e else v * 10.0
    out_val = Float32(v)
    return True


def _json_get_u32(
    ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan, mut out_val: UInt32,
    optional: Bool = False,
) -> Bool:
    var offset = _json_find_val_start(ptr, length, key, True)
    if offset == -1:
        return optional
    var value = read_uint32(ptr, length, offset)
    if value < 0:
        return False
    out_val = UInt32(value)
    return True


def _resolve_entity_arg(
    state: EditorWorldState, ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan = "entity_id"
) -> UInt64:
    var offset = _json_find_val_start(ptr, length, key, True)
    if offset == -1:
        return state.selected_entity_id if key == "entity_id" else INVALID_ENTITY
    var index = read_uint32(ptr, length, offset)
    if index == 0 and key == "parent_id":
        return scene_root(state.ecs)
    if index <= 0 or index >= Int(state.ecs.max_entities):
        return INVALID_ENTITY
    var rec = state.ecs.entities()[unsafe_offset=index]
    return make_entity_id(UInt32(index), state.ecs.generation_of(index)) if rec.is_alive() else INVALID_ENTITY


def _err_str(code: UInt32) -> StaticString:
    if code == CMD_ERR_WRITES_LOCKED: return "writes_locked"
    if code == CMD_ERR_PIE_ACTIVE: return "pie_active"
    if code == CMD_ERR_INVALID_ENTITY: return "invalid_entity"
    if code == CMD_ERR_UNSAVED: return "unsaved_changes"
    if code == CMD_ERR_SCENE_NAME: return "invalid_scene_name"
    if code == CMD_ERR_FILE_EXISTS: return "confirm_overwrite"
    if code == CMD_ERR_NON_FINITE: return "non_finite_value"
    return "command_failed"


@always_inline
def _spatial_sym(rank: Int) -> UInt8:
    if rank < 9:
        return UInt8(49 + rank)  # '1'..'9'
    if rank < 35:
        return UInt8(65 + (rank - 9))  # 'A'..'Z'
    return 42  # '*'


def ai_serialize_spatial_view_json(
    state: EditorWorldState, frame: FrameState,
    out_buf: Pointer[UInt8, MutUntrackedOrigin], cap: Int,
) -> Int:
    """
    On-demand Spatial Vision (<0.05 ms CPU, 0.00 ms idle):
    Projects every visible entity's 3D AABB into normalized [0,1] viewport screen rects,
    NDC depth, frustum visibility, coverage, and a 24x12 CPU z-buffered ASCII composition grid.
    """
    var grid_ch = StaticTuple[UInt8, SPATIAL_GRID_W * SPATIAL_GRID_H](fill=46)  # '.'
    var grid_z = StaticTuple[Float32, SPATIAL_GRID_W * SPATIAL_GRID_H](fill=2.0)

    var pos = 0
    fmt_str(out_buf, pos, cap, "{\"ok\":true,\"tool\":\"spatial_view\",\"vp\":[")
    fmt_u64(out_buf, pos, cap, UInt64(frame.vp_w)); fmt_str(out_buf, pos, cap, ",")
    fmt_u64(out_buf, pos, cap, UInt64(frame.vp_h))
    fmt_str(out_buf, pos, cap, "],\"objects\":[")

    var cids = rhi_lookup_scene_comp_ids(state.ecs)
    var ents = state.ecs.entities()
    var archs = state.ecs.archetypes()
    var lim = min(Int(state.ecs.next_entity_index), Int(state.ecs.max_entities))
    var emitted = 0
    var truncated = 0

    # Entities in view are listed first. The others only fill the places that are left.
    for step in range(1, 2 * lim):
        var idx = step % lim
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive():
            continue
        var arch = archs[unsafe_offset=Int(rec.archetype_idx)]
        if (arch.comp_mask & (COMP_PREFAB | COMP_DISABLED)) != 0:
            continue
        var eid = make_entity_id(UInt32(idx), state.ecs.generation_of(idx))
        var tel = ecs_get_telemetry(state.ecs, eid)
        var hx: Float32 = 0.5; var hy: Float32 = 0.5; var hz: Float32 = 0.5
        var hdr = slab_header(rec.slab_ptr)[]
        if (hdr.comp_mask & COMP_RENDER) != 0 and slab_has_col(hdr, COL_SCALE_X):
            var r = Int(rec.row_in_slab)
            hx = max(slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] * Float32(0.5), Float32(0.05))
            hy = max(slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] * Float32(0.5), Float32(0.05))
            hz = max(slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] * Float32(0.5), Float32(0.05))

        var u0: Float32 = 2.0; var v0: Float32 = 2.0
        var u1: Float32 = -1.0; var v1: Float32 = -1.0
        var min_z: Float32 = 2.0
        var any_vis = False
        for corner in range(8):
            var cx = tel.world_x + (hx if (corner & 1) != 0 else -hx)
            var cy = tel.world_y + (hy if (corner & 2) != 0 else -hy)
            var cz = tel.world_z + (hz if (corner & 4) != 0 else -hz)
            var pr = project_world_to_screen(state.last_cam, cx, cy, cz, 0.0, 0.0, 1.0, 1.0)
            if pr.visible:
                any_vis = True
                if pr.sx < u0: u0 = pr.sx
                if pr.sy < v0: v0 = pr.sy
                if pr.sx > u1: u1 = pr.sx
                if pr.sy > v1: v1 = pr.sy
                if pr.ndc_z < min_z: min_z = pr.ndc_z

        var cu0 = min(max(u0, Float32(0.0)), Float32(1.0))
        var cv0 = min(max(v0, Float32(0.0)), Float32(1.0))
        var cu1 = min(max(u1, Float32(0.0)), Float32(1.0))
        var cv1 = min(max(v1, Float32(0.0)), Float32(1.0))
        var in_frustum = any_vis and cu1 > cu0 and cv1 > cv0
        if in_frustum != (step < lim):
            continue
        if emitted >= 24 or pos + 512 >= cap:
            truncated = 1
            break
        var sym = _spatial_sym(emitted)

        if in_frustum:
            var gx0 = min(max(Int(cu0 * Float32(SPATIAL_GRID_W)), 0), SPATIAL_GRID_W - 1)
            var gx1 = min(max(Int(cu1 * Float32(SPATIAL_GRID_W)), gx0), SPATIAL_GRID_W - 1)
            var gy0 = min(max(Int(cv0 * Float32(SPATIAL_GRID_H)), 0), SPATIAL_GRID_H - 1)
            var gy1 = min(max(Int(cv1 * Float32(SPATIAL_GRID_H)), gy0), SPATIAL_GRID_H - 1)
            for gy in range(gy0, gy1 + 1):
                for gx in range(gx0, gx1 + 1):
                    var cell = gy * SPATIAL_GRID_W + gx
                    if min_z < grid_z[cell]:
                        grid_z[cell] = min_z
                        grid_ch[cell] = sym

        var cov = (cu1 - cu0) * (cv1 - cv0) if in_frustum else Float32(0.0)
        if emitted > 0:
            fmt_str(out_buf, pos, cap, ",")
        fmt_str(out_buf, pos, cap, "{\"id\":"); fmt_u64(out_buf, pos, cap, UInt64(idx))
        fmt_str(out_buf, pos, cap, ",\"sym\":\"")
        if pos < cap:
            out_buf[unsafe_offset=pos] = sym; pos += 1
        fmt_str(out_buf, pos, cap, "\",\"name\":\"")
        fmt_str(out_buf, pos, cap, editor_entity_icon_and_name(state.ecs, cids, eid, tel.prefab_id, state.meshes)[1])
        fmt_str(out_buf, pos, cap, "\",\"in_frustum\":"); fmt_u64(out_buf, pos, cap, UInt64(1 if in_frustum else 0))
        fmt_str(out_buf, pos, cap, ",\"depth\":"); fmt_f32(out_buf, pos, cap, min_z if any_vis else Float32(1.0), 3)
        fmt_str(out_buf, pos, cap, ",\"cov\":"); fmt_f32(out_buf, pos, cap, cov, 3)
        fmt_str(out_buf, pos, cap, ",\"rect\":[")
        fmt_f32(out_buf, pos, cap, cu0, 2); fmt_str(out_buf, pos, cap, ",")
        fmt_f32(out_buf, pos, cap, cv0, 2); fmt_str(out_buf, pos, cap, ",")
        fmt_f32(out_buf, pos, cap, cu1, 2); fmt_str(out_buf, pos, cap, ",")
        fmt_f32(out_buf, pos, cap, cv1, 2); fmt_str(out_buf, pos, cap, "]}")
        emitted += 1

    fmt_str(out_buf, pos, cap, "],\"truncated\":"); fmt_u64(out_buf, pos, cap, UInt64(truncated))
    fmt_str(out_buf, pos, cap, ",\"grid\":[")
    for gy in range(SPATIAL_GRID_H):
        if gy > 0:
            fmt_str(out_buf, pos, cap, ",")
        fmt_str(out_buf, pos, cap, "\"")
        for gx in range(SPATIAL_GRID_W):
            if pos + 4 < cap:
                out_buf[unsafe_offset=pos] = grid_ch[gy * SPATIAL_GRID_W + gx]
                pos += 1
        fmt_str(out_buf, pos, cap, "\"")
    fmt_str(out_buf, pos, cap, "]}")
    if pos < cap:
        out_buf[unsafe_offset=pos] = 0
    return pos


def ai_serialize_checkpoints_json(
    state: EditorWorldState, out_buf: Pointer[UInt8, MutUntrackedOrigin], cap: Int
) -> Int:
    var pos = 0
    fmt_str(out_buf, pos, cap, "{\"ok\":true,\"tool\":\"checkpoint_list\",\"checkpoints\":[")
    var emitted = 0
    for i in range(CHECKPOINT_MAX_SLOTS):
        var cp = state.checkpoints.slots[i]
        if cp.occupied == 0:
            continue
        if emitted > 0:
            fmt_str(out_buf, pos, cap, ",")
        fmt_str(out_buf, pos, cap, "{\"slot\":"); fmt_u64(out_buf, pos, cap, UInt64(i))
        fmt_str(out_buf, pos, cap, ",\"id\":"); fmt_u64(out_buf, pos, cap, UInt64(cp.id))
        fmt_str(out_buf, pos, cap, ",\"alive\":"); fmt_u64(out_buf, pos, cap, UInt64(cp.alive_count))
        fmt_str(out_buf, pos, cap, ",\"time_s\":"); fmt_f32(out_buf, pos, cap, cp.time_s, 1)
        fmt_str(out_buf, pos, cap, ",\"label\":\"")
        var lp = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=cp.label)))
        for k in range(Int(cp.label_len)):
            var ch = lp[unsafe_offset=k]
            if ch == 34 or ch == 92:
                fmt_str(out_buf, pos, cap, "\\")
            if ch < 32:
                fmt_str(out_buf, pos, cap, " ")
            else:
                fmt_bytes(out_buf, pos, cap, lp.unsafe_offset(k), 1)
        fmt_str(out_buf, pos, cap, "\"}")
        emitted += 1
    fmt_str(out_buf, pos, cap, "]}")
    if pos < cap:
        out_buf[unsafe_offset=pos] = 0
    return pos


# Thin Bilingual JSON -> EditorCommand Codec
def ai_execute_tool_json(
    mut state: EditorWorldState,
    mut frame: FrameState,
    req_ptr: Pointer[UInt8, ImmAnyOrigin],
    req_len: Int,
    out_res: Pointer[UInt8, MutUntrackedOrigin],
    out_cap: Int,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Int32:
    """Routes AI/IPC tool requests into read-only queries or authoritative EditorCommand bus."""
    var tname_arr = StaticTuple[UInt8, 48](fill=0)
    var tp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=tname_arr)))
    var tlen = _json_get_str(req_ptr, req_len, "tool", tp, 48)
    var pos = 0
    if tlen <= 0:
        fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"missing_tool\"}")
        return 0
    var tim = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(tp))

    # Read-only queries (always allowed even when writes_locked == 1!)
    if _bytes_eq(tim, tlen, "inspect_scene"):
        var after = UInt32(0)
        var limit = SCENE_PAGE_SIZE
        if not _json_get_u32(req_ptr, req_len, "after", after, True) or not _json_get_u32(req_ptr, req_len, "limit", limit, True):
            limit = 0
        _ = tname_arr[0]
        return Int32(ai_serialize_scene_json(state, frame, out_res, out_cap, after, limit) > 0)
    if _bytes_eq(tim, tlen, "spatial_view"):
        _ = ai_serialize_spatial_view_json(state, frame, out_res, out_cap)
        _ = tname_arr[0]
        return 1
    if _bytes_eq(tim, tlen, "checkpoint_list"):
        _ = ai_serialize_checkpoints_json(state, out_res, out_cap)
        _ = tname_arr[0]
        return 1

    # Mutating / stateful tools -> construct EditorCommand(CMD_SRC_AGENT) & dispatch!
    var cmd = EditorCommand.make(0, CMD_SRC_AGENT)
    # Missing targets may use the selection. Reject invalid explicit IDs before dispatch
    # so a bad request cannot change the selection, its history or an agent checkpoint.
    var target = _resolve_entity_arg(state, req_ptr, req_len)
    if target == INVALID_ENTITY:
        var offset = _json_find_val_start(req_ptr, req_len, "entity_id", True)
        var clear = _bytes_eq(tim, tlen, "set_selection") and read_uint32(req_ptr, req_len, offset) == 0
        if offset != -1 and not clear:
            fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"invalid_entity\"}")
            if pos < out_cap:
                out_res[unsafe_offset=pos] = 0
            return 0
    var known = True
    if _bytes_eq(tim, tlen, "spawn_entity"):
        cmd.kind = CMD_SPAWN
        var pbuf = StaticTuple[UInt8, 24](fill=0)
        var pp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=pbuf)))
        var plen = _json_get_str(req_ptr, req_len, "prefab", pp, 24)
        var pim = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(pp))
        if plen > 0:
            if _bytes_eq(pim, plen, "monolith"): cmd.arg0 = PREFAB_MONOLITH
            elif _bytes_eq(pim, plen, "amber") or _bytes_eq(pim, plen, "sphere"): cmd.arg0 = PREFAB_AMBER
            elif _bytes_eq(pim, plen, "emerald") or _bytes_eq(pim, plen, "torus"): cmd.arg0 = PREFAB_EMERALD
            elif _bytes_eq(pim, plen, "pedestal"): cmd.arg0 = PREFAB_PEDESTAL
            elif _bytes_eq(pim, plen, "column"): cmd.arg0 = PREFAB_COLUMN
            elif _bytes_eq(pim, plen, "canopy") or _bytes_eq(pim, plen, "light"): cmd.arg0 = PREFAB_LIGHT_CANOPY
            elif _bytes_eq(pim, plen, "chrome"): cmd.arg0 = PREFAB_CHROME_ORB
            elif _bytes_eq(pim, plen, "gold"): cmd.arg0 = PREFAB_GOLD_ORB
            elif _bytes_eq(pim, plen, "crimson_wall"): cmd.arg0 = PREFAB_WALL_CRIMSON
            elif _bytes_eq(pim, plen, "teal_wall"): cmd.arg0 = PREFAB_WALL_TEAL
            elif _bytes_eq(pim, plen, "back_wall"): cmd.arg0 = PREFAB_WALL_BACK
            else: known = False
        if _json_get_f32(req_ptr, req_len, "x", cmd.f0): cmd.flags |= CMD_FLAG_HAS_X
        if _json_get_f32(req_ptr, req_len, "y", cmd.f1): cmd.flags |= CMD_FLAG_HAS_Y
        if _json_get_f32(req_ptr, req_len, "z", cmd.f2): cmd.flags |= CMD_FLAG_HAS_Z
        if _json_get_f32(req_ptr, req_len, "scale", cmd.f3): cmd.flags |= CMD_FLAG_HAS_SCALE
        if _json_get_f32(req_ptr, req_len, "yaw", cmd.f4): cmd.flags |= CMD_FLAG_HAS_YAW
        _ = pbuf[0]
    elif _bytes_eq(tim, tlen, "spawn_primitive"):
        cmd.kind = CMD_SPAWN_PRIMITIVE
        var name = Array[UInt8, 24](fill=0)
        var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(name.unsafe_ptr()))
        var n = _json_get_str(req_ptr, req_len, "kind", dst, 24)
        var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(dst))
        for i in range(1, 7):
            if _bytes_eq(src, n, state.meshes.tool_kind(UInt32(i))):
                cmd.arg0 = UInt32(i)
                break
        if state.meshes.builtin_pool:
            # Scripts written against the previously anonymous built-ins still use slot order.
            if _bytes_eq(src, n, "first"): cmd.arg0 = 1
            elif _bytes_eq(src, n, "second"): cmd.arg0 = 2
            elif _bytes_eq(src, n, "third"): cmd.arg0 = 3
        if _bytes_eq(src, n, "point"): cmd.arg0 = 7
        elif _bytes_eq(src, n, "spot"): cmd.arg0 = 8
        elif _bytes_eq(src, n, "directional"): cmd.arg0 = 9
        elif _bytes_eq(src, n, "camera"): cmd.arg0 = 10
        elif _bytes_eq(src, n, "group"): cmd.arg0 = 11
        elif cmd.arg0 == 0: known = False
        if _json_get_f32(req_ptr, req_len, "x", cmd.f0): cmd.flags |= CMD_FLAG_HAS_X
        if _json_get_f32(req_ptr, req_len, "y", cmd.f1): cmd.flags |= CMD_FLAG_HAS_Y
        if _json_get_f32(req_ptr, req_len, "z", cmd.f2): cmd.flags |= CMD_FLAG_HAS_Z
        _ = name.unsafe_ptr()
    elif _bytes_eq(tim, tlen, "spawn_child"):
        cmd.kind = CMD_SPAWN_CHILD
        cmd.entity_id = target
    elif _bytes_eq(tim, tlen, "duplicate_entity"):
        cmd.kind = CMD_DUPLICATE
        cmd.entity_id = target
    elif _bytes_eq(tim, tlen, "delete_entity"):
        cmd.kind = CMD_DELETE
        cmd.entity_id = target
    elif _bytes_eq(tim, tlen, "set_transform"):
        cmd.kind = CMD_SET_TRANSFORM
        cmd.entity_id = target
        if _json_get_f32(req_ptr, req_len, "x", cmd.f0): cmd.flags |= CMD_FLAG_HAS_X
        if _json_get_f32(req_ptr, req_len, "y", cmd.f1): cmd.flags |= CMD_FLAG_HAS_Y
        if _json_get_f32(req_ptr, req_len, "z", cmd.f2): cmd.flags |= CMD_FLAG_HAS_Z
        if _json_get_f32(req_ptr, req_len, "scale", cmd.f3): cmd.flags |= CMD_FLAG_HAS_SCALE
        if _json_get_f32(req_ptr, req_len, "yaw", cmd.f4): cmd.flags |= CMD_FLAG_HAS_YAW
        known = cmd.flags != 0
    elif _bytes_eq(tim, tlen, "set_inspector_section"):
        cmd.kind = CMD_SET_INSPECTOR_SECTION
        known = _json_get_u32(req_ptr, req_len, "section", cmd.arg0)
    elif _bytes_eq(tim, tlen, "set_scene_icons"):
        cmd.kind = CMD_SET_SCENE_ICONS
        known = _json_get_u32(req_ptr, req_len, "enabled", cmd.arg0)
    elif _bytes_eq(tim, tlen, "set_material_preview"):
        cmd.kind = CMD_SET_MATERIAL_PREVIEW
        known = _json_get_u32(req_ptr, req_len, "mode", cmd.arg0)
    elif scene_attachment_command(state.ecs, target, tim, tlen, cmd):
        known = target != INVALID_ENTITY
    elif _bytes_eq(tim, tlen, "set_scene_choice"):
        var field = Array[UInt8, 24](fill=0)
        var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(field.unsafe_ptr()))
        var n = _json_get_str(req_ptr, req_len, "field", ptr, 24, unique=True)
        cmd.entity_id = target
        var value: UInt32 = 0
        known = target != INVALID_ENTITY and _json_get_u32(req_ptr, req_len, "value", value)
        known &= scene_choice_command(state.ecs, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr)), n, value, cmd)
        _ = field.unsafe_ptr()
    elif _bytes_eq(tim, tlen, "set_coverage"):
        cmd.entity_id = target
        var cid = rhi_lookup_scene_comp_ids(state.ecs).coverage_cid
        known = cmd.entity_id != INVALID_ENTITY and cid >= 0
        cmd.arg0 = UInt32(max(cid, 0))
        var buf = Array[UInt8, 24](fill=0)
        var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
        var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr))
        var n = _json_get_str(req_ptr, req_len, "field", ptr, 24)
        if _bytes_eq(src, n, "mode"):
            cmd.kind = CMD_SET_SCENE_CHOICE
            n = _json_get_str(req_ptr, req_len, "value", ptr, 24)
            if _bytes_eq(src, n, "opaque"): cmd.flags = 0
            elif _bytes_eq(src, n, "mask"): cmd.flags = 1
            elif _bytes_eq(src, n, "blend"): cmd.flags = 2
            else: known = False
        else:
            cmd.kind = CMD_SET_FIELD_F32
            if _bytes_eq(src, n, "opacity"): cmd.arg1 = 1
            elif _bytes_eq(src, n, "cutoff"): cmd.arg1 = 2
            elif _bytes_eq(src, n, "transmission"): cmd.arg1 = 3
            else: known = False
            known &= _json_get_f32(req_ptr, req_len, "value", cmd.f0)
        _ = buf.unsafe_ptr()
    elif _bytes_eq(tim, tlen, "set_light"):
        var field_buf = StaticTuple[UInt8, 24](fill=0)
        var field = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=field_buf)))
        var size = _json_get_str(req_ptr, req_len, "field", field, 24)
        cmd.entity_id = target
        known = cmd.entity_id != INVALID_ENTITY and _json_get_f32(req_ptr, req_len, "value", cmd.f0)
        known &= light_property_command(state.ecs, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(field)), size, cmd)
        _ = field_buf[0]
    elif _bytes_eq(tim, tlen, "set_field"):
        cmd.kind = CMD_SET_FIELD_F32
        cmd.entity_id = target
        var ok_a = _json_get_u32(req_ptr, req_len, "comp_id", cmd.arg0)
        var ok_b = _json_get_u32(req_ptr, req_len, "field_idx", cmd.arg1)
        var ok_v = _json_get_f32(req_ptr, req_len, "value", cmd.f0)
        if not (ok_a and ok_b and ok_v):
            known = False
    elif _bytes_eq(tim, tlen, "toggle_velocity"):
        cmd.kind = CMD_TOGGLE_VELOCITY
        cmd.entity_id = target
    elif _bytes_eq(tim, tlen, "toggle_data"):
        cmd.kind = CMD_TOGGLE_DATA
        cmd.entity_id = target
    elif _bytes_eq(tim, tlen, "set_selection"):
        cmd.kind = CMD_SET_SELECTION
        cmd.entity_id = target
    elif _bytes_eq(tim, tlen, "set_visibility"):
        cmd.kind = CMD_SET_VISIBILITY
        cmd.entity_id = target
        cmd.arg0 = 2
        known = _json_get_u32(req_ptr, req_len, "visible", cmd.arg0, True)
    elif _bytes_eq(tim, tlen, "set_camera"):
        cmd.kind = CMD_SET_CAMERA
        if _json_get_f32(req_ptr, req_len, "yaw", cmd.f0): cmd.flags |= CMD_FLAG_HAS_X
        if _json_get_f32(req_ptr, req_len, "pitch", cmd.f1): cmd.flags |= CMD_FLAG_HAS_Y
        if _json_get_f32(req_ptr, req_len, "dist", cmd.f2): cmd.flags |= CMD_FLAG_HAS_Z
        var tx_ok = _json_get_f32(req_ptr, req_len, "target_x", cmd.f3)
        var ty_ok = _json_get_f32(req_ptr, req_len, "target_y", cmd.f4)
        var tz_ok = _json_get_f32(req_ptr, req_len, "target_z", cmd.f5)
        if tx_ok or ty_ok or tz_ok:
            var cam_st = scene_state_get(state.ecs)
            if not tx_ok: cmd.f3 = cam_st.cam_target_x
            if not ty_ok: cmd.f4 = cam_st.cam_target_y
            if not tz_ok: cmd.f5 = cam_st.cam_target_z
            cmd.flags |= CMD_FLAG_HAS_SCALE
        var zoom: Float32 = 0
        if _json_get_f32(req_ptr, req_len, "ortho_zoom", zoom):
            cmd.set_camera_zoom(zoom)
    elif _bytes_eq(tim, tlen, "focus_selected"):
        cmd.kind = CMD_FOCUS_SELECTED
        cmd.entity_id = target
    elif _bytes_eq(tim, tlen, "set_view_mode"):
        cmd.kind = CMD_SET_VIEW_MODE
        var mbuf = StaticTuple[UInt8, 16](fill=0)
        var mp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=mbuf)))
        var mlen = _json_get_str(req_ptr, req_len, "mode", mp, 16)
        var mim = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(mp))
        if _bytes_eq(mim, mlen, "2d") or _bytes_eq(mim, mlen, "2D"): cmd.arg0 = VIEW_MODE_2D
        elif _bytes_eq(mim, mlen, "ui") or _bytes_eq(mim, mlen, "UI"): cmd.arg0 = VIEW_MODE_UI
        elif _bytes_eq(mim, mlen, "3d") or _bytes_eq(mim, mlen, "3D"): cmd.arg0 = VIEW_MODE_3D
        else: known = False
        _ = mbuf[0]
    elif _bytes_eq(tim, tlen, "set_theme"):
        cmd.kind = CMD_SET_THEME
        if _json_find_val_start(req_ptr, req_len, "light") >= 0:
            known = _json_get_u32(req_ptr, req_len, "light", cmd.arg0)
            cmd.flags |= CMD_FLAG_HAS_LIGHT
        var hbuf = StaticTuple[UInt8, 16](fill=0)
        var hp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=hbuf)))
        var hlen = _json_get_str(req_ptr, req_len, "accent_hex", hp, 16)
        if hlen > 0 and ui_parse_hex_color(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(hp)), hlen, cmd.arg1):
            cmd.flags |= CMD_FLAG_HAS_ACCENT
        _ = hbuf[0]
    elif _bytes_eq(tim, tlen, "set_color"):
        cmd.kind = CMD_SET_COLOR
        cmd.entity_id = target
        var buf = Array[UInt8, 16](fill=0)
        var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
        var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr))
        var n = _json_get_str(req_ptr, req_len, "target", ptr, 16)
        if _bytes_eq(src, n, "albedo"): cmd.arg0 = COLOR_ALBEDO
        elif _bytes_eq(src, n, "emission"): cmd.arg0 = COLOR_EMISSION
        elif _bytes_eq(src, n, "light"): cmd.arg0 = COLOR_LIGHT
        else: known = False
        n = _json_get_str(req_ptr, req_len, "hex", ptr, 16)
        known &= cmd.entity_id != INVALID_ENTITY and n >= 6 and n <= 7 and ui_parse_hex_color(src, n, cmd.arg1)
        _ = buf.unsafe_ptr()
    elif _bytes_eq(tim, tlen, "undo"):
        cmd.kind = CMD_UNDO
    elif _bytes_eq(tim, tlen, "redo"):
        cmd.kind = CMD_REDO
    elif _bytes_eq(tim, tlen, "checkpoint_save"):
        cmd.kind = CMD_CHECKPOINT_SAVE
        var lbuf = StaticTuple[UInt8, 16](fill=0)
        var lp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=lbuf)))
        var llen = _json_get_str(req_ptr, req_len, "label", lp, 16)
        if llen > 0:
            var cn = min(llen, 8)
            while cn < llen and (lbuf[cn] & 0xC0) == 0x80: cn -= 1  # Never split a UTF-8 code point
            for k in range(cn): cmd.tag[k] = lbuf[k]
            cmd.tag_len = UInt32(cn)
        else:
            var d = String("agent")
            var db = d.as_bytes()
            for k in range(len(db)): cmd.tag[k] = db[k]
            cmd.tag_len = UInt32(len(db))
        _ = lbuf[0]
    elif _bytes_eq(tim, tlen, "checkpoint_restore"):
        cmd.kind = CMD_CHECKPOINT_RESTORE
        cmd.arg0 = 0
        known = _json_get_u32(req_ptr, req_len, "id", cmd.arg0, True)
    elif _bytes_eq(tim, tlen, "play_toggle"):
        cmd.kind = CMD_PLAY_TOGGLE
    elif _bytes_eq(tim, tlen, "play_stop"):
        cmd.kind = CMD_PLAY_STOP
    elif _bytes_eq(tim, tlen, "play_step"):
        cmd.kind = CMD_PLAY_STEP
    elif _bytes_eq(tim, tlen, "group") or _bytes_eq(tim, tlen, "ungroup"):
        cmd.kind = CMD_GROUP if _bytes_eq(tim, tlen, "group") else CMD_UNGROUP
    elif _bytes_eq(tim, tlen, "align") or _bytes_eq(tim, tlen, "distribute"):
        cmd.kind = CMD_ALIGN if _bytes_eq(tim, tlen, "align") else CMD_DISTRIBUTE
        var ax = parse_axis_arg(req_ptr, req_len)
        known = ax >= 0; cmd.arg0 = UInt32(max(ax, 0))
    elif _bytes_eq(tim, tlen, "reparent"):
        cmd.kind = CMD_REPARENT; cmd.entity_id = target
        var par = _resolve_entity_arg(state, req_ptr, req_len, "parent_id")
        var kw = parse_opt_bool_arg(req_ptr, req_len, "keep_world", False)
        known = par != INVALID_ENTITY and kw >= 0
        cmd.arg0 = UInt32(par & 0xFFFFFFFF); cmd.arg1 = UInt32(par >> 32); cmd.flags = UInt8(1 if kw == 1 else 0)
    elif _bytes_eq(tim, tlen, "bind_role"):
        cmd.kind = CMD_BIND_ROLE; cmd.entity_id = target
        var rbuf = StaticTuple[UInt8, 32](fill=0)
        var rp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=rbuf)))
        var rlen = _json_get_str(req_ptr, req_len, "role", rp, 32, unique=True)
        known = rlen > 0 and target != INVALID_ENTITY
        var rh = ecs_role_hash_bytes(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(rp)), rlen) if rlen > 0 else UInt64(0)
        cmd.arg0 = UInt32(rh & 0xFFFFFFFF); cmd.arg1 = UInt32(rh >> 32)
        keep(rbuf)
    elif _bytes_eq(tim, tlen, "open_project") and state.file_mode == 0:
        cmd.kind = CMD_OPEN_PROJECT
        var path = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.project_request)))
        var n = _json_get_str(req_ptr, req_len, "path", path, 256, unique=True)
        known = n > 0 and n <= 240
        cmd.arg0 = UInt32(max(0, n))
    elif _bytes_eq(tim, tlen, "new_scene"):
        cmd.kind = CMD_NEW_SCENE
    elif _bytes_eq(tim, tlen, "save_scene"):
        cmd.kind = CMD_SAVE_SCENE
    elif _bytes_eq(tim, tlen, "load_scene"):
        cmd.kind = CMD_LOAD_SCENE
    elif _bytes_eq(tim, tlen, "set_sirius_gi"):
        cmd.kind = CMD_SET_SIRIUS_GI
        cmd.arg0 = 2
        known = _json_get_u32(req_ptr, req_len, "enabled", cmd.arg0, True)
    elif _bytes_eq(tim, tlen, "set_animation"):
        cmd.kind = CMD_SET_ANIM
        known = _json_get_u32(req_ptr, req_len, "slot", cmd.arg0, True)
        known &= _json_get_u32(req_ptr, req_len, "action", cmd.arg1, True)
        _ = _json_get_f32(req_ptr, req_len, "value", cmd.f0)
        cmd.f1 = Float32(0.25) if cmd.arg1 == 1 else Float32(0.0)
        _ = _json_get_f32(req_ptr, req_len, "blend", cmd.f1); _ = _json_get_f32(req_ptr, req_len, "weight", cmd.f1)
        _ = _json_get_f32(req_ptr, req_len, "bone", cmd.f2); _ = _json_get_f32(req_ptr, req_len, "x", cmd.f3)
        _ = _json_get_f32(req_ptr, req_len, "y", cmd.f4); _ = _json_get_f32(req_ptr, req_len, "z", cmd.f5)
    else:
        known = False

    if not known:
        fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"unknown_or_malformed_tool\"}")
        if pos < out_cap:
            out_res[unsafe_offset=pos] = 0
        _ = tname_arr[0]
        return 0

    var res = CommandResult.fail()
    if cmd.kind == CMD_SAVE_SCENE or cmd.kind == CMD_LOAD_SCENE:
        res = agent_file_action(state, frame, cmd, req_ptr, req_len, alloc_fn, free_fn)
    else:
        res = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    if res.ok:
        state.ai.tool_exec_count += 1
        fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\""); fmt_bytes(out_res, pos, out_cap, tim, tlen)
        fmt_str(out_res, pos, out_cap, "\"")
        if res.entity_id != INVALID_ENTITY:
            fmt_str(out_res, pos, out_cap, ",\"entity_id\":"); fmt_u64(out_res, pos, out_cap, UInt64(entity_index(res.entity_id)))
        if cmd.kind == CMD_CHECKPOINT_SAVE or cmd.kind == CMD_CHECKPOINT_RESTORE:
            fmt_str(out_res, pos, out_cap, ",\"checkpoint_id\":"); fmt_u64(out_res, pos, out_cap, UInt64(res.val_u32))
        fmt_str(out_res, pos, out_cap, "}")
    else:
        fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"tool\":\""); fmt_bytes(out_res, pos, out_cap, tim, tlen)
        fmt_str(out_res, pos, out_cap, "\",\"error\":\""); fmt_str(out_res, pos, out_cap, _err_str(res.err_code))
        fmt_str(out_res, pos, out_cap, "\"}")
    if pos < out_cap:
        out_res[unsafe_offset=pos] = 0

    var log_arr = StaticTuple[UInt8, 96](fill=0)
    var lp2 = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=log_arr)))
    var ln = 0
    fmt_str(lp2, ln, 96, "Agent "); fmt_bytes(lp2, ln, 96, tim, tlen)
    fmt_str(lp2, ln, 96, " -> OK" if res.ok else " -> ")
    if not res.ok:
        fmt_str(lp2, ln, 96, _err_str(res.err_code))
    ai_chat_append_bytes(state, AI_ROLE_TOOL, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(lp2)), ln)
    if not res.ok:
        editor_set_status(state, "Agent tool blocked/failed", LOG_WARN)
    elif cmd.kind != CMD_SET_SIRIUS_GI and cmd.kind != CMD_SET_THEME and cmd.kind != CMD_SET_SELECTION:
        editor_set_status(state, "Ready", LOG_INFO)
    keep(tname_arr); keep(log_arr)
    return 1 if res.ok else 0


def ai_push_config(mut state: EditorWorldState, frame: FrameState):
    if frame.ai_bridge_ptr == 0:
        return
    var br = Pointer[AiBridgeTable, ImmAnyOrigin](unsafe_from_address=Int(frame.ai_bridge_ptr))[]
    var cfg = StaticTuple[UInt8, 512](fill=0)
    var cp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=cfg)))
    var n = 0
    fmt_str(cp, n, 512, "{\"provider_id\":"); fmt_u64(cp, n, 512, UInt64(state.ai.provider_id))
    fmt_str(cp, n, 512, ",\"model\":\""); fmt_bytes(cp, n, 512, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.ai.model_buf))), Int(state.ai.model_len))
    fmt_str(cp, n, 512, "\",\"endpoint\":\""); fmt_bytes(cp, n, 512, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.ai.endpoint_buf))), Int(state.ai.endpoint_len))
    fmt_str(cp, n, 512, "\",\"key_env\":\""); fmt_bytes(cp, n, 512, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.ai.key_env_buf))), Int(state.ai.key_env_len))
    fmt_str(cp, n, 512, "\",\"temperature\":"); fmt_f32(cp, n, 512, state.ai.temperature, 2)
    fmt_str(cp, n, 512, ",\"max_tokens\":"); fmt_i32(cp, n, 512, state.ai.max_tokens)
    fmt_str(cp, n, 512, ",\"auto_approve\":"); fmt_u64(cp, n, 512, UInt64(0 if (state.ai.writes_locked != 0 or state.ai.auto_approve_tools == 0) else 1))
    fmt_str(cp, n, 512, "}")
    _ = br.configure(br.ctx, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(cp)), UInt32(n), 0)
    state.ai.config_dirty = 0
    keep(cfg)


def ai_poll_and_sync(
    mut state: EditorWorldState,
    mut frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Polls host AI runtime for responses, status/tokens, and pending real-time ECS tool calls."""
    if frame.ai_bridge_ptr == 0:
        return False
    var br = Pointer[AiBridgeTable, ImmAnyOrigin](unsafe_from_address=Int(frame.ai_bridge_ptr))[]
    if state.ai.config_dirty != 0:
        ai_push_config(state, frame)

    if state.layout_dirty != 0 or (frame.time_seconds - state.ai.last_ctx_publish_s) > 0.75:
        var sbuf = Array[UInt8, 4096](fill=0)
        var sp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(sbuf.unsafe_ptr()))
        var sn = ai_serialize_scene_json(state, frame, sp, 4095)
        _ = br.publish_scene_ctx(br.ctx, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(sp)), UInt32(sn), 0)
        state.ai.last_ctx_publish_s = frame.time_seconds
        keep(sbuf)

    var st = AiStatus.empty()
    var rbuf = Array[UInt8, 2048](fill=0)
    var rp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(rbuf.unsafe_ptr()))
    var active = br.poll_state(
        br.ctx, OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=st))), rp, 2047,
    )
    if st.state != state.ai.last_status.state or st.queued_count != state.ai.last_status.queued_count:
        state.layout_dirty = 1
    state.ai.last_status = st
    if st.response_seq != state.ai.last_response_seq:
        state.ai.last_response_seq = st.response_seq
        var rlen = min(Int(st.text_len), 2047)
        if rlen > 0:
            ai_chat_append_bytes(state, AI_ROLE_ASSISTANT, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(rp)), rlen)
        state.layout_dirty = 1
    keep(rbuf)

    # Aligned 4096B tool request/response buffers (zero truncation vs pal_ai.c AI_TOOL_JSON_MAX)
    var rid: UInt32 = 0
    var req_buf = Array[UInt8, 4096](fill=0)
    var req_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(req_buf.unsafe_ptr()))
    var serviced = False
    if br.poll_tool_req(br.ctx, Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=rid))), req_p, 4095) == 1:
        var req_len = 0
        while req_len < 4095 and req_p[unsafe_offset=req_len] != 0:
            req_len += 1
        var res_buf = Array[UInt8, 4096](fill=0)
        var res_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(res_buf.unsafe_ptr()))
        var ok_code = ai_execute_tool_json(
            state, frame, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(req_p)), req_len,
            res_p, 4095, alloc_fn, free_fn,
        )
        _ = br.submit_tool_result(br.ctx, rid, ok_code, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(res_p)))
        serviced = True
        state.layout_dirty = 1
        keep(res_buf)
    keep(req_buf)
    return active != 0 or serviced or st.state == AI_STATE_THINKING or st.state == AI_STATE_STREAMING or st.state == AI_STATE_TOOL_WAIT or st.queued_count > 0
