"""Scene traversal, filtering and keyboard selection for the Workbench."""

from std.sys import size_of
from std.utils import StaticTuple
from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostRenderTable
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id, pair_target_id
from ecs.slab import COMP_PREFAB, COMP_RENDER, COMP_VELOCITY
from ecs.world_memory import free_pages
from workbench.mesh_sources import MeshSources, object_mesh
from workbench.scene_icons import scene_symbol, symbol_glyph, symbol_name
from scene.scene_components import SceneCompIds, rhi_lookup_scene_comp_ids
from scene.scene_refs import ecs_get_authored_mesh, ecs_get_mesh_asset
from ui.ui import (
    UI_MOD_CTRL, UI_MOD_SHIFT, UiRect, ui_button, ui_id,
    UI_KEY_DOWN, UI_KEY_END, UI_KEY_ENTER, UI_KEY_HOME, UI_KEY_LEFT, UI_KEY_RIGHT, UI_KEY_UP,
)
from workbench.commands import CMD_FOCUS_SELECTED, CMD_GROUP, CMD_UNGROUP, CMD_SET_SELECTION, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command
from workbench.hierarchy_move import parent_of_live, tree_parent
from workbench.hierarchy_groups import can_group
from workbench.tree_selection import selection_count
from workbench.state import (
    EDITOR_MODE_EDIT, EXPANDED_WORDS, LOG_ERR, TREE_FILTER_ALL, TREE_FILTER_CAM, TREE_FILTER_DYN,
    TREE_FILTER_LIGHT, TREE_FILTER_MESH, EditorWorldState, ascii_contains_ci,
    editor_set_expanded, editor_set_status, fmt_str, prefab_display_name,
)
from workbench.state_fmt import LabelText, ui_label_span

comptime LAST_SIBLING: UInt32 = 1 << 31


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


def _entity_matches_comp_chip(world: World, cids: SceneCompIds, eid: UInt64, chip: UInt32) -> Bool:
    if chip == TREE_FILTER_ALL:
        return True
    ref raw = world.raw()
    ref arch = raw.archetypes()[unsafe_offset=Int(raw.entities()[unsafe_offset=Int(entity_index(eid))].archetype_idx)]
    if chip == TREE_FILTER_MESH:
        return (arch.comp_mask & COMP_RENDER) != 0
    if chip == TREE_FILTER_LIGHT:
        return cids.light_cid >= 0 and arch.mask256().has(cids.light_cid)
    if chip == TREE_FILTER_CAM:
        return cids.camera_cid >= 0 and arch.mask256().has(cids.camera_cid)
    if chip == TREE_FILTER_DYN:
        return (arch.comp_mask & COMP_VELOCITY) != 0
    return True


def _node_name(world: World, eid: UInt64, host: Optional[HostRenderTable]) -> Span[UInt8, ImmAnyOrigin]:
    """The name in its .glb of the object that an entity shows. Empty for a mesh that the user chose instead."""
    var asset = ecs_get_mesh_asset(world, eid)
    var mesh = object_mesh(world, eid)
    if host and asset and mesh >= 0 and ecs_get_authored_mesh(world, eid) == 0:
        var file = host.value().glb_of(UInt32(mesh))
        # Without a path the mesh may be a slot of another session.
        if file and Int(asset.value().object) < len(file.value().instances()):
            return file.value().name_of(file.value().instances()[Int(asset.value().object)])
    return Span[UInt8, ImmAnyOrigin]()


def editor_entity_icon_and_name(
    world: World, cids: SceneCompIds, eid: UInt64, prefab_id: UInt32, meshes: MeshSources, host: Optional[HostRenderTable],
) -> Tuple[UInt32, StringSpan[ImmAnyOrigin]]:
    """The name is that of the prefab, else that of the node in its .glb, else that of the symbol."""
    var kind = scene_symbol(world, cids, eid, meshes)
    var name = _node_name(world, eid, host) if prefab_id == 0 else Span[UInt8, ImmAnyOrigin]()
    if len(name) == 0:
        name = (prefab_display_name(prefab_id) if prefab_id != 0 else symbol_name(kind)).as_bytes()
    return (symbol_glyph(kind), StringSpan(unsafe_from_utf8=name))


