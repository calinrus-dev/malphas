"""Bounded live scene pages shared by the prompt context and inspect_scene, and the components of one entity."""

from abi.host import FrameState
from ecs.archetype import entity_index, make_entity_id
from ecs.planar_meta import schema_hash_of
from ecs.registry import DTYPE_BOOL, DTYPE_F32, MAX_COMPONENTS
from ecs.slab import COMP_DISABLED, COMP_PREFAB
from ecs.world import ecs_get_comp_name, ecs_get_component_field_range, ecs_get_telemetry
from scene.scene_components import rhi_lookup_scene_comp_ids
from scene.scene_refs import MAX_SCENE_ROLE_SLOTS, MeshAssetRef, ecs_get_mesh_asset, ecs_role_bindings
from scene.scene_state import scene_state_get
from sim_runtime import sim_joint_travel
from workbench.hierarchy import editor_entity_icon_and_name
from workbench.hierarchy_move import tree_parent
from workbench.inspector_values import holds_component, inspector_read_field_f32, is_whole, project_component, whole_value
from workbench.joints import JOINT_TARGET
from workbench.state import EDITOR_MODE_EDIT, EditorWorldState, VIEW_MODE_2D, VIEW_MODE_3D
from workbench.state_fmt import LabelText, fmt_f32, fmt_json_text, fmt_str, fmt_u64

comptime SCENE_PAGE_SIZE: UInt32 = 24


def _error(buf: Pointer[UInt8, MutUntrackedOrigin], cap: Int, message: StaticString) -> Int:
    var n = 0
    if len(message.as_bytes()) < cap:
        fmt_str(buf, n, cap, message)
    elif cap > 12:
        fmt_str(buf, n, cap, '{"ok":false}')
    if cap > 0:
        buf[unsafe_offset=n] = 0
    return 0


def _number(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, value: Float32, decimals: Int = 2):
    # A nonfinite transform from a live simulation must not invalidate the page.
    if abs(value) <= Float32(3.4028234663852886e38):
        fmt_f32(buf, pos, cap, value, decimals)
    else:
        fmt_str(buf, pos, cap, "null")


def role_name(state: EditorWorldState, role: UInt64, buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int):
    """Append the name of a role. It stays empty if this session has not seen it, because a scene stores hashes."""
    var known = state.role_names.find(role)
    if known >= 0:
        var name = state.role_names.text(known)
        fmt_json_text(buf, pos, cap, name.unsafe_ptr().as_imm(), len(name))


