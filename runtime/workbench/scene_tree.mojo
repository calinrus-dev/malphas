from std.utils import StaticTuple
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.slab import (
    COL_DATA_0,
    COL_LOCAL_X,
    COL_LOCAL_Y,
    COL_LOCAL_Z,
    COL_PACKED_META,
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COL_VEL_X,
    COL_VEL_Y,
    COL_VEL_Z,
    COL_YAW,
    COMP_DATA,
    COMP_DISABLED,
    COMP_PREFAB,
    COMP_RENDER,
    COMP_VELOCITY,
    slab_col_f32,
    slab_col_u32,
    slab_has_col,
    slab_header,
    unpack_material_id,
    unpack_mesh_asset_id,
)
from ecs.world import (
    EcsWorld,
    PREFAB_AMBER,
    PREFAB_CHROME_ORB,
    PREFAB_COLUMN,
    PREFAB_EMERALD,
    PREFAB_GOLD_ORB,
    PREFAB_LIGHT_CANOPY,
    PREFAB_MONOLITH,
    PREFAB_PEDESTAL,
    PREFAB_WALL_BACK,
    PREFAB_WALL_CRIMSON,
    PREFAB_WALL_TEAL,
    ecs_despawn_recursive,
    ecs_get_telemetry,
    ecs_is_alive,
    ecs_query_relation_sources,
    ecs_query_relation_targets,
    ecs_spawn_archetype,
    ecs_spawn_from_prefab,
    ecs_spawn_next_workbench_entity,
    ecs_transition_component,
)
from ui.ui import (
    ICON_CAMERA,
    ICON_CHILD,
    ICON_CUBE,
    ICON_DUP,
    ICON_EYE,
    ICON_EYE_OFF,
    ICON_GRID,
    ICON_LIGHT,
    ICON_PANEL_LEFT,
    ICON_PLUS,
    ICON_SIRIUS,
    ICON_SPHERE,
    ICON_TRASH,
    UI_BTN_LEFT,
    UI_CURSOR_POINTER,
    UiRect,
    ui_context_menu_item,
    ui_hit_test,
    ui_icon_button,
    ui_id,
    ui_id_u64,
    ui_label,
    ui_next_rect,
    ui_overlay_begin,
    ui_overlay_end,
    ui_panel,
    ui_scroll_begin,
    ui_scroll_end,
    ui_text_input,
    ui_tree_row,
    ui_measure_bytes_ctx,
)
from scene.scene_components import (
    PRIM_CAMERA,
    PRIM_CAPSULE,
    PRIM_CUBE,
    PRIM_CYLINDER,
    PRIM_DIR_LIGHT,
    PRIM_EMPTY_GROUP,
    PRIM_PLANE,
    PRIM_POINT_LIGHT,
    PRIM_SPHERE,
    PRIM_SPOT_LIGHT,
    PRIM_TORUS,
    SceneCompIds,
    rhi_lookup_scene_comp_ids,
)
from workbench.property_names import draw_tree_name
from workbench.commands import (
    CMD_DELETE,
    CMD_DUPLICATE,
    CMD_FOCUS_SELECTED,
    CMD_SET_SELECTION,
    CMD_SET_VISIBILITY,
    CMD_SPAWN,
    CMD_SPAWN_CHILD,
    CMD_SPAWN_PRIMITIVE,
    CMD_SRC_HUMAN,
    EditorCommand,
    editor_dispatch_command,
)
from workbench.state import (
    EDITOR_MODE_EDIT,
    EXPANDED_WORDS,
    LOG_ERR,
    TREE_FILTER_ALL,
    TREE_FILTER_CAM,
    TREE_FILTER_DYN,
    TREE_FILTER_LIGHT,
    TREE_FILTER_MESH,
    EditorWorldState,
    ascii_contains_ci,
    editor_is_expanded,
    editor_set_expanded,
    editor_set_status,
    editor_toggle_expanded,
    fmt_str,
    fmt_u64,
    prefab_display_name,
    ui_label_bytes,
)
from workbench.undo import undo_push

comptime MAX_TREE_ROWS: Int = 512
comptime MAX_CHILDREN_PER_NODE: Int = 128


@fieldwise_init
struct TreeRow(TrivialRegisterPassable):
    """One pre-order DFS row in the Scene Tree over RelationStore REL_CHILDOF edges."""
    var entity_id: UInt64
    var depth: UInt16
    var has_children: UInt8
    var expanded: UInt8

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(INVALID_ENTITY, 0, 0, 0)


def _sort_eids_by_index(buf: Pointer[UInt64, MutUntrackedOrigin], n: Int):
    for i in range(1, n):
        var key = buf[unsafe_offset=i]
        var k_idx = entity_index(key)
        var j = i - 1
        while j >= 0 and entity_index(buf[unsafe_offset=j]) > k_idx:
            buf[unsafe_offset=j + 1] = buf[unsafe_offset=j]
            j -= 1
        buf[unsafe_offset=j + 1] = key


