"""Scene traversal, filtering and keyboard selection for the Workbench."""

from std.sys import size_of
from std.utils import StaticTuple
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id, pair_target_id
from ecs.slab import COMP_PREFAB, COMP_RENDER, COMP_VELOCITY
from ecs.world import (
    EcsWorld, PREFAB_AMBER, PREFAB_CHROME_ORB, PREFAB_EMERALD, PREFAB_GOLD_ORB,
    PREFAB_LIGHT_CANOPY, PREFAB_PEDESTAL, ecs_is_alive,
)
from scene.scene_components import SceneCompIds, rhi_lookup_scene_comp_ids
from ui.ui import (
    UI_MOD_CTRL, UI_MOD_SHIFT, UiRect, ui_button, ui_id,
    ICON_CAMERA, ICON_CUBE, ICON_GRID, ICON_LIGHT, ICON_SIRIUS, ICON_SPHERE,
    UI_KEY_DOWN, UI_KEY_END, UI_KEY_ENTER, UI_KEY_HOME, UI_KEY_LEFT, UI_KEY_RIGHT, UI_KEY_UP,
)
from workbench.commands import CMD_FOCUS_SELECTED, CMD_GROUP, CMD_UNGROUP, CMD_SET_SELECTION, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command
from workbench.hierarchy_move import tree_parent
from workbench.hierarchy_groups import can_group
from workbench.tree_selection import selection_count
from workbench.state import (
    EDITOR_MODE_EDIT, EXPANDED_WORDS, LOG_ERR, TREE_FILTER_ALL, TREE_FILTER_CAM, TREE_FILTER_DYN,
    TREE_FILTER_LIGHT, TREE_FILTER_MESH, EditorWorldState, ascii_contains_ci,
    editor_set_expanded, editor_set_status, ui_label_bytes, fmt_str, fmt_u64, prefab_display_name,
)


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
    if eid == world.root_entity_id:
        return (ICON_GRID, StaticString("Scene root"))
    return (ICON_GRID, StaticString("Group"))


def _is_expanded_bits(collapsed_bits: StaticTuple[UInt64, EXPANDED_WORDS], entity_id: UInt64) -> Bool:
    var idx = Int(entity_index(entity_id))
    var word = idx >> 6
    if word < 0 or word >= EXPANDED_WORDS:
        return True
    return ((collapsed_bits[word] >> UInt64(idx & 63)) & 1) == 0


def _entity_matches_filter(
    world: EcsWorld,
    cids: SceneCompIds,
    eid: UInt64,
    needle_ptr: Pointer[UInt8, ImmutAnyOrigin],
    needle_len: Int,
) -> Bool:
    if needle_len <= 0:
        return True
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var pair = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)].prefab_pair
    var buf = Array[UInt8, 48](fill=0)
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var n = 0
    fmt_str(p, n, 48, "#")
    fmt_u64(p, n, 48, UInt64(entity_index(eid)))
    fmt_str(p, n, 48, " ")
    var pname = editor_entity_icon_and_name(world, cids, eid, pair_target_id(pair))[1]
    fmt_str(p, n, 48, pname)
    var im_p = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p))
    var matched = ascii_contains_ci(im_p, n, needle_ptr, needle_len)
    _ = buf.unsafe_ptr()
    return matched


def reveal_tree_ancestors(mut state: EditorWorldState):
    var cur = state.selected_entity_id
    for _ in range(Int(state.ecs.alive_entity_count)):
        cur = tree_parent(state.ecs, cur)
        if cur == INVALID_ENTITY:
            break
        editor_set_expanded(state, cur, True)