def ai_serialize_scene_json(
    state: EditorWorldState, frame: FrameState,
    out_buf: Pointer[UInt8, MutUntrackedOrigin], capacity: Int,
    after: UInt32 = 0, limit: UInt32 = SCENE_PAGE_SIZE,
) -> Int:
    """Emit complete rows in entity index order. Return zero on error."""
    # pal_ai.c dispatches IPC into char res[AI_TOOL_JSON_MAX - 2], including the NUL.
    var cap = min(capacity, 4094)
    if limit == 0 or limit > SCENE_PAGE_SIZE:
        return _error(out_buf, cap, '{"ok":false,"error":"invalid_page"}')
    var pos = 0
    fmt_str(out_buf, pos, cap, "{\"ok\":true,\"view_mode\":\"")
    fmt_str(out_buf, pos, cap, "3d" if state.view_mode == VIEW_MODE_3D else ("2d" if state.view_mode == VIEW_MODE_2D else "ui"))
    fmt_str(out_buf, pos, cap, "\",\"theme\":\"")
    fmt_str(out_buf, pos, cap, "light" if state.ui_ctx.theme.is_light else "dark")
    fmt_str(out_buf, pos, cap, "\",\"writes_locked\":")
    fmt_u64(out_buf, pos, cap, UInt64(1 if state.ai.writes_locked != 0 else 0))
    fmt_str(out_buf, pos, cap, ",\"sirius_gi\":")
    fmt_u64(out_buf, pos, cap, UInt64(1 if frame.sirius_guiding_enabled != 0 else 0))
    fmt_str(out_buf, pos, cap, ",\"selected\":")
    fmt_u64(out_buf, pos, cap, UInt64(entity_index(state.selected_entity_id)))
    fmt_str(out_buf, pos, cap, ",\"alive\":")
    fmt_u64(out_buf, pos, cap, UInt64(state.ecs.entity_count()))
    var cam_st = scene_state_get(state.ecs)
    fmt_str(out_buf, pos, cap, ",\"cam\":[")
    _number(out_buf, pos, cap, cam_st.cam_yaw); fmt_str(out_buf, pos, cap, ",")
    _number(out_buf, pos, cap, cam_st.cam_pitch); fmt_str(out_buf, pos, cap, ",")
    _number(out_buf, pos, cap, cam_st.cam_dist)
    fmt_str(out_buf, pos, cap, "],\"mesh_kinds\":[")
    var first_kind = True
    for i in range(1, 7):
        if not state.meshes.available(UInt32(i)):
            continue
        if not first_kind: fmt_str(out_buf, pos, cap, ",")
        fmt_str(out_buf, pos, cap, "\"")
        fmt_str(out_buf, pos, cap, state.meshes.tool_kind(UInt32(i)))
        fmt_str(out_buf, pos, cap, "\"")
        first_kind = False
    fmt_str(out_buf, pos, cap, "],\"entities\":[")
    var cids = rhi_lookup_scene_comp_ids(state.ecs)
    var host = frame.render_table()
    ref raw = state.ecs.raw()
    var ents = raw.entities()
    var archs = raw.archetypes()
    var lim = min(Int(raw.next_entity_index), Int(raw.max_entities))
    var emitted = 0
    var last = 0
    var more = False
    for idx in range(Int(after) + 1, lim):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive():
            continue
        var arch = archs[unsafe_offset=Int(rec.archetype_idx)]
        if (arch.comp_mask & COMP_PREFAB) != 0:
            continue
        # Look past dead and prefab slots before promising another page.
        if emitted == Int(limit):
            more = True
            break
        var start = pos
        var eid = make_entity_id(UInt32(idx), raw.generation_of(idx))
        var tel = ecs_get_telemetry(raw, eid)
        if emitted > 0:
            fmt_str(out_buf, pos, cap, ",")
        fmt_str(out_buf, pos, cap, "{\"id\":"); fmt_u64(out_buf, pos, cap, UInt64(idx))
        fmt_str(out_buf, pos, cap, ',"parent_id":')
        fmt_u64(out_buf, pos, cap, UInt64(entity_index(tree_parent(state.ecs, eid))))
        fmt_str(out_buf, pos, cap, ',"name":"')
        var name = editor_entity_icon_and_name(state.ecs, cids, eid, tel.prefab_id, state.meshes, host)[1].as_bytes()
        fmt_json_text(out_buf, pos, cap, name.unsafe_ptr(), len(name))
        fmt_str(out_buf, pos, cap, "\",\"pos\":[")
        _number(out_buf, pos, cap, tel.local_x); fmt_str(out_buf, pos, cap, ",")
        _number(out_buf, pos, cap, tel.local_y); fmt_str(out_buf, pos, cap, ",")
        _number(out_buf, pos, cap, tel.local_z)
        fmt_str(out_buf, pos, cap, "],\"hidden\":")
        fmt_u64(out_buf, pos, cap, UInt64(1 if (arch.comp_mask & COMP_DISABLED) != 0 else 0))
        fmt_str(out_buf, pos, cap, ",\"editor_id\":")
        fmt_u64(out_buf, pos, cap, state.editor_ids.get(state.ecs, eid))
        fmt_str(out_buf, pos, cap, "}")
        # Roll back the comma too. A short page must always advance the cursor.
        if pos + len(StaticString('],"next_after":4294967295}').as_bytes()) >= cap:
            pos = start
            more = True
            break
        last = idx
        emitted += 1
    fmt_str(out_buf, pos, cap, '],"next_after":')
    if more:
        fmt_u64(out_buf, pos, cap, UInt64(last))
    else:
        fmt_str(out_buf, pos, cap, "null")
    fmt_str(out_buf, pos, cap, "}")
    if pos >= cap or (more and emitted == 0):
        return _error(out_buf, cap, '{"ok":false,"error":"page_too_small"}')
    out_buf[unsafe_offset=pos] = 0
    return pos


