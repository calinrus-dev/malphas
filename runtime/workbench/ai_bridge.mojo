from std.utils import StaticTuple
from workbench.tool_args import (
    _json_get_f32, _json_get_str, _json_get_u32, find_argument as _json_find_val_start, json_text, parse_axis_arg,
    parse_held_keys, parse_opt_bool_arg, read_uint32,
)
from abi.host import (
    AI_STATE_STREAMING, AI_STATE_THINKING, AI_STATE_TOOL_WAIT,
    AiStatus, AllocPagesFn, FrameState, FreePagesFn,
)
from ecs import Entity
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.slab import (
    COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z, COMP_DISABLED, COMP_PREFAB, COMP_RENDER,
    slab_col_f32, slab_has_col, slab_header,
)
from ecs.world import ecs_get_telemetry
from math.xform import Quat
from scene.scene_prefabs import (
    PREFAB_AMBER, PREFAB_CHROME_ORB, PREFAB_COLUMN, PREFAB_EMERALD, PREFAB_GOLD_ORB,
    PREFAB_LIGHT_CANOPY, PREFAB_MONOLITH, PREFAB_PEDESTAL, PREFAB_WALL_BACK,
    PREFAB_WALL_CRIMSON, PREFAB_WALL_TEAL,
)
from scene.scene_animation import cue_tag
from scene.scene_refs import ecs_role_hash_bytes
from scene.scene_state import scene_root, scene_state_get
from renderer.planner import project_world_to_screen
from workbench.state_fmt import LabelText, fmt_bytes, fmt_f32, fmt_json_text, fmt_str, fmt_u64, text_ptr, text_span
from workbench.light_properties import light_property_command
from workbench.rotation import DEGREES, object_angles
from ui.ui import ui_parse_hex_color
from workbench.documents import agent_file_action
from workbench.project import valid_scene_name
from scene.scene_components import rhi_lookup_scene_comp_ids
from workbench.play_query import LOG_NEWEST, LOG_PAGE_LINES, ai_serialize_log_json, ai_serialize_play_state_json
from workbench.scene_query import SCENE_PAGE_SIZE, ai_serialize_entity_json, ai_serialize_scene_json
from workbench.scene_tools import component_command, component_named, field_command, scene_attachment_command, scene_choice_command
from workbench.scene_color import COLOR_ALBEDO, COLOR_EMISSION, COLOR_LIGHT
from workbench.command_types import CMD_FLAG_HAS_SLOT, MAX_STEP_TICKS
from workbench.commands import (
    CMD_SET_SCENE_CHOICE, CMD_SET_MATERIAL_PREVIEW, CMD_SET_INSPECTOR_SECTION, CMD_SET_SCENE_ICONS,
    CMD_ERR_FILE_EXISTS, CMD_ERR_SCENE_NAME, CMD_ERR_INVALID_ENTITY, CMD_ERR_NON_FINITE,
    CMD_ERR_NOT_PLAYING, CMD_ERR_PIE_ACTIVE, CMD_ERR_TAPE_ACTIVE, CMD_ERR_WRITES_LOCKED, CMD_ERR_UNSAVED,
    CMD_CHECKPOINT_RESTORE, CMD_CHECKPOINT_SAVE, CMD_CYCLE_MATERIAL, CMD_DELETE, CMD_DUPLICATE,
    CMD_FLAG_HAS_ACCENT, CMD_FLAG_HAS_LIGHT, CMD_FLAG_HAS_SCALE,
    CMD_FLAG_HAS_X, CMD_FLAG_HAS_Y, CMD_FLAG_HAS_YAW, CMD_FLAG_HAS_Z,
    CMD_FOCUS_SELECTED, CMD_LOAD_SCENE, CMD_NEW_SCENE, CMD_OPEN_PROJECT, CMD_SAVE_SCENE,
    CMD_ALIGN, CMD_BIND_ROLE, CMD_UNBIND_ROLE, CMD_DISTRIBUTE, CMD_GROUP, CMD_UNGROUP, CMD_REPARENT,
    CMD_PLAY_RECORD, CMD_PLAY_REPLAY, CMD_PLAY_STEP, CMD_PLAY_STOP, CMD_PLAY_TOGGLE, CMD_REDO, CMD_UNDO,
    CMD_ANIM_CUE, CMD_SET_ANIM, CMD_SET_CAMERA, CMD_SET_COLOR, CMD_SET_FIELD_F32, CMD_SET_SELECTION,
    CMD_SET_ROTATION, CMD_SET_SIRIUS_GI, CMD_SET_THEME, CMD_SET_TRANSFORM, CMD_SET_VIEW_MODE, CMD_SET_VISIBILITY,
    CMD_SPAWN, CMD_SPAWN_PRIMITIVE, CMD_SPAWN_CHILD, CMD_SRC_AGENT,
    CMD_TOGGLE_DATA, CMD_TOGGLE_VELOCITY, CommandResult, EditorCommand, dispatch_tape_command, editor_dispatch_command,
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
)