def _is_expanded_bits(collapsed_bits: StaticTuple[UInt64, EXPANDED_WORDS], entity_id: UInt64) -> Bool:
    var idx = Int(entity_index(entity_id))
    var word = idx >> 6
    if word < 0 or word >= EXPANDED_WORDS:
        return True
    return ((collapsed_bits[word] >> UInt64(idx & 63)) & 1) == 0


def _entity_matches_filter(
    world: EcsWorld,
    eid: UInt64,
    needle_ptr: Pointer[UInt8, ImmutAnyOrigin],
    needle_len: Int,
) -> Bool:
    if needle_len <= 0:
        return True
    var tel = ecs_get_telemetry(world, eid)
    var buf = Array[UInt8, 48](fill=0)
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var n = 0
    fmt_str(p, n, 48, "#")
    fmt_u64(p, n, 48, UInt64(entity_index(eid)))
    fmt_str(p, n, 48, " ")
    var pname = prefab_display_name(tel.prefab_id)
    fmt_str(p, n, 48, pname)
    var im_p = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p))
    var matched = ascii_contains_ci(im_p, n, needle_ptr, needle_len)
    _ = buf.unsafe_ptr()
    return matched


def build_scene_tree_dfs(
    world: EcsWorld,
    collapsed_bits: StaticTuple[UInt64, EXPANDED_WORDS],
    search_ptr: Pointer[UInt8, ImmutAnyOrigin],
    search_len: Int,
    out_rows: Pointer[TreeRow, MutUntrackedOrigin],
    max_rows: Int,
) -> Int:
    """
    Deterministic iterative DFS pre-order traversal over RelationStore REL_CHILDOF edges.
    Roots are alive non-prefab entities with no alive REL_CHILDOF target.
    Children of each node are sorted by entity_index ascending for flicker-free ordering.
    """
    var cap = min(max_rows, MAX_TREE_ROWS)
    if cap <= 0 or world.entities_ptr == 0:
        return 0

    var stack_eid_arr = Array[UInt64, MAX_TREE_ROWS](fill=INVALID_ENTITY)
    var stack_dep_arr = Array[UInt16, MAX_TREE_ROWS](fill=0)
    var roots_arr = Array[UInt64, MAX_TREE_ROWS](fill=INVALID_ENTITY)
    var stack_eid = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(stack_eid_arr.unsafe_ptr()))
    var stack_dep = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(stack_dep_arr.unsafe_ptr()))
    var roots = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(roots_arr.unsafe_ptr()))
    var n_roots = 0

    var rel_childof = world.childof_rel_id
    var ents = world.entities()
    var archs = world.archetypes()
    var lim = min(Int(world.next_entity_index), Int(world.max_entities))
    var par_arr = Array[UInt64, 4](fill=INVALID_ENTITY)
    var par_ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(par_arr.unsafe_ptr()))

    for idx in range(1, lim):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive():
            continue
        var arch = archs[unsafe_offset=Int(rec.archetype_idx)]
        if (arch.comp_mask & COMP_PREFAB) != 0:
            continue
        var eid = make_entity_id(UInt32(idx), rec.generation)
        var has_alive_parent = False
        if rel_childof != 0:
            var np = ecs_query_relation_targets(world, eid, rel_childof, par_ptr, 4)
            for k in range(np):
                if ecs_is_alive(world, par_ptr[unsafe_offset=k]):
                    has_alive_parent = True
                    break
        if not has_alive_parent and n_roots < MAX_TREE_ROWS:
            roots[unsafe_offset=n_roots] = eid
            n_roots += 1

    # Push roots in reverse order onto DFS stack so ascending order pops first
    var sp = 0
    for i in range(n_roots - 1, -1, -1):
        if sp < MAX_TREE_ROWS:
            stack_eid[unsafe_offset=sp] = roots[unsafe_offset=i]
            stack_dep[unsafe_offset=sp] = 0
            sp += 1

    var kids_arr = Array[UInt64, MAX_CHILDREN_PER_NODE](fill=INVALID_ENTITY)
    var kids_ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(kids_arr.unsafe_ptr()))
    var out_n = 0
    var filtering = search_len > 0

    while sp > 0 and out_n < cap:
        sp -= 1
        var cur = stack_eid[unsafe_offset=sp]
        var dep = stack_dep[unsafe_offset=sp]
        if not ecs_is_alive(world, cur):
            continue

        var n_raw = ecs_query_relation_sources(world, rel_childof, cur, kids_ptr, MAX_CHILDREN_PER_NODE) if rel_childof != 0 else 0
        var n_kids = 0
        for k in range(n_raw):
            var kid = kids_ptr[unsafe_offset=k]
            if ecs_is_alive(world, kid):
                kids_ptr[unsafe_offset=n_kids] = kid
                n_kids += 1
        if n_kids > 1:
            _sort_eids_by_index(kids_ptr, n_kids)

        var exp = _is_expanded_bits(collapsed_bits, cur)
        if (not filtering) or _entity_matches_filter(world, cur, search_ptr, search_len):
            out_rows[unsafe_offset=out_n] = TreeRow(
                cur, dep, UInt8(1 if n_kids > 0 else 0), UInt8(1 if exp else 0)
            )
            out_n += 1

        if n_kids > 0 and (exp or filtering):
            for k in range(n_kids - 1, -1, -1):
                if sp < MAX_TREE_ROWS:
                    stack_eid[unsafe_offset=sp] = kids_ptr[unsafe_offset=k]
                    stack_dep[unsafe_offset=sp] = dep + 1
                    sp += 1

    _ = stack_eid_arr.unsafe_ptr()
    _ = stack_dep_arr.unsafe_ptr()
    _ = roots_arr.unsafe_ptr()
    _ = par_arr.unsafe_ptr()
    _ = kids_arr.unsafe_ptr()
    return out_n