def ai_serialize_entity_json(
    state: EditorWorldState, eid: UInt64, only: Int, out_buf: Pointer[UInt8, MutUntrackedOrigin], capacity: Int,
):
    """Emit the roles of a live entity and its components, or `only` one. The names are those that `set_field` takes."""
    comptime END = StaticString('],"truncated":true}')
    var cap = min(capacity, 4094)
    var pos = 0
    fmt_str(out_buf, pos, cap, '{"ok":true,"tool":"inspect_entity","entity_id":')
    fmt_u64(out_buf, pos, cap, UInt64(entity_index(eid)))
    fmt_str(out_buf, pos, cap, ',"roles":[')
    var bindings = ecs_role_bindings(state.ecs)
    var first = True
    for slot in range(MAX_SCENE_ROLE_SLOTS):
        if bindings.get_role(slot) == 0 or bindings.get_target(slot) != eid:
            continue
        fmt_str(out_buf, pos, cap, '"' if first else ',"')
        first = False
        role_name(state, bindings.get_role(slot), out_buf, pos, cap)
        fmt_str(out_buf, pos, cap, '"')
    fmt_str(out_buf, pos, cap, '],"components":[')
    ref raw = state.ecs.raw()
    var ids = rhi_lookup_scene_comp_ids(state.ecs)
    var truncated = False
    first = True
    for cid in range(min(Int(raw.comp_count), MAX_COMPONENTS)):
        var start = 0
        var count = 0
        if (only >= 0 and cid != only) or not holds_component(state.ecs, eid, cid):
            continue
        if not ecs_get_component_field_range(raw, cid, start, count) and not project_component(state.ecs, ids, cid):
            continue
        var before = pos
        var name = LabelText[32]()
        name.length = ecs_get_comp_name(raw, cid, name.buffer(), 31)
        fmt_str(out_buf, pos, cap, '{"component":"' if first else ',{"component":"')
        fmt_json_text(out_buf, pos, cap, name.ptr(), name.length)
        fmt_str(out_buf, pos, cap, '","comp_id":')
        fmt_u64(out_buf, pos, cap, UInt64(cid))
        fmt_str(out_buf, pos, cap, ',"fields":{')
        var comma = False
        for i in range(count):
            var fd = raw.field_descs()[unsafe_offset=start + i]
            var target = cid == ids.joint_cid and i == JOINT_TARGET
            if not target and fd.dtype_code != DTYPE_F32 and not is_whole(fd):
                continue
            fmt_str(out_buf, pos, cap, ',"' if comma else '"')
            comma = True
            for k in range(Int(fd.name_len)):
                if pos < cap:
                    out_buf[unsafe_offset=pos] = fd.name_byte(k)
                    pos += 1
            fmt_str(out_buf, pos, cap, '":')
            if target or fd.dtype_code == DTYPE_F32:
                var value: Float32 = 0
                _ = inspector_read_field_f32(state.ecs, eid, cid, i, value)
                _number(out_buf, pos, cap, value, 0 if target else 4)
                continue
            var whole = whole_value(state.ecs, eid, cid, fd)
            if fd.dtype_code == DTYPE_BOOL:
                fmt_str(out_buf, pos, cap, "true" if whole != 0 else "false")
                continue
            if whole < 0:
                fmt_str(out_buf, pos, cap, "-")
            fmt_u64(out_buf, pos, cap, UInt64(abs(whole)))
        fmt_str(out_buf, pos, cap, "}")
        if raw.comp_descs()[unsafe_offset=cid].name_hash == schema_hash_of[MeshAssetRef]():
            var asset = ecs_get_mesh_asset(state.ecs, eid).value()
            fmt_str(out_buf, pos, cap, ',"file":"')
            fmt_json_text(out_buf, pos, cap, asset.file().unsafe_ptr().as_imm(), len(asset.file()))
            fmt_str(out_buf, pos, cap, '"')
        if cid == ids.joint_cid and state.mode != EDITOR_MODE_EDIT:
            fmt_str(out_buf, pos, cap, ',"travel":')
            _number(out_buf, pos, cap, sim_joint_travel(state.ecs, eid), 4)
        fmt_str(out_buf, pos, cap, "}")
        # Roll back a component that leaves no room for the end. `component` reads it alone.
        if pos + len(END.as_bytes()) >= cap:
            pos = before
            truncated = True
            break
        first = False
    fmt_str(out_buf, pos, cap, END if truncated else StaticString("]}"))
    out_buf[unsafe_offset=pos] = 0
