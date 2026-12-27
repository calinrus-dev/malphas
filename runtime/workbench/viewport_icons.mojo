"""Pick non-rendering scene components in Edit using the same icons as the tree."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import INVALID_ENTITY
from ecs.slab import (
    COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z, COMP_DISABLED, COMP_PREFAB, COMP_WORLD,
    slab_col_entity_ids, slab_col_f32, slab_header,
)
from renderer.planner import project_world_to_screen
from scene.scene_components import PRIM_CAMERA, rhi_lookup_scene_comp_ids
from ui.ui import (
    UI_BTN_LEFT, UI_CURSOR_POINTER, UiRect, ui_hit_test, ui_id, ui_line_2d,
    ui_panel, ui_toggle_pill, ui_tooltip,
)
from workbench.commands import (
    CMD_SET_INSPECTOR_SECTION, CMD_SET_SCENE_ICONS, CMD_SET_SELECTION, CMD_SRC_HUMAN,
    EditorCommand, editor_dispatch_command,
)
from workbench.scene_icons import draw_scene_symbol, scene_symbol, symbol_name
from workbench.state import EDITOR_MODE_EDIT, GIZMO_AXIS_NONE, VIEW_MODE_3D, EditorWorldState, ViewportDrag


def draw_viewport_icons(
    mut state: EditorWorldState, mut frame: FrameState, vp: UiRect, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var th = state.ui_ctx.theme
    if state.mode != EDITOR_MODE_EDIT or state.view_mode != VIEW_MODE_3D or vp.w < th.scaled(96) or vp.h < th.scaled(120):
        return
    if state.gizmo_drag_axis != GIZMO_AXIS_NONE or state.vp_drag_mode != ViewportDrag.none or state.asset_drag_active != 0:
        return
    if state.ctx_menu_open != 0 or state.create_menu_open != 0 or state.add_comp_open != 0 or state.mat_picker.open:
        return
    var roomy = vp.w >= th.scaled(510)
    var toggle = UiRect(vp.x + (th.scaled(204) if roomy else th.pad_sm),
                        vp.y1() - th.scaled(32) if roomy else vp.y + th.pad_sm, th.scaled(56), th.scaled(24))
    if vp.w < th.scaled(290): toggle.y += th.scaled(28)
    state.ui_ctx.clip.push(vp)
    if ui_toggle_pill(state.ui_ctx, ui_id("vp_icons"), toggle, String("Icons"), state.scene_icons):
        var cmd = EditorCommand.make(CMD_SET_SCENE_ICONS, CMD_SRC_HUMAN)
        cmd.arg0 = UInt32(not state.scene_icons)
        _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    ui_tooltip(state.ui_ctx, toggle, String("Show light and camera icons in Edit"))
    if state.scene_icons:
        var picked = _draw_components(state, vp, toggle)
        if picked != INVALID_ENTITY:
            var select = EditorCommand.make(CMD_SET_SELECTION, CMD_SRC_HUMAN)
            select.entity_id = picked
            if editor_dispatch_command(state, frame, select, alloc_fn, free_fn).ok:
                state.tree_selection.clear()
                state.pending_pick_click = 0
                var inspect = EditorCommand.make(CMD_SET_INSPECTOR_SECTION, CMD_SRC_HUMAN)
                var ids = rhi_lookup_scene_comp_ids(state.ecs.raw())
                inspect.arg0 = 3 if scene_symbol(state.ecs, ids, picked, state.meshes) == PRIM_CAMERA else 2
                _ = editor_dispatch_command(state, frame, inspect, alloc_fn, free_fn)
    state.ui_ctx.clip.pop()


def _draw_components(mut state: EditorWorldState, vp: UiRect, toggle: UiRect) -> UInt64:
    var th = state.ui_ctx.theme
    var side = th.scaled(26)
    var gap = th.scaled(4)
    var ids = rhi_lookup_scene_comp_ids(state.ecs.raw())
    # The count is bounded below. Array indexing would link a formatted assertion into the core.
    var slots = Array[UiRect, 32](fill=UiRect.empty())
    var used = slots.unsafe_ptr()
    var count = 0
    var picked = INVALID_ENTITY
    for a in range(state.ecs.archetype_count()):
        var arch = state.ecs.raw().archetypes()[unsafe_offset=a]
        if (arch.comp_mask & (COMP_DISABLED | COMP_PREFAB | COMP_WORLD)) != COMP_WORLD:
            continue
        var mask = arch.mask256()
        if not ((ids.light_cid >= 0 and mask.has(ids.light_cid)) or (ids.camera_cid >= 0 and mask.has(ids.camera_cid))):
            continue
        var slab = arch.head_slab_ptr
        while slab != 0:
            var hdr = slab_header(slab)
            for i in range(Int(hdr[].entity_count)):
                var pos = project_world_to_screen(
                    state.last_cam, slab_col_f32(slab, COL_WORLD_X)[unsafe_offset=i],
                    slab_col_f32(slab, COL_WORLD_Y)[unsafe_offset=i], slab_col_f32(slab, COL_WORLD_Z)[unsafe_offset=i],
                    vp.x, vp.y, vp.w, vp.h,
                )
                if not pos.visible or not vp.contains(pos.sx, pos.sy): continue
                var eid = slab_col_entity_ids(slab)[unsafe_offset=i]
                # Offset the chip from the transform pivot and keep the viewport controls clear.
                var r = UiRect(pos.sx - side - gap, pos.sy - side - gap, side, side)
                if r.x < vp.x + gap: r.x = pos.sx + gap
                if r.y < vp.y + th.scaled(36): r.y = pos.sy + gap
                var blocked = not r.intersect(toggle).is_empty()
                for j in range(count):
                    if not r.intersect(used[unsafe_offset=j]).is_empty():
                        blocked = True
                        break
                if blocked or r.y1() > vp.y1() - th.scaled(68): continue
                used[unsafe_offset=count] = r
                count += 1
                var kind = scene_symbol(state.ecs, ids, eid, state.meshes)
                var active = state.selected_entity_id == eid
                var hover = not state.ui_ctx.input.hover_consumed and ui_hit_test(state.ui_ctx, r)
                var edge = th.accent if active or hover else th.border
                ui_line_2d(state.ui_ctx, pos.sx, pos.sy, r.x + side / 2, r.y + side / 2, th.border_px, edge)
                ui_panel(state.ui_ctx, r, th.bg_selected if active else th.bg_overlay, edge, th.radius_md, th.border_px)
                draw_scene_symbol(state.ui_ctx, r, r.x + (side - th.font_md) / 2, kind)
                if hover:
                    state.ui_ctx.input.hover_consumed = True
                    state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
                    ui_tooltip(state.ui_ctx, r, String(symbol_name(kind)))
                    if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT): picked = eid
                if count == len(slots): return picked
            slab = hdr[].next_slab_ptr
    return picked