def scene_spawn_entity(
    mut state: EditorWorldState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> UInt64:
    var spawned = ecs_spawn_next_workbench_entity(state.ecs, alloc_fn, free_fn)
    if spawned != INVALID_ENTITY:
        state.selected_entity_id = spawned
        state.layout_dirty = 1
        if state.mode == EDITOR_MODE_EDIT:
            _ = undo_push(state.undo, state.ecs, spawned, alloc_fn, free_fn, 0)
        editor_set_status(state, "Spawned entity")
    return spawned


def scene_spawn_child_of_selected(
    mut state: EditorWorldState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> UInt64:
    var parent = state.selected_entity_id if ecs_is_alive(state.ecs, state.selected_entity_id) else state.ecs.root_entity_id
    var pf_id = UInt32((Int(state.ecs.spawn_cursor) % 3) + 1)
    state.ecs.spawn_cursor += 1
    var child = ecs_spawn_from_prefab(state.ecs, alloc_fn, free_fn, pf_id, parent, 0.85, 0.45, 0.0, 0.35)
    if child != INVALID_ENTITY:
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(child))]
        var r = Int(rec.row_in_slab)
        slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = 0.55
        slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = 0.55
        slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = 0.55
        editor_set_expanded(state, parent, True)
        state.selected_entity_id = child
        state.layout_dirty = 1
        if state.mode == EDITOR_MODE_EDIT:
            _ = undo_push(state.undo, state.ecs, child, alloc_fn, free_fn, 0)
        editor_set_status(state, "Spawned child entity")
    return child


def scene_duplicate_selected(
    mut state: EditorWorldState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> UInt64:
    var src = state.selected_entity_id
    if not ecs_is_alive(state.ecs, src):
        return INVALID_ENTITY
    var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(src))]
    var arch = state.ecs.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
    var hdr = slab_header(rec.slab_ptr)[]
    var r = Int(rec.row_in_slab)

    var par_arr = Array[UInt64, 2](fill=INVALID_ENTITY)
    var par_ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(par_arr.unsafe_ptr()))
    var parent = INVALID_ENTITY
    if state.ecs.childof_rel_id != 0:
        if ecs_query_relation_targets(state.ecs, src, state.ecs.childof_rel_id, par_ptr, 2) > 0:
            if ecs_is_alive(state.ecs, par_ptr[unsafe_offset=0]):
                parent = par_ptr[unsafe_offset=0]
    _ = par_arr.unsafe_ptr()

    var lx = slab_col_f32(rec.slab_ptr, COL_LOCAL_X)[unsafe_offset=r] if slab_has_col(hdr, COL_LOCAL_X) else Float32(0.0)
    var ly = slab_col_f32(rec.slab_ptr, COL_LOCAL_Y)[unsafe_offset=r] if slab_has_col(hdr, COL_LOCAL_Y) else Float32(0.0)
    var lz = slab_col_f32(rec.slab_ptr, COL_LOCAL_Z)[unsafe_offset=r] if slab_has_col(hdr, COL_LOCAL_Z) else Float32(0.0)
    var vx = slab_col_f32(rec.slab_ptr, COL_VEL_X)[unsafe_offset=r] if (hdr.comp_mask & COMP_VELOCITY) != 0 else Float32(0.0)
    var vy = slab_col_f32(rec.slab_ptr, COL_VEL_Y)[unsafe_offset=r] if (hdr.comp_mask & COMP_VELOCITY) != 0 else Float32(0.0)
    var vz = slab_col_f32(rec.slab_ptr, COL_VEL_Z)[unsafe_offset=r] if (hdr.comp_mask & COMP_VELOCITY) != 0 else Float32(0.0)
    var sx = slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] if (hdr.comp_mask & COMP_RENDER) != 0 else Float32(1.0)
    var sy = slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] if (hdr.comp_mask & COMP_RENDER) != 0 else Float32(1.0)
    var sz = slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] if (hdr.comp_mask & COMP_RENDER) != 0 else Float32(1.0)
    var yaw = slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=r] if (hdr.comp_mask & COMP_RENDER) != 0 else Float32(0.0)
    var meta_raw = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=r] if (hdr.comp_mask & COMP_RENDER) != 0 else UInt32(1)
    var mat = unpack_material_id(meta_raw)
    var mesh_id = unpack_mesh_asset_id(meta_raw)
    var d0 = slab_col_f32(rec.slab_ptr, COL_DATA_0)[unsafe_offset=r] if (hdr.comp_mask & COMP_DATA) != 0 else Float32(0.0)

    var clone = ecs_spawn_archetype(
        state.ecs, alloc_fn, free_fn,
        arch.comp_mask, arch.prefab_pair, parent,
        lx + Float32(0.65), ly, lz, vx, vy, vz, sx, sy, sz, yaw, mat, d0, mesh_id,
    )
    if clone != INVALID_ENTITY:
        state.selected_entity_id = clone
        state.layout_dirty = 1
        if state.mode == EDITOR_MODE_EDIT:
            _ = undo_push(state.undo, state.ecs, clone, alloc_fn, free_fn, 0)
        editor_set_status(state, "Duplicated entity")
    return clone