def build_scene_tree_dfs(
    world: EcsWorld,
    collapsed_bits: StaticTuple[UInt64, EXPANDED_WORDS],
    search_ptr: Pointer[UInt8, ImmutAnyOrigin],
    search_len: Int,
    out_rows: Pointer[TreeRow, MutUntrackedOrigin],
    max_rows: Int,
    chip: UInt32 = TREE_FILTER_ALL,
) -> Int:
    """Emit ordered pre-order rows without fixed branch widths or a depth stack."""
    if max_rows <= 0 or world.entities_ptr == 0:
        return 0
    var ents = world.entities()
    var archs = world.archetypes()
    var lim = min(Int(world.next_entity_index), Int(world.max_entities))
    var cids = rhi_lookup_scene_comp_ids(world)
    var filtering = search_len > 0 or chip != TREE_FILTER_ALL
    var out_n = 0

    # Without a relation store all live non-prefabs are roots.
    if world.childof_rel_id == 0 or world.relations.worklist_ptr == 0:
        for i in range(1, lim):
            var rec = ents[unsafe_offset=i]
            if not rec.is_alive() or (archs[unsafe_offset=Int(rec.archetype_idx)].comp_mask & COMP_PREFAB) != 0:
                continue
            var eid = make_entity_id(UInt32(i), rec.generation)
            if _entity_matches_comp_chip(world, cids, eid, chip) and _entity_matches_filter(world, cids, eid, search_ptr, search_len):
                out_rows[unsafe_offset=out_n] = TreeRow(eid, 0, 0, 1)
                out_n += 1
                if out_n == max_rows:
                    break
        return out_n

    # Borrow the RelationStore traversal worklist (one UInt64 per entity)
    # only until this synchronous walk ends. No commands run during traversal.
    var scratch = Int(world.relations.worklist_ptr)
    var first = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=scratch)
    var sibling = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=scratch + lim * 4)
    for i in range(lim):
        first[unsafe_offset=i] = 0
    # Prepending in reverse index order yields sorted siblings in linear time.
    # Slot zero is the virtual parent of all scene roots.
    for i in range(lim - 1, 0, -1):
        var rec = ents[unsafe_offset=i]
        if not rec.is_alive() or (archs[unsafe_offset=Int(rec.archetype_idx)].comp_mask & COMP_PREFAB) != 0:
            continue
        var parent = tree_parent(world, make_entity_id(UInt32(i), rec.generation))
        var p = Int(entity_index(parent))
        sibling[unsafe_offset=i] = first[unsafe_offset=p]
        first[unsafe_offset=p] = UInt32(i)

    var idx = Int(first[])
    var depth = 0
    while idx != 0 and out_n < max_rows:
        var eid = make_entity_id(UInt32(idx), ents[unsafe_offset=idx].generation)
        var child = Int(first[unsafe_offset=idx])
        var expanded = _is_expanded_bits(collapsed_bits, eid)
        if _entity_matches_comp_chip(world, cids, eid, chip) and _entity_matches_filter(world, cids, eid, search_ptr, search_len):
            out_rows[unsafe_offset=out_n] = TreeRow(
                eid, UInt16(0 if filtering else depth), UInt8(child != 0 and not filtering), UInt8(expanded),
            )
            out_n += 1
        if child != 0 and (expanded or filtering):
            idx = child
            depth += 1
            continue
        # Climb only after visiting the last sibling at a level.
        while sibling[unsafe_offset=idx] == 0 and depth > 0:
            idx = Int(entity_index(tree_parent(world, eid)))
            eid = make_entity_id(UInt32(idx), ents[unsafe_offset=idx].generation)
            depth -= 1
        idx = Int(sibling[unsafe_offset=idx])
    return out_n


def ensure_tree_rows(mut state: EditorWorldState, count: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    var need = (UInt64(count * size_of[TreeRow]()) + 4095) & ~UInt64(4095)
    if state.tree_rows_bytes >= need:
        return True
    var new_rows = alloc_fn(need, 64)
    if not new_rows:
        return False
    if state.tree_rows_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(state.tree_rows_ptr)), state.tree_rows_bytes)
    state.tree_rows_ptr = UInt64(Int(new_rows.value()))
    state.tree_rows_bytes = need
    return True