struct _NameFilter:
    """Matches a query against `#id prefab symbol`, composing each distinct name once per walk, and against the node name."""
    comptime SLOTS = 16
    comptime LEAD = 12  # "#4294967295 "
    comptime CAP = 72

    var keys: Array[UInt64, Self.SLOTS]
    var ends: Array[Int, Self.SLOTS]
    var named: Array[Bool, Self.SLOTS]
    var text: Array[UInt8, Self.SLOTS * Self.CAP]

    def __init__(out self):
        self.keys = Array[UInt64, Self.SLOTS](fill=0)
        self.ends = Array[Int, Self.SLOTS](fill=0)
        self.named = Array[Bool, Self.SLOTS](fill=False)
        self.text = Array[UInt8, Self.SLOTS * Self.CAP](uninitialized=True)

    def matches(
        mut self, world: World, cids: SceneCompIds, eid: UInt64,
        needle: Pointer[UInt8, ImmAnyOrigin], needle_len: Int, meshes: MeshSources, host: Optional[HostRenderTable],
    ) -> Bool:
        if needle_len <= 0:
            return True
        var arch_idx = world.raw().entities()[unsafe_offset=Int(entity_index(eid))].archetype_idx
        var kind = scene_symbol(world, cids, eid, meshes)
        var key = (UInt64(arch_idx) << 32 | UInt64(kind)) + 1
        var slot = Int((UInt32(arch_idx) * 7 + kind) % UInt32(Self.SLOTS))
        var line = self.text.unsafe_ptr().unsafe_offset(slot * Self.CAP).unsafe_origin_cast[MutUntrackedOrigin]()
        var chars = line.as_imm()
        if self.keys[slot] != key:
            ref arch = world.raw().archetypes()[unsafe_offset=Int(arch_idx)]
            var prefab = pair_target_id(arch.prefab_pair)
            var n = Self.LEAD
            if prefab != 0:
                fmt_str(line, n, Self.CAP, prefab_display_name(prefab))
                fmt_str(line, n, Self.CAP, " ")
            fmt_str(line, n, Self.CAP, symbol_name(kind))
            if (arch.comp_mask & COMP_RENDER) != 0:
                fmt_str(line, n, Self.CAP, " Primitive Mesh")
            self.keys[slot] = key
            self.ends[slot] = n
            self.named[slot] = ascii_contains_ci(chars.unsafe_offset(Self.LEAD), n - Self.LEAD, needle, needle_len)
        if self.named[slot]:
            return True
        # The id ends where the name starts, so only matches that begin inside it are left.
        var at = Self.LEAD - 1
        line[unsafe_offset=at] = 32
        var id = entity_index(eid)
        while id > 0:
            at -= 1
            line[unsafe_offset=at] = UInt8(48 + id % 10)
            id //= 10
        at -= 1
        line[unsafe_offset=at] = 35
        var end = min(Self.LEAD + needle_len - 1, self.ends[slot])
        if ascii_contains_ci(chars.unsafe_offset(at), end - at, needle, needle_len):
            return True
        # Each entity has its own, so the slots cannot keep it.
        var node = _node_name(world, eid, host)
        return ascii_contains_ci(node.unsafe_ptr(), len(node), needle, needle_len)


def reveal_tree_ancestors(mut state: EditorWorldState):
    var cur = state.selected_entity_id
    for _ in range(state.ecs.entity_count()):
        cur = tree_parent(state.ecs, cur)
        if cur == INVALID_ENTITY:
            break
        editor_set_expanded(state, cur, True)