comptime SPATIAL_GRID_W: Int = 24
comptime SPATIAL_GRID_H: Int = 12


def _resolve_entity_arg(
    state: EditorWorldState, ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan = "entity_id"
) -> UInt64:
    var offset = _json_find_val_start(ptr, length, key, True)
    if offset == -1:
        return state.selected_entity_id if key == "entity_id" else INVALID_ENTITY
    var index = read_uint32(ptr, length, offset)
    if index == 0 and key == "parent_id":
        return scene_root(state.ecs)
    if index <= 0 or index >= Int(state.ecs.raw().max_entities):
        return INVALID_ENTITY
    var rec = state.ecs.raw().entities()[unsafe_offset=index]
    return make_entity_id(UInt32(index), state.ecs.raw().generation_of(index)) if rec.is_alive() else INVALID_ENTITY


def _err_str(code: UInt32) -> StaticString:
    if code == CMD_ERR_WRITES_LOCKED: return "writes_locked"
    if code == CMD_ERR_PIE_ACTIVE: return "pie_active"
    if code == CMD_ERR_NOT_PLAYING: return "not_playing"
    if code == CMD_ERR_TAPE_ACTIVE: return "tape_active"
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
    var host = frame.render_table()
    ref raw = state.ecs.raw()
    var ents = raw.entities()
    var archs = raw.archetypes()
    var lim = min(Int(raw.next_entity_index), Int(raw.max_entities))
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
        var eid = make_entity_id(UInt32(idx), raw.generation_of(idx))
        var tel = ecs_get_telemetry(raw, eid)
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
        var name = editor_entity_icon_and_name(state.ecs, cids, eid, tel.prefab_id, state.meshes, host)[1].as_bytes()
        fmt_json_text(out_buf, pos, cap, name.unsafe_ptr(), len(name))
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
        fmt_json_text(out_buf, pos, cap, text_ptr(cp.label), Int(cp.label_len))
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
    var tool = json_text[48](req_ptr, req_len, "tool")
    var pos = 0
    if tool.length == 0:
        fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"missing_tool\"}")
        return 0

    # Read-only queries (always allowed even when writes_locked == 1!)
    if tool == "inspect_scene":
        var after = UInt32(0)
        var limit = SCENE_PAGE_SIZE
        if not _json_get_u32(req_ptr, req_len, "after", after, True) or not _json_get_u32(req_ptr, req_len, "limit", limit, True):
            limit = 0
        return Int32(ai_serialize_scene_json(state, frame, out_res, out_cap, after, limit) > 0)
    if tool == "spatial_view":
        _ = ai_serialize_spatial_view_json(state, frame, out_res, out_cap)
        return 1
    if tool == "checkpoint_list":
        _ = ai_serialize_checkpoints_json(state, out_res, out_cap)
        return 1
    if tool == "play_state":
        ai_serialize_play_state_json(state, frame, json_text[32](req_ptr, req_len, "role", unique=True), out_res, out_cap)
        return 1
    if tool == "read_log":
        var offset = LOG_NEWEST
        var lines = LOG_PAGE_LINES
        if not _json_get_u32(req_ptr, req_len, "offset", offset, True) or not _json_get_u32(req_ptr, req_len, "limit", lines, True):
            lines = 0
        return Int32(ai_serialize_log_json(state, out_res, out_cap, offset, lines) > 0)

    # Mutating / stateful tools -> construct EditorCommand(CMD_SRC_AGENT) & dispatch!
    var cmd = EditorCommand.make(0, CMD_SRC_AGENT)
    # Missing targets may use the selection. Reject invalid explicit IDs before dispatch
    # so a bad request cannot change the selection, its history or an agent checkpoint.
    var target = _resolve_entity_arg(state, req_ptr, req_len)
    if target == INVALID_ENTITY:
        var offset = _json_find_val_start(req_ptr, req_len, "entity_id", True)
        var clear = tool == "set_selection" and read_uint32(req_ptr, req_len, offset) == 0
        if offset != -1 and not clear:
            fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"invalid_entity\"}")
            if pos < out_cap:
                out_res[unsafe_offset=pos] = 0
            return 0
    if tool == "inspect_entity" and target != INVALID_ENTITY:
        var whole = _json_find_val_start(req_ptr, req_len, "component", True) == -1
        var only = component_named(state.ecs, target, json_text[32](req_ptr, req_len, "component", unique=True))
        if whole or only >= 0:
            ai_serialize_entity_json(state, target, only, out_res, out_cap)
            return 1
    var known = True
    if tool == "spawn_entity":
        cmd.kind = CMD_SPAWN
        var prefab = json_text[24](req_ptr, req_len, "prefab")
        if prefab.length > 0:
            if prefab == "monolith": cmd.arg0 = PREFAB_MONOLITH
            elif prefab == "amber" or prefab == "sphere": cmd.arg0 = PREFAB_AMBER
            elif prefab == "emerald" or prefab == "torus": cmd.arg0 = PREFAB_EMERALD
            elif prefab == "pedestal": cmd.arg0 = PREFAB_PEDESTAL
            elif prefab == "column": cmd.arg0 = PREFAB_COLUMN
            elif prefab == "canopy" or prefab == "light": cmd.arg0 = PREFAB_LIGHT_CANOPY
            elif prefab == "chrome": cmd.arg0 = PREFAB_CHROME_ORB
            elif prefab == "gold": cmd.arg0 = PREFAB_GOLD_ORB
            elif prefab == "crimson_wall": cmd.arg0 = PREFAB_WALL_CRIMSON
            elif prefab == "teal_wall": cmd.arg0 = PREFAB_WALL_TEAL
            elif prefab == "back_wall": cmd.arg0 = PREFAB_WALL_BACK
            else: known = False
        if _json_get_f32(req_ptr, req_len, "x", cmd.f0): cmd.flags |= CMD_FLAG_HAS_X
        if _json_get_f32(req_ptr, req_len, "y", cmd.f1): cmd.flags |= CMD_FLAG_HAS_Y
        if _json_get_f32(req_ptr, req_len, "z", cmd.f2): cmd.flags |= CMD_FLAG_HAS_Z
        if _json_get_f32(req_ptr, req_len, "scale", cmd.f3): cmd.flags |= CMD_FLAG_HAS_SCALE
        if _json_get_f32(req_ptr, req_len, "yaw", cmd.f4): cmd.flags |= CMD_FLAG_HAS_YAW
    elif tool == "spawn_primitive":
        cmd.kind = CMD_SPAWN_PRIMITIVE
        var shape = json_text[24](req_ptr, req_len, "kind")
        for i in range(1, 7):
            if shape == state.meshes.tool_kind(UInt32(i)):
                cmd.arg0 = UInt32(i)
                break
        if state.meshes.builtin_pool:
            # Scripts written against the previously anonymous built-ins still use slot order.
            if shape == "first": cmd.arg0 = 1
            elif shape == "second": cmd.arg0 = 2
            elif shape == "third": cmd.arg0 = 3
        if shape == "point": cmd.arg0 = 7
        elif shape == "spot": cmd.arg0 = 8
        elif shape == "directional": cmd.arg0 = 9
        elif shape == "camera": cmd.arg0 = 10
        elif shape == "group": cmd.arg0 = 11
        elif cmd.arg0 == 0: known = False
        if _json_get_f32(req_ptr, req_len, "x", cmd.f0): cmd.flags |= CMD_FLAG_HAS_X
        if _json_get_f32(req_ptr, req_len, "y", cmd.f1): cmd.flags |= CMD_FLAG_HAS_Y
        if _json_get_f32(req_ptr, req_len, "z", cmd.f2): cmd.flags |= CMD_FLAG_HAS_Z
    elif tool == "spawn_child":
        cmd.kind = CMD_SPAWN_CHILD
        cmd.entity_id = target
    elif tool == "duplicate_entity":
        cmd.kind = CMD_DUPLICATE
        cmd.entity_id = target
    elif tool == "delete_entity":
        cmd.kind = CMD_DELETE
        cmd.entity_id = target
    elif tool == "set_transform":
        cmd.kind = CMD_SET_TRANSFORM
        cmd.entity_id = target
        if _json_get_f32(req_ptr, req_len, "x", cmd.f0): cmd.flags |= CMD_FLAG_HAS_X
        if _json_get_f32(req_ptr, req_len, "y", cmd.f1): cmd.flags |= CMD_FLAG_HAS_Y
        if _json_get_f32(req_ptr, req_len, "z", cmd.f2): cmd.flags |= CMD_FLAG_HAS_Z
        if _json_get_f32(req_ptr, req_len, "scale", cmd.f3): cmd.flags |= CMD_FLAG_HAS_SCALE
        if _json_get_f32(req_ptr, req_len, "yaw", cmd.f4): cmd.flags |= CMD_FLAG_HAS_YAW
        known = cmd.flags != 0
    elif tool == "set_rotation":
        # Degrees in the parent. An angle that the request leaves out keeps its value.
        known = state.ecs.is_alive(Entity.from_raw(target))
        if known:
            var a = object_angles(state.ecs, target) * DEGREES
            known = _json_get_f32(req_ptr, req_len, "pitch", a.x)
            known |= _json_get_f32(req_ptr, req_len, "yaw", a.y)
            known |= _json_get_f32(req_ptr, req_len, "roll", a.z)
            var q = Quat.from_angles(a.x / DEGREES, a.y / DEGREES, a.z / DEGREES)
            cmd.kind = CMD_SET_ROTATION
            cmd.entity_id = target
            cmd.arg0 = 1
            cmd.f0 = q.x; cmd.f1 = q.y; cmd.f2 = q.z; cmd.f3 = q.w
    elif tool == "set_inspector_section":
        cmd.kind = CMD_SET_INSPECTOR_SECTION
        known = _json_get_u32(req_ptr, req_len, "section", cmd.arg0)
    elif tool == "set_scene_icons":
        cmd.kind = CMD_SET_SCENE_ICONS
        known = _json_get_u32(req_ptr, req_len, "enabled", cmd.arg0)
    elif tool == "set_material_preview":
        cmd.kind = CMD_SET_MATERIAL_PREVIEW
        known = _json_get_u32(req_ptr, req_len, "mode", cmd.arg0)
    elif scene_attachment_command(state.ecs, target, tool.ptr(), tool.length, cmd):
        known = target != INVALID_ENTITY
    elif tool == "set_scene_choice":
        var field = json_text[24](req_ptr, req_len, "field", unique=True)
        cmd.entity_id = target
        var value: UInt32 = 0
        known = target != INVALID_ENTITY and _json_get_u32(req_ptr, req_len, "value", value)
        known &= scene_choice_command(state.ecs, field.ptr(), field.length, value, cmd)
    elif tool == "set_coverage":
        cmd.entity_id = target
        var cid = rhi_lookup_scene_comp_ids(state.ecs).coverage_cid
        known = cmd.entity_id != INVALID_ENTITY and cid >= 0
        cmd.arg0 = UInt32(max(cid, 0))
        var field = json_text[24](req_ptr, req_len, "field")
        if field == "mode":
            cmd.kind = CMD_SET_SCENE_CHOICE
            var mode = json_text[24](req_ptr, req_len, "value")
            if mode == "opaque": cmd.flags = 0
            elif mode == "mask": cmd.flags = 1
            elif mode == "blend": cmd.flags = 2
            else: known = False
        else:
            cmd.kind = CMD_SET_FIELD_F32
            if field == "opacity": cmd.arg1 = 1
            elif field == "cutoff": cmd.arg1 = 2
            elif field == "transmission": cmd.arg1 = 3
            else: known = False
            known &= _json_get_f32(req_ptr, req_len, "value", cmd.f0)
    elif tool == "set_light":
        var field = json_text[24](req_ptr, req_len, "field")
        cmd.entity_id = target
        known = cmd.entity_id != INVALID_ENTITY and _json_get_f32(req_ptr, req_len, "value", cmd.f0)
        known &= light_property_command(state.ecs, field.ptr(), field.length, cmd)
    elif tool == "add_component" or tool == "remove_component":
        var component = json_text[32](req_ptr, req_len, "component", unique=True)
        known = target != INVALID_ENTITY and component_command(state.ecs, target, component, tool == "remove_component", cmd)
    elif tool == "set_field" and _json_find_val_start(req_ptr, req_len, "component", True) != -1:
        cmd.entity_id = target
        var component = json_text[32](req_ptr, req_len, "component", unique=True)
        var field = json_text[32](req_ptr, req_len, "field", unique=True)
        known = target != INVALID_ENTITY and _json_get_f32(req_ptr, req_len, "value", cmd.f0)
        known &= field_command(state.ecs, component, field, cmd)
    elif tool == "set_field":
        cmd.kind = CMD_SET_FIELD_F32
        cmd.entity_id = target
        var ok_a = _json_get_u32(req_ptr, req_len, "comp_id", cmd.arg0)
        var ok_b = _json_get_u32(req_ptr, req_len, "field_idx", cmd.arg1)
        var ok_v = _json_get_f32(req_ptr, req_len, "value", cmd.f0)
        if not (ok_a and ok_b and ok_v):
            known = False
    elif tool == "toggle_velocity":
        cmd.kind = CMD_TOGGLE_VELOCITY
        cmd.entity_id = target
    elif tool == "toggle_data":
        cmd.kind = CMD_TOGGLE_DATA
        cmd.entity_id = target
    elif tool == "set_selection":
        cmd.kind = CMD_SET_SELECTION
        cmd.entity_id = target
    elif tool == "set_visibility":
        cmd.kind = CMD_SET_VISIBILITY
        cmd.entity_id = target
        cmd.arg0 = 2
        known = _json_get_u32(req_ptr, req_len, "visible", cmd.arg0, True)
    elif tool == "set_camera":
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
    elif tool == "focus_selected":
        cmd.kind = CMD_FOCUS_SELECTED
        cmd.entity_id = target
    elif tool == "set_view_mode":
        cmd.kind = CMD_SET_VIEW_MODE
        var mode = json_text[16](req_ptr, req_len, "mode")
        if mode == "2d" or mode == "2D": cmd.arg0 = VIEW_MODE_2D
        elif mode == "ui" or mode == "UI": cmd.arg0 = VIEW_MODE_UI
        elif mode == "3d" or mode == "3D": cmd.arg0 = VIEW_MODE_3D
        else: known = False
    elif tool == "set_theme":
        cmd.kind = CMD_SET_THEME
        if _json_find_val_start(req_ptr, req_len, "light") >= 0:
            known = _json_get_u32(req_ptr, req_len, "light", cmd.arg0)
            cmd.flags |= CMD_FLAG_HAS_LIGHT
        var accent = json_text[16](req_ptr, req_len, "accent_hex")
        if accent.length > 0 and ui_parse_hex_color(accent.ptr(), accent.length, cmd.arg1):
            cmd.flags |= CMD_FLAG_HAS_ACCENT
    elif tool == "set_color":
        cmd.kind = CMD_SET_COLOR
        cmd.entity_id = target
        var surface = json_text[16](req_ptr, req_len, "target")
        if surface == "albedo": cmd.arg0 = COLOR_ALBEDO
        elif surface == "emission": cmd.arg0 = COLOR_EMISSION
        elif surface == "light": cmd.arg0 = COLOR_LIGHT
        else: known = False
        var hex = json_text[16](req_ptr, req_len, "hex")
        known &= cmd.entity_id != INVALID_ENTITY and 6 <= hex.length <= 7 and ui_parse_hex_color(hex.ptr(), hex.length, cmd.arg1)
    elif tool == "undo":
        cmd.kind = CMD_UNDO
    elif tool == "redo":
        cmd.kind = CMD_REDO
    elif tool == "checkpoint_save":
        cmd.kind = CMD_CHECKPOINT_SAVE
        var label = json_text[16](req_ptr, req_len, "label")
        if label.length > 0:
            var cn = min(label.length, 8)
            while cn < label.length and (label.bytes[cn] & 0xC0) == 0x80: cn -= 1  # Never split a UTF-8 code point
            for k in range(cn): cmd.tag[k] = label.bytes[k]
            cmd.tag_len = UInt32(cn)
        else:
            var d = String("agent")
            var db = d.as_bytes()
            for k in range(len(db)): cmd.tag[k] = db[k]
            cmd.tag_len = UInt32(len(db))
    elif tool == "checkpoint_restore":
        cmd.kind = CMD_CHECKPOINT_RESTORE
        cmd.arg0 = 0
        known = _json_get_u32(req_ptr, req_len, "id", cmd.arg0, True)
    elif tool == "play_toggle":
        cmd.kind = CMD_PLAY_TOGGLE
        var paused = parse_opt_bool_arg(req_ptr, req_len, "paused")
        known = paused >= 0; cmd.arg0 = UInt32(max(paused, 0))
    elif tool == "play_stop":
        cmd.kind = CMD_PLAY_STOP
    elif tool == "play_record" or tool == "play_replay":
        cmd.kind = CMD_PLAY_RECORD if tool == "play_record" else CMD_PLAY_REPLAY
        var name = json_text[40](req_ptr, req_len, "name", unique=True)
        var paused = parse_opt_bool_arg(req_ptr, req_len, "paused")
        var check = parse_opt_bool_arg(req_ptr, req_len, "check", tool == "play_replay")
        known = valid_scene_name(name.ptr(), name.length) and paused >= 0 and check >= 0
        known = known and (check == 0 or tool == "play_replay")  # A recording has nothing to compare.
        cmd.arg0 = UInt32(max(paused, 0)); cmd.arg1 = UInt32(max(check, 0))
    elif tool == "play_step":
        cmd.kind = CMD_PLAY_STEP
        cmd.arg0 = 1
        known = _json_get_u32(req_ptr, req_len, "ticks", cmd.arg0, True) and 1 <= cmd.arg0 <= MAX_STEP_TICKS
        known &= parse_held_keys(req_ptr, req_len, cmd)
    elif tool == "group" or tool == "ungroup":
        cmd.kind = CMD_GROUP if tool == "group" else CMD_UNGROUP
    elif tool == "align" or tool == "distribute":
        cmd.kind = CMD_ALIGN if tool == "align" else CMD_DISTRIBUTE
        var ax = parse_axis_arg(req_ptr, req_len)
        known = ax >= 0; cmd.arg0 = UInt32(max(ax, 0))
    elif tool == "reparent":
        cmd.kind = CMD_REPARENT; cmd.entity_id = target
        var par = _resolve_entity_arg(state, req_ptr, req_len, "parent_id")
        var kw = parse_opt_bool_arg(req_ptr, req_len, "keep_world", False)
        known = par != INVALID_ENTITY and kw >= 0
        cmd.arg0 = UInt32(par & 0xFFFFFFFF); cmd.arg1 = UInt32(par >> 32); cmd.flags = UInt8(1 if kw == 1 else 0)
    elif tool == "bind_role" or tool == "unbind_role":
        cmd.kind = CMD_BIND_ROLE if tool == "bind_role" else CMD_UNBIND_ROLE
        cmd.entity_id = target
        var role = json_text[32](req_ptr, req_len, "role", unique=True)
        known = role.length > 0 and (target != INVALID_ENTITY or cmd.kind == CMD_UNBIND_ROLE)
        var rh = ecs_role_hash_bytes(role.ptr(), role.length) if role.length > 0 else UInt64(0)
        cmd.arg0 = UInt32(rh & 0xFFFFFFFF); cmd.arg1 = UInt32(rh >> 32)
    elif tool == "open_project" and state.file_mode == 0:
        cmd.kind = CMD_OPEN_PROJECT
        var path = text_span(state.project_request).unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
        var n = _json_get_str(req_ptr, req_len, "path", path, 256, unique=True)
        known = n > 0 and n <= 240
        cmd.arg0 = UInt32(max(0, n))
    elif tool == "new_scene":
        cmd.kind = CMD_NEW_SCENE
    elif tool == "save_scene":
        cmd.kind = CMD_SAVE_SCENE
    elif tool == "load_scene":
        cmd.kind = CMD_LOAD_SCENE
    elif tool == "set_sirius_gi":
        cmd.kind = CMD_SET_SIRIUS_GI
        cmd.arg0 = 2
        known = _json_get_u32(req_ptr, req_len, "enabled", cmd.arg0, True)
    elif tool == "set_animation":
        cmd.kind = CMD_SET_ANIM
        # Without an `entity_id` the slot counts, and not the selection.
        if _json_find_val_start(req_ptr, req_len, "entity_id", True) != -1: cmd.entity_id = target
        known = _json_get_u32(req_ptr, req_len, "slot", cmd.arg0, True)
        if _json_find_val_start(req_ptr, req_len, "slot", True) != -1: cmd.flags = CMD_FLAG_HAS_SLOT
        known &= _json_get_u32(req_ptr, req_len, "action", cmd.arg1, True)
        _ = _json_get_f32(req_ptr, req_len, "value", cmd.f0)
        cmd.f1 = Float32(0.25) if cmd.arg1 == 1 else Float32(0.0)
        _ = _json_get_f32(req_ptr, req_len, "blend", cmd.f1); _ = _json_get_f32(req_ptr, req_len, "weight", cmd.f1)
        _ = _json_get_f32(req_ptr, req_len, "bone", cmd.f2); _ = _json_get_f32(req_ptr, req_len, "x", cmd.f3)
        _ = _json_get_f32(req_ptr, req_len, "y", cmd.f4); _ = _json_get_f32(req_ptr, req_len, "z", cmd.f5)
    elif tool == "add_cue":
        cmd.kind = CMD_ANIM_CUE
        cmd.entity_id = target
        var kind = json_text[16](req_ptr, req_len, "kind", unique=True)
        known = target != INVALID_ENTITY and _json_get_f32(req_ptr, req_len, "time", cmd.f0)
        if kind == "audio": cmd.f1 = 0.0
        elif kind == "vfx": cmd.f1 = 1.0
        elif kind == "gameplay": cmd.f1 = 2.0
        elif kind == "custom": cmd.f1 = 3.0
        else: known = False
        var name = json_text[32](req_ptr, req_len, "name", unique=True)
        if kind == "custom" or _json_find_val_start(req_ptr, req_len, "name", True) != -1: known &= name.length > 0
        cmd.merge_key = cue_tag(StringSpan(unsafe_from_utf8=name.span())) if name.length > 0 else cue_tag("cue_default")
        var value = UInt32(0); var clip = UInt32(0)
        known &= _json_get_u32(req_ptr, req_len, "value", value, True) and _json_get_u32(req_ptr, req_len, "clip", clip, True)
        known &= value <= UInt32(16777216)  # Exact integer range of Float32 cmd.f3.
        cmd.f3 = Float32(value)
        if _json_find_val_start(req_ptr, req_len, "clip", True) != -1: cmd.f4 = Float32(clip) + 1.0
        _ = _json_get_f32(req_ptr, req_len, "weight", cmd.f2)
    else:
        known = False

    if not known:
        fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"error\":\"unknown_or_malformed_tool\"}")
        if pos < out_cap:
            out_res[unsafe_offset=pos] = 0
        return 0

    var res = CommandResult.fail()
    if cmd.kind == CMD_SAVE_SCENE or cmd.kind == CMD_LOAD_SCENE:
        res = agent_file_action(state, frame, cmd, req_ptr, req_len, alloc_fn, free_fn)
    elif cmd.kind == CMD_PLAY_RECORD or cmd.kind == CMD_PLAY_REPLAY:
        var name = json_text[40](req_ptr, req_len, "name", unique=True)
        res = dispatch_tape_command(state, frame, cmd, name.span(), alloc_fn, free_fn)
    else:
        res = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    if res.ok:
        if cmd.kind == CMD_BIND_ROLE:
            _ = state.role_names.add(json_text[32](req_ptr, req_len, "role", unique=True).span())
        state.ai.tool_exec_count += 1
        fmt_str(out_res, pos, out_cap, "{\"ok\":true,\"tool\":\""); fmt_bytes(out_res, pos, out_cap, tool.ptr(), tool.length)
        fmt_str(out_res, pos, out_cap, "\"")
        if res.entity_id != INVALID_ENTITY:
            fmt_str(out_res, pos, out_cap, ",\"entity_id\":"); fmt_u64(out_res, pos, out_cap, UInt64(entity_index(res.entity_id)))
        if cmd.kind == CMD_CHECKPOINT_SAVE or cmd.kind == CMD_CHECKPOINT_RESTORE:
            fmt_str(out_res, pos, out_cap, ",\"checkpoint_id\":"); fmt_u64(out_res, pos, out_cap, UInt64(res.val_u32))
        if res.reason:
            fmt_str(out_res, pos, out_cap, ",\"detail\":\""); fmt_str(out_res, pos, out_cap, res.reason)
            fmt_str(out_res, pos, out_cap, "\"")
        fmt_str(out_res, pos, out_cap, "}")
    else:
        fmt_str(out_res, pos, out_cap, "{\"ok\":false,\"tool\":\""); fmt_bytes(out_res, pos, out_cap, tool.ptr(), tool.length)
        fmt_str(out_res, pos, out_cap, "\",\"error\":\""); fmt_str(out_res, pos, out_cap, _err_str(res.err_code))
        if res.reason:
            fmt_str(out_res, pos, out_cap, "\",\"detail\":\""); fmt_str(out_res, pos, out_cap, res.reason)
        fmt_str(out_res, pos, out_cap, "\"}")
    if pos < out_cap:
        out_res[unsafe_offset=pos] = 0

    var entry = LabelText[96]()
    entry.text("Agent "); entry.text(tool.span())
    entry.text(" -> OK" if res.ok else " -> ")
    if not res.ok:
        entry.text(_err_str(res.err_code))
    ai_chat_append_bytes(state, AI_ROLE_TOOL, entry.ptr(), entry.length)
    if not res.ok:
        if not res.reason: editor_set_status(state, "Agent tool blocked/failed", LOG_WARN)
    elif (
        cmd.kind != CMD_SET_SIRIUS_GI and cmd.kind != CMD_SET_THEME and cmd.kind != CMD_SET_SELECTION
        and cmd.kind != CMD_PLAY_TOGGLE and cmd.kind != CMD_PLAY_STOP and cmd.kind != CMD_PLAY_STEP
        and cmd.kind != CMD_PLAY_RECORD and cmd.kind != CMD_PLAY_REPLAY
    ):
        editor_set_status(state, "Ready", LOG_INFO)
    return 1 if res.ok else 0