def navigate_tree(
    mut state: EditorWorldState, mut frame: FrameState,
    rows: Pointer[TreeRow, MutUntrackedOrigin], count: Int,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Int:
    """Return a row to reveal once. Scrolling alone must never re-center selection."""
    if count == 0:
        return -1
    var selected = -1
    for i in range(count):
        if rows[unsafe_offset=i].entity_id == state.selected_entity_id:
            selected = i
            break
    if not state.tree_keyboard or state.ui_ctx.input.keyboard_consumed or state.ui_ctx.input.text_edit.active or state.ui_ctx.input.active_id != 0:
        return selected
    var dest = selected
    if selected >= 0 and state.ui_ctx.input.key_pressed(UI_KEY_ENTER):
        var focus = EditorCommand.make(CMD_FOCUS_SELECTED, CMD_SRC_HUMAN)
        focus.entity_id = state.selected_entity_id
        _ = editor_dispatch_command(state, frame, focus, alloc_fn, free_fn)
    elif state.ui_ctx.input.key_pressed(UI_KEY_HOME):
        dest = 0
    elif state.ui_ctx.input.key_pressed(UI_KEY_END):
        dest = count - 1
    elif state.ui_ctx.input.key_pressed(UI_KEY_DOWN):
        dest = min(selected + 1, count - 1)
    elif state.ui_ctx.input.key_pressed(UI_KEY_UP):
        dest = max(selected - 1, 0)
    elif selected >= 0 and state.ui_ctx.input.key_pressed(UI_KEY_LEFT):
        var row = rows[unsafe_offset=selected]
        if row.has_children != 0 and row.expanded != 0:
            editor_set_expanded(state, row.entity_id, False)
            state.layout_dirty = 1
        elif row.depth > 0:
            while dest > 0 and rows[unsafe_offset=dest].depth >= row.depth:
                dest -= 1
    elif selected >= 0 and state.ui_ctx.input.key_pressed(UI_KEY_RIGHT):
        var row = rows[unsafe_offset=selected]
        if row.has_children != 0:
            if row.expanded == 0:
                editor_set_expanded(state, row.entity_id, True)
                state.layout_dirty = 1
            elif selected + 1 < count:
                dest += 1
    else:
        return selected
    state.ui_ctx.input.keyboard_consumed = True
    if dest != selected:
        if not select_tree_row(state, frame, rows, count, dest, alloc_fn, free_fn, True):
            return selected
    return dest


def select_tree_row(
    mut state: EditorWorldState, mut frame: FrameState,
    rows: Pointer[TreeRow, MutUntrackedOrigin], count: Int, index: Int,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn, keyboard: Bool = False,
) -> Bool:
    """Shift uses the filtered pre-order range, Ctrl toggles a generation handle."""
    var current = state.selected_entity_id
    var target = rows[unsafe_offset=index].entity_id
    var range_select = (state.ui_ctx.input.modifiers & UI_MOD_SHIFT) != 0
    var toggle = not keyboard and (state.ui_ctx.input.modifiers & UI_MOD_CTRL) != 0
    if range_select or toggle:
        var capacity = max(count, state.tree_selection.count + 1)
        if not state.tree_selection.reserve(capacity, alloc_fn, free_fn):
            editor_set_status(state, "Could not extend selection", LOG_ERR)
            return False
        var entries = state.tree_selection.ids()
        if range_select:
            var anchor = state.tree_selection.anchor if state.tree_selection.count > 0 else current
            var start = index
            for i in range(count):
                if rows[unsafe_offset=i].entity_id == anchor:
                    start = i
                    break
            state.tree_selection.anchor = rows[unsafe_offset=start].entity_id
            var lo = min(start, index)
            var hi = max(start, index)
            for i in range(lo, hi + 1):
                entries[unsafe_offset=i - lo] = rows[unsafe_offset=i].entity_id
            state.tree_selection.count = hi - lo + 1
        else:
            if state.tree_selection.count == 0 and ecs_is_alive(state.ecs, current):
                entries[] = current
                state.tree_selection.count = 1
            var slot = state.tree_selection.find(target)
            var n = state.tree_selection.count
            if slot < 0:
                entries[unsafe_offset=n] = target
                state.tree_selection.count = n + 1
            else:
                for i in range(slot, n - 1):
                    entries[unsafe_offset=i] = entries[unsafe_offset=i + 1]
                state.tree_selection.count = n - 1
                if current != target:
                    target = current
                else:
                    target = entries[unsafe_offset=n - 2] if n > 1 else INVALID_ENTITY
            state.tree_selection.anchor = target
        state.tree_selection.primary = target
        state.tree_selection.primary_slot = state.tree_selection.find(target)
    else:
        state.tree_selection.clear()
    var cmd = EditorCommand.make(CMD_SET_SELECTION, CMD_SRC_HUMAN)
    cmd.entity_id = target
    return editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn).ok


def draw_selection_controls(
    mut state: EditorWorldState, mut frame: FrameState, r: UiRect, ungroup: Bool,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var n = selection_count(state.tree_selection, state.ecs, state.selected_entity_id)
    if n < 2 and not ungroup:
        return
    var th = state.ui_ctx.theme
    var group = not ungroup and can_group(state)
    var action = UiRect(r.x1() - th.scaled(82.0), r.y, th.scaled(82.0), r.h)
    var label = UiRect(r.x, r.y, max(action.x - r.x - th.pad_xs, Float32(0)), r.h)
    var buf = Array[UInt8, 32](fill=0)
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var length = 0
    fmt_u64(p, length, 32, UInt64(n))
    fmt_str(p, length, 32, " selected")
    ui_label_bytes(state.ui_ctx, label, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p)), length, th.text_primary, th.font_sm)
    _ = buf.unsafe_ptr()
    if state.mode == EDITOR_MODE_EDIT and (ungroup or group):
        var title = String("Ungroup") if ungroup else String("Group")
        if ui_button(state.ui_ctx, ui_id("tree_group"), action, title):
            var cmd = EditorCommand.make(CMD_UNGROUP if ungroup else CMD_GROUP, CMD_SRC_HUMAN)
            _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    elif n > 1 and ui_button(state.ui_ctx, ui_id("tree_single"), action, String("Keep one")):
        state.tree_selection.clear()
        state.layout_dirty = 1