def scene_delete_selected(
    mut state: EditorWorldState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Bool:
    var eid = state.selected_entity_id
    if not ecs_is_alive(state.ecs, eid) or eid == state.ecs.root_entity_id:
        return False
    var removed = ecs_despawn_recursive(state.ecs, eid)
    if removed == 0:
        return False
    state.selected_entity_id = state.ecs.root_entity_id
    state.layout_dirty = 1
    if state.mode == EDITOR_MODE_EDIT:
        _ = undo_push(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn, 0)
    editor_set_status(state, "Deleted entity subtree")
    return True


def scene_is_hidden(state: EditorWorldState, eid: UInt64) -> Bool:
    if not ecs_is_alive(state.ecs, eid):
        return False
    var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
    return (state.ecs.archetypes()[unsafe_offset=Int(rec.archetype_idx)].comp_mask & COMP_DISABLED) != 0


def scene_toggle_visibility(
    mut state: EditorWorldState, eid: UInt64, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Bool:
    """Toggles the COMP_DISABLED tag (queries and the GPU packer skip disabled archetypes)."""
    if not ecs_is_alive(state.ecs, eid):
        return False
    var hidden = scene_is_hidden(state, eid)
    if not ecs_transition_component(state.ecs, alloc_fn, free_fn, eid, COMP_DISABLED, UInt32(1) if hidden else UInt32(0)):
        editor_set_status(state, "Visibility toggle failed", LOG_ERR)
        return False
    state.layout_dirty = 1
    if state.mode == EDITOR_MODE_EDIT:
        _ = undo_push(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn, 0)
    editor_set_status(state, "Entity shown" if hidden else "Entity hidden")
    return True


def _prefab_icon(prefab_id: UInt32) -> UInt32:
    if prefab_id == PREFAB_AMBER or prefab_id == PREFAB_EMERALD:
        return ICON_SPHERE
    if prefab_id == PREFAB_LIGHT_CANOPY:
        return ICON_LIGHT
    if prefab_id == PREFAB_PEDESTAL or prefab_id == PREFAB_CHROME_ORB or prefab_id == PREFAB_GOLD_ORB:
        return ICON_GRID
    return ICON_CUBE


def _entity_matches_comp_chip(world: EcsWorld, cids: SceneCompIds, eid: UInt64, chip: UInt32) -> Bool:
    if chip == TREE_FILTER_ALL:
        return True
    if not ecs_is_alive(world, eid):
        return False
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var arch = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
    var m256 = arch.mask256()
    if chip == TREE_FILTER_MESH:
        return (arch.comp_mask & COMP_RENDER) != 0
    if chip == TREE_FILTER_LIGHT:
        return cids.light_cid >= 0 and m256.has(cids.light_cid)
    if chip == TREE_FILTER_CAM:
        return cids.camera_cid >= 0 and m256.has(cids.camera_cid)
    if chip == TREE_FILTER_DYN:
        return (arch.comp_mask & COMP_VELOCITY) != 0
    return True


def editor_entity_icon_and_name(world: EcsWorld, cids: SceneCompIds, eid: UInt64, prefab_id: UInt32) -> Tuple[UInt32, StaticString]:
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var arch = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
    var m256 = arch.mask256()
    var has_light = cids.light_cid >= 0 and m256.has(cids.light_cid)
    var has_cam = cids.camera_cid >= 0 and m256.has(cids.camera_cid)
    var has_env = cids.env_cid >= 0 and m256.has(cids.env_cid)
    if prefab_id != 0:
        var ico = ICON_LIGHT if has_light else (ICON_CAMERA if has_cam else _prefab_icon(prefab_id))
        return (ico, prefab_display_name(prefab_id))
    if has_light:
        return (ICON_LIGHT, StaticString("Light"))
    if has_cam:
        return (ICON_CAMERA, StaticString("Camera"))
    if has_env:
        return (ICON_SIRIUS, StaticString("Environment"))
    if (arch.comp_mask & COMP_RENDER) != 0:
        return (ICON_CUBE, StaticString("Primitive"))
    return (ICON_GRID, StaticString("Group"))


def _draw_filter_chip(
    mut state: EditorWorldState, id: UInt64, r: UiRect, label: String, active: Bool
) -> Bool:
    var th = state.ui_ctx.theme
    var hov = ui_hit_test(state.ui_ctx, r)
    var clicked = False
    if hov:
        state.ui_ctx.input.hot_id = id
        state.ui_ctx.input.hover_consumed = True
        state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
        if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
            clicked = True
    var bg = th.accent if active else (th.bg_hover if hov else th.bg_input)
    var fg = th.text_on_accent if active else (th.text_primary if hov else th.text_secondary)
    ui_panel(state.ui_ctx, r, bg, th.accent if active else th.border_subtle, th.radius_sm, 1)
    ui_label(state.ui_ctx, r, label, fg, th.font_sm, False, True)
    return clicked


def _draw_quick_create_popover(
    mut state: EditorWorldState,
    mut frame: FrameState,
    anchor_x: Float32,
    anchor_y: Float32,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    if state.create_menu_open == 0:
        return
    var th = state.ui_ctx.theme
    ui_overlay_begin(state.ui_ctx)
    var mw = th.scaled(196.0)
    var ih = th.scaled(24.0)
    var pad = th.pad_xs
    var mh = ih * 11.0 + pad * 2.0
    var mx = min(max(anchor_x, Float32(8.0)), max(state.ui_ctx.fb_width - mw - 8.0, Float32(8.0)))
    var my = min(max(anchor_y, Float32(8.0)), max(state.ui_ctx.fb_height - mh - 8.0, Float32(8.0)))
    var mr = UiRect(mx, my, mw, mh)
    ui_panel(state.ui_ctx, mr, th.bg_overlay, th.border, th.radius_md, th.border_px, th.shadow_px)
    var ix = mr.x + pad
    var iy = mr.y + pad
    var iw = mr.w - pad * 2.0

    def _emit_prim(mut s: EditorWorldState, mut f: FrameState, kind: UInt32, a: AllocPagesFn, fr: FreePagesFn):
        var c = EditorCommand.make(CMD_SPAWN_PRIMITIVE, CMD_SRC_HUMAN); c.arg0 = kind
        _ = editor_dispatch_command(s, f, c, a, fr)
        s.create_menu_open = 0

    if ui_context_menu_item(state.ui_ctx, ui_id("cr_cube"), UiRect(ix, iy, iw, ih), String("Cube"), String("Mesh"), ICON_CUBE):
        _emit_prim(state, frame, PRIM_CUBE, alloc_fn, free_fn)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("cr_sph"), UiRect(ix, iy, iw, ih), String("Sphere"), String("Mesh"), ICON_SPHERE):
        _emit_prim(state, frame, PRIM_SPHERE, alloc_fn, free_fn)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("cr_tor"), UiRect(ix, iy, iw, ih), String("Torus"), String("Mesh"), ICON_SPHERE):
        _emit_prim(state, frame, PRIM_TORUS, alloc_fn, free_fn)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("cr_cap"), UiRect(ix, iy, iw, ih), String("Capsule"), String("Mesh"), ICON_CUBE):
        _emit_prim(state, frame, PRIM_CAPSULE, alloc_fn, free_fn)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("cr_cyl"), UiRect(ix, iy, iw, ih), String("Cylinder"), String("Mesh"), ICON_CUBE):
        _emit_prim(state, frame, PRIM_CYLINDER, alloc_fn, free_fn)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("cr_pln"), UiRect(ix, iy, iw, ih), String("Plane"), String("Mesh"), ICON_GRID):
        _emit_prim(state, frame, PRIM_PLANE, alloc_fn, free_fn)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("cr_ptl"), UiRect(ix, iy, iw, ih), String("Point Light"), String("Light"), ICON_LIGHT):
        _emit_prim(state, frame, PRIM_POINT_LIGHT, alloc_fn, free_fn)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("cr_spl"), UiRect(ix, iy, iw, ih), String("Spot Light"), String("Light"), ICON_LIGHT):
        _emit_prim(state, frame, PRIM_SPOT_LIGHT, alloc_fn, free_fn)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("cr_drl"), UiRect(ix, iy, iw, ih), String("Directional Light"), String("Light"), ICON_LIGHT):
        _emit_prim(state, frame, PRIM_DIR_LIGHT, alloc_fn, free_fn)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("cr_cam"), UiRect(ix, iy, iw, ih), String("Camera"), String("Cam"), ICON_CAMERA):
        _emit_prim(state, frame, PRIM_CAMERA, alloc_fn, free_fn)
    iy += ih
    if ui_context_menu_item(state.ui_ctx, ui_id("cr_grp"), UiRect(ix, iy, iw, ih), String("Empty Group"), String("ECS"), ICON_GRID):
        _emit_prim(state, frame, PRIM_EMPTY_GROUP, alloc_fn, free_fn)

    if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and not mr.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y):
        state.create_menu_open = 0
        state.layout_dirty = 1
    ui_overlay_end(state.ui_ctx)