def build_scene_tree_dfs(
    world: World,
    collapsed_bits: StaticTuple[UInt64, EXPANDED_WORDS],
    search_ptr: Pointer[UInt8, ImmAnyOrigin],
    search_len: Int,
    out_rows: Pointer[TreeRow, MutUntrackedOrigin],
    max_rows: Int,
    chip: UInt32 = TREE_FILTER_ALL,
    meshes: MeshSources = MeshSources(),
    host: Optional[HostRenderTable] = None,
) -> Int:
    """Emit ordered pre-order rows without fixed branch widths or a depth stack."""
    ref raw = world.raw()
    if max_rows <= 0 or raw.entities_ptr == 0:
        return 0
    var ents = raw.entities()
    var archs = raw.archetypes()
    var lim = min(Int(raw.next_entity_index), Int(raw.max_entities))
    var cids = rhi_lookup_scene_comp_ids(world)
    var filtering = search_len > 0 or chip != TREE_FILTER_ALL
    var names = _NameFilter()
    var out_n = 0

    # Without a relation store all live non-prefabs are roots.
    if raw.childof_rel_id == 0 or raw.relations.worklist_ptr == 0:
        for i in range(1, lim):
            var rec = ents[unsafe_offset=i]
            if not rec.is_alive() or (archs[unsafe_offset=Int(rec.archetype_idx)].comp_mask & COMP_PREFAB) != 0:
                continue
            var eid = make_entity_id(UInt32(i), raw.generation_of(i))
            if _entity_matches_comp_chip(world, cids, eid, chip) and names.matches(world, cids, eid, search_ptr, search_len, meshes, host):
                out_rows[unsafe_offset=out_n] = TreeRow(eid, 0, 0, 1)
                out_n += 1
                if out_n == max_rows:
                    break
        return out_n

    # Borrow the RelationStore traversal worklist (one UInt64 per entity)
    # only until this synchronous walk ends. No commands run during traversal.
    var first = raw.relations.worklist().unsafe_bitcast[UInt32]()
    var sibling = first.unsafe_offset(lim)
    # Whole tiles may run into sibling slots, all written before they are read.
    for i in range(0, lim, 8):
        first.unsafe_store(i, SIMD[DType.uint32, 8](0))
    # Prepending in reverse index order yields sorted siblings in linear time.
    # Slot zero is the virtual parent of all scene roots. The last sibling links back to its parent.
    for i in range(lim - 1, 0, -1):
        ref rec = ents[unsafe_offset=i]
        if not rec.is_alive() or (archs[unsafe_offset=Int(rec.archetype_idx)].comp_mask & COMP_PREFAB) != 0:
            continue
        var p = Int(entity_index(parent_of_live(world, i)))
        var next = first[unsafe_offset=p]
        sibling[unsafe_offset=i] = next if next != 0 else UInt32(p) | LAST_SIBLING
        first[unsafe_offset=p] = UInt32(i)

    var collapsed = Pointer(to=collapsed_bits).unsafe_bitcast[UInt64]()
    var idx = Int(first[])
    var depth = 0
    while idx != 0 and out_n < max_rows:
        var eid = make_entity_id(UInt32(idx), raw.generation_of(idx))
        var child = Int(first[unsafe_offset=idx])
        var word = idx >> 6
        var expanded = word >= EXPANDED_WORDS or ((collapsed[unsafe_offset=word] >> UInt64(idx & 63)) & 1) == 0
        if not filtering:
            out_rows[unsafe_offset=out_n] = TreeRow(eid, UInt16(depth), UInt8(child != 0), UInt8(expanded))
            out_n += 1
        elif _entity_matches_comp_chip(world, cids, eid, chip) and names.matches(world, cids, eid, search_ptr, search_len, meshes, host):
            out_rows[unsafe_offset=out_n] = TreeRow(eid, 0, 0, UInt8(expanded))
            out_n += 1
        if child != 0 and (expanded or filtering):
            idx = child
            depth += 1
            continue
        # Climb only after visiting the last sibling at a level.
        var next = sibling[unsafe_offset=idx]
        while next > LAST_SIBLING:
            next = sibling[unsafe_offset=Int(next ^ LAST_SIBLING)]
            depth -= 1
        idx = Int(next & ~LAST_SIBLING)
    return out_n


def ensure_tree_rows(mut state: EditorWorldState, count: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    var need = (UInt64(count * size_of[TreeRow]()) + 4095) & ~UInt64(4095)
    if state.tree_rows_bytes >= need:
        return True
    var new_rows = alloc_fn(need, 64)
    if not new_rows:
        return False
    free_pages(free_fn, state.tree_rows_ptr, state.tree_rows_bytes)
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
            if state.tree_selection.count == 0 and state.ecs.is_alive(Entity.from_raw(current)):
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
    var summary = LabelText[32]()
    summary.u64(UInt64(n))
    summary.text(" selected")
    ui_label_span(state.ui_ctx, label, summary.span(), th.text_primary, th.font_sm)
    if state.mode == EDITOR_MODE_EDIT and (ungroup or group):
        var title = String("Ungroup") if ungroup else String("Group")
        if ui_button(state.ui_ctx, ui_id("tree_group"), action, title):
            var cmd = EditorCommand.make(CMD_UNGROUP if ungroup else CMD_GROUP, CMD_SRC_HUMAN)
            _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    elif n > 1 and ui_button(state.ui_ctx, ui_id("tree_single"), action, String("Keep one")):
        state.tree_selection.clear()
        state.layout_dirty = 1