def ai_push_config(mut state: EditorWorldState, frame: FrameState):
    var bridge = frame.ai_bridge()
    if not bridge:
        return
    ref br = bridge.value()
    var cfg = LabelText[512]()
    cfg.text("{\"provider_id\":"); cfg.u64(UInt64(state.ai.provider_id))
    cfg.text(",\"model\":\""); cfg.text(text_span(state.ai.model_buf, Int(state.ai.model_len)))
    cfg.text("\",\"endpoint\":\""); cfg.text(text_span(state.ai.endpoint_buf, Int(state.ai.endpoint_len)))
    cfg.text("\",\"key_env\":\""); cfg.text(text_span(state.ai.key_env_buf, Int(state.ai.key_env_len)))
    cfg.text("\",\"temperature\":"); cfg.f32(state.ai.temperature, 2)
    cfg.text(",\"max_tokens\":"); cfg.i32(state.ai.max_tokens)
    cfg.text(",\"auto_approve\":"); cfg.u64(UInt64(0 if (state.ai.writes_locked != 0 or state.ai.auto_approve_tools == 0) else 1))
    cfg.text("}")
    _ = br.configure(br.ctx, cfg.ptr(), UInt32(cfg.length), 0)
    state.ai.config_dirty = 0


def ai_poll_and_sync(
    mut state: EditorWorldState,
    mut frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Polls host AI runtime for responses, status/tokens, and pending real-time ECS tool calls."""
    var bridge = frame.ai_bridge()
    if not bridge:
        return False
    ref br = bridge.value()
    if state.ai.config_dirty != 0:
        ai_push_config(state, frame)

    if state.layout_dirty != 0 or (frame.time_seconds - state.ai.last_ctx_publish_s) > 0.75:
        var scene = LabelText[4096]()
        scene.length = ai_serialize_scene_json(state, frame, scene.buffer(), 4095)
        _ = br.publish_scene_ctx(br.ctx, scene.ptr(), UInt32(scene.length), 0)
        state.ai.last_ctx_publish_s = frame.time_seconds

    var st = AiStatus.empty()
    var reply = LabelText[2048]()
    var active = br.poll_reply(Span(reply.bytes)[:2047], st)
    if st.state != state.ai.last_status.state or st.queued_count != state.ai.last_status.queued_count:
        state.layout_dirty = 1
    state.ai.last_status = st
    if st.response_seq != state.ai.last_response_seq:
        state.ai.last_response_seq = st.response_seq
        ai_chat_append_bytes(state, AI_ROLE_ASSISTANT, reply.ptr(), min(Int(st.text_len), 2047))
        state.layout_dirty = 1

    # Aligned 4096B tool request/response buffers (zero truncation vs pal_ai.c AI_TOOL_JSON_MAX)
    var rid: UInt32 = 0
    var request = LabelText[4096]()
    var serviced = False
    if br.next_tool_request(Span(request.bytes)[:4095], rid):
        while request.length < 4095 and request.bytes[request.length] != 0:
            request.length += 1
        var result = LabelText[4096]()
        var ok_code = ai_execute_tool_json(
            state, frame, request.ptr(), request.length, result.buffer(), 4095, alloc_fn, free_fn,
        )
        _ = br.submit_tool_result(br.ctx, rid, ok_code, result.ptr())
        serviced = True
        state.layout_dirty = 1
    return active != 0 or serviced or st.state == AI_STATE_THINKING or st.state == AI_STATE_STREAMING or st.state == AI_STATE_TOOL_WAIT or st.queued_count > 0