def draw_scene_tree_panel(
    mut state: EditorWorldState,
    mut frame: FrameState,
    rect: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Left docked panel: DFS Scene Tree emitting EditorCommands + right-click Z-overlay context menu."""
    # An open overlay owns the pointer before the underlying search, filters and rows.
    if state.create_menu_open != 0 or state.ctx_menu_open != 0:
        state.ui_ctx.input.hover_consumed = True
    if rect.w <= 1.0 or rect.h <= 1.0:
        state.ctx_menu_open = 0
        _draw_quick_create_popover(state, frame, state.ui_ctx.theme.pad_sm, state.ui_ctx.theme.topbar_height, alloc_fn, free_fn)
        return
    var th = state.ui_ctx.theme
    ui_panel(state.ui_ctx, rect, th.bg_panel, 0, 0, 0)
    var pad = th.pad_sm
    var gap = th.pad_xs
    var hdr_h = th.header_height + th.scaled(4.0)
    var row_h = th.row_height

    # Panel header: title + count, icon toolbar + collapse toggle on the right
    var hdr_r = UiRect(rect.x, rect.y, rect.w, hdr_h)
    var hbuf = Array[UInt8, 32](fill=0)
    var hp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(hbuf.unsafe_ptr()))
    var hn = 0
    fmt_str(hp, hn, 32, "Scene  ")
    fmt_u64(hp, hn, 32, UInt64(state.ecs.alive_entity_count))
    ui_label_bytes(
        state.ui_ctx, hdr_r.inset_xy(th.pad_md, 0.0),
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(hp)),
        hn, th.text_secondary, th.font_sm,
    )
    _ = hbuf.unsafe_ptr()
    var bsz = th.scaled(22.0)
    var bx = rect.x1() - th.pad_sm - bsz * 5.0 - gap * 4.0
    var by = rect.y + (hdr_h - bsz) * 0.5
    if ui_icon_button(state.ui_ctx, ui_id("tree_add_ent"), UiRect(bx, by, bsz, bsz), ICON_PLUS, state.create_menu_open != 0, 0, String("Create Primitive / Light / Camera")):
        state.create_menu_open = 0 if state.create_menu_open != 0 else 1
        state.app_menu_open = 0
        state.layout_dirty = 1
    bx += bsz + gap
    if ui_icon_button(state.ui_ctx, ui_id("tree_add_child"), UiRect(bx, by, bsz, bsz), ICON_CHILD, False, 0, String("Add child")):
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_SPAWN_CHILD, CMD_SRC_HUMAN), alloc_fn, free_fn)
    bx += bsz + gap
    if ui_icon_button(state.ui_ctx, ui_id("tree_dup"), UiRect(bx, by, bsz, bsz), ICON_DUP, False, 0, String("Duplicate  Ctrl+D")):
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_DUPLICATE, CMD_SRC_HUMAN), alloc_fn, free_fn)
    bx += bsz + gap
    if ui_icon_button(state.ui_ctx, ui_id("tree_del"), UiRect(bx, by, bsz, bsz), ICON_TRASH, False, 0, String("Delete  Del")):
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_DELETE, CMD_SRC_HUMAN), alloc_fn, free_fn)
    bx += bsz + gap
    if ui_icon_button(state.ui_ctx, ui_id("tree_hide"), UiRect(bx, by, bsz, bsz), ICON_PANEL_LEFT, False, 0, String("Hide Scene  Ctrl+1")):
        state.left_collapsed = 1
        state.layout_dirty = 1

    # Search filter input
    var body = UiRect(rect.x, rect.y + hdr_h, rect.w, max(rect.h - hdr_h, Float32(0.0)))
    var search_r = UiRect(body.x + pad, body.y, max(body.w - pad * 2.0, Float32(0.0)), th.scaled(26.0))
    var s_ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.tree_search_buf)))
    var s_res = ui_text_input(
        state.ui_ctx, ui_id("tree_search"), search_r, s_ptr, state.tree_search_len, 64, String("Search")
    )
    if s_res.changed or s_res.committed:
        state.layout_dirty = 1

    # Data-Oriented Archetype / Component Filter Chips (All | Mesh | Light | Cam | Dyn)
    var chip_y = search_r.y1() + gap
    var chip_h = th.scaled(21.0)
    var chip_gap = th.scaled(3.0)
    var cw = max((search_r.w - chip_gap * 4.0) * 0.20, Float32(28.0))
    var cx = search_r.x
    if _draw_filter_chip(state, ui_id("tf_all"), UiRect(cx, chip_y, cw, chip_h), String("All"), state.tree_filter_chip == TREE_FILTER_ALL):
        state.tree_filter_chip = TREE_FILTER_ALL; state.layout_dirty = 1
    cx += cw + chip_gap
    if _draw_filter_chip(state, ui_id("tf_mesh"), UiRect(cx, chip_y, cw, chip_h), String("Mesh"), state.tree_filter_chip == TREE_FILTER_MESH):
        state.tree_filter_chip = TREE_FILTER_MESH; state.layout_dirty = 1
    cx += cw + chip_gap
    if _draw_filter_chip(state, ui_id("tf_light"), UiRect(cx, chip_y, cw, chip_h), String("Light"), state.tree_filter_chip == TREE_FILTER_LIGHT):
        state.tree_filter_chip = TREE_FILTER_LIGHT; state.layout_dirty = 1
    cx += cw + chip_gap
    if _draw_filter_chip(state, ui_id("tf_cam"), UiRect(cx, chip_y, cw, chip_h), String("Cam"), state.tree_filter_chip == TREE_FILTER_CAM):
        state.tree_filter_chip = TREE_FILTER_CAM; state.layout_dirty = 1
    cx += cw + chip_gap
    if _draw_filter_chip(state, ui_id("tf_dyn"), UiRect(cx, chip_y, max(search_r.x1() - cx, cw), chip_h), String("Dyn"), state.tree_filter_chip == TREE_FILTER_DYN):
        state.tree_filter_chip = TREE_FILTER_DYN; state.layout_dirty = 1

    # Remaining height -> virtualized scroll list
    var list_y = chip_y + chip_h + gap
    var list_vp = UiRect(body.x + pad * 0.5, list_y, max(body.w - pad, Float32(0.0)), max(body.y1() - list_y - pad * 0.5, Float32(24.0)))

    # Build DFS pre-order tree rows + apply component-signature filter lens
    var cids = rhi_lookup_scene_comp_ids(state.ecs)
    var rows_arr = Array[TreeRow, MAX_TREE_ROWS](fill=TreeRow.empty())
    var rows_ptr = Pointer[TreeRow, MutUntrackedOrigin](unsafe_from_address=Int(rows_arr.unsafe_ptr()))
    var s_im = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=state.tree_search_buf)))
    var raw_rows = build_scene_tree_dfs(state.ecs, state.collapsed_bits, s_im, Int(state.tree_search_len), rows_ptr, MAX_TREE_ROWS)
    var total_rows = raw_rows
    if state.tree_filter_chip != TREE_FILTER_ALL:
        total_rows = 0
        for i in range(raw_rows):
            var r0 = rows_ptr[unsafe_offset=i]
            if _entity_matches_comp_chip(state.ecs, cids, r0.entity_id, state.tree_filter_chip):
                r0.depth = 0
                rows_ptr[unsafe_offset=total_rows] = r0
                total_rows += 1

    _ = ui_scroll_begin(state.ui_ctx, ui_id("tree_scroll"), list_vp, state.tree_scroll, Float32(2.0), Float32(2.0))
    var row_gap = Float32(2.0)
    var stride = row_h + row_gap
    var first_vis = max(Int(state.tree_scroll.scroll_y / max(stride, Float32(1.0))) - 1, 0)
    var vis_count = Int(list_vp.h / max(stride, Float32(1.0))) + 3
    var last_vis = min(first_vis + vis_count, total_rows)

    if first_vis > 0:
        _ = ui_next_rect(state.ui_ctx, 0.0, max(Float32(first_vis) * stride - row_gap, Float32(0.0)))

    var base_id = ui_id("tree_row")
    var clicked_eye = INVALID_ENTITY
    for i in range(first_vis, last_vis):
        var tr = rows_ptr[unsafe_offset=i]
        var tel = ecs_get_telemetry(state.ecs, tr.entity_id)
        var hidden = scene_is_hidden(state, tr.entity_id)
        var r_rect = ui_next_rect(state.ui_ctx, 0.0, row_h)
        var icon_name = editor_entity_icon_and_name(state.ecs, cids, tr.entity_id, tel.prefab_id)
        # Reserve the ID and eye even for deeply nested objects.
        var depth = min(Int(tr.depth), max(Int((r_rect.w - th.scaled(142.0)) / th.tree_indent), 0))
        var res = ui_tree_row(
            state.ui_ctx,
            ui_id_u64(base_id, tr.entity_id),
            r_rect,
            depth,
            tr.has_children != 0 and state.tree_filter_chip == TREE_FILTER_ALL,
            tr.expanded != 0,
            tr.entity_id == state.selected_entity_id,
            icon_name[0],
            "",
            "",
            ICON_EYE_OFF if hidden else ICON_EYE,
            hidden,
        )
        # Freestanding zero-alloc #id label, left of the visibility toggle
        var bbuf = Array[UInt8, 16](fill=0)
        var bp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(bbuf.unsafe_ptr()))
        var bn = 0
        fmt_str(bp, bn, 16, "#")
        fmt_u64(bp, bn, 16, UInt64(entity_index(tr.entity_id)))
        var im_bp = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(bp))
        var bw_px = ui_measure_bytes_ctx(state.ui_ctx, im_bp, bn, th.font_sm)
        var trail_w = r_rect.h - th.scaled(6.0) + th.pad_xs * 2.0
        var br = UiRect(r_rect.x1() - trail_w - bw_px - th.pad_xs, r_rect.y, bw_px, r_rect.h)
        var fg = th.text_muted if hidden else (th.text_primary if tr.entity_id == state.selected_entity_id else th.text_secondary)
        draw_tree_name(state.ui_ctx, r_rect, depth, br.x, icon_name[1], fg)
        ui_label_bytes(state.ui_ctx, br, im_bp, bn, th.text_muted, th.font_sm, True, False)
        _ = bbuf.unsafe_ptr()
        if res.trailing_clicked:
            clicked_eye = tr.entity_id
        elif res.toggled_expand:
            editor_toggle_expanded(state, tr.entity_id)
            state.layout_dirty = 1
        elif res.clicked:
            var sel_cmd = EditorCommand.make(CMD_SET_SELECTION, CMD_SRC_HUMAN)
            sel_cmd.entity_id = tr.entity_id
            _ = editor_dispatch_command(state, frame, sel_cmd, alloc_fn, free_fn)
        if res.right_clicked:
            var sel_cmd = EditorCommand.make(CMD_SET_SELECTION, CMD_SRC_HUMAN)
            sel_cmd.entity_id = tr.entity_id
            _ = editor_dispatch_command(state, frame, sel_cmd, alloc_fn, free_fn)
            state.ctx_menu_open = 1
            state.ctx_menu_eid = tr.entity_id
            state.ctx_menu_x = state.ui_ctx.input.mouse_x
            state.ctx_menu_y = state.ui_ctx.input.mouse_y
            state.layout_dirty = 1
        if res.double_clicked:
            var foc_cmd = EditorCommand.make(CMD_FOCUS_SELECTED, CMD_SRC_HUMAN)
            foc_cmd.entity_id = tr.entity_id
            _ = editor_dispatch_command(state, frame, foc_cmd, alloc_fn, free_fn)

    if last_vis < total_rows:
        _ = ui_next_rect(state.ui_ctx, 0.0, max(Float32(total_rows - last_vis) * stride - row_gap, Float32(0.0)))

    _ = rows_arr.unsafe_ptr()
    ui_scroll_end(state.ui_ctx, state.tree_scroll)
    if clicked_eye != INVALID_ENTITY:
        var vcmd = EditorCommand.make(CMD_SET_VISIBILITY, CMD_SRC_HUMAN)
        vcmd.entity_id = clicked_eye
        vcmd.arg0 = 2
        _ = editor_dispatch_command(state, frame, vcmd, alloc_fn, free_fn)

    # Right-click Z-overlay Context Menu (all actions emit EditorCommand!)
    if state.ctx_menu_open != 0:
        ui_overlay_begin(state.ui_ctx)
        var mw = th.scaled(168.0)
        var ih = th.scaled(24.0)
        var mh = ih * 5.0 + th.pad_xs * 2.0
        var mx = min(state.ctx_menu_x, max(state.ui_ctx.fb_width - mw - 6.0, 6.0))
        var my = min(state.ctx_menu_y, max(state.ui_ctx.fb_height - mh - 6.0, 6.0))
        var mr = UiRect(mx, my, mw, mh)
        ui_panel(state.ui_ctx, mr, th.bg_overlay, th.border, th.radius_md, th.border_px, th.shadow_px)
        var ce = state.ctx_menu_eid
        var iy = mr.y + th.pad_xs
        var iw = mr.w - th.pad_xs * 2.0
        if ui_context_menu_item(state.ui_ctx, ui_id("ctx_child"), UiRect(mr.x + th.pad_xs, iy, iw, ih), String("Add Child"), String(""), ICON_CHILD):
            var c = EditorCommand.make(CMD_SPAWN_CHILD, CMD_SRC_HUMAN); c.entity_id = ce
            _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn); state.ctx_menu_open = 0
        iy += ih
        if ui_context_menu_item(state.ui_ctx, ui_id("ctx_dup"), UiRect(mr.x + th.pad_xs, iy, iw, ih), String("Duplicate"), String("Ctrl+D"), ICON_DUP):
            var c = EditorCommand.make(CMD_DUPLICATE, CMD_SRC_HUMAN); c.entity_id = ce
            _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn); state.ctx_menu_open = 0
        iy += ih
        var chid = scene_is_hidden(state, ce)
        if ui_context_menu_item(state.ui_ctx, ui_id("ctx_vis"), UiRect(mr.x + th.pad_xs, iy, iw, ih), String("Show") if chid else String("Hide"), String(""), ICON_EYE if chid else ICON_EYE_OFF):
            var c = EditorCommand.make(CMD_SET_VISIBILITY, CMD_SRC_HUMAN); c.entity_id = ce; c.arg0 = 2
            _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn); state.ctx_menu_open = 0
        iy += ih
        if ui_context_menu_item(state.ui_ctx, ui_id("ctx_foc"), UiRect(mr.x + th.pad_xs, iy, iw, ih), String("Focus Camera"), String("F"), ICON_CAMERA):
            var c = EditorCommand.make(CMD_FOCUS_SELECTED, CMD_SRC_HUMAN); c.entity_id = ce
            _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn); state.ctx_menu_open = 0
        iy += ih
        if ui_context_menu_item(state.ui_ctx, ui_id("ctx_del"), UiRect(mr.x + th.pad_xs, iy, iw, ih), String("Delete"), String("Del"), ICON_TRASH, True):
            var c = EditorCommand.make(CMD_DELETE, CMD_SRC_HUMAN); c.entity_id = ce
            _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn); state.ctx_menu_open = 0
        if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and not mr.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y):
            state.ctx_menu_open = 0
            state.layout_dirty = 1
        ui_overlay_end(state.ui_ctx)

    _draw_quick_create_popover(state, frame, rect.x + th.pad_sm, rect.y + hdr_h + 2.0, alloc_fn, free_fn)
