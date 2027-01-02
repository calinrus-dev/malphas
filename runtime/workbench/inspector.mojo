from abi.host import (
    AllocPagesFn,
    FrameState,
    FreePagesFn,
    VK_CAP_ASYNC_TRANSFER,
    VK_CAP_REBAR,
    VK_CAP_UMA_COHERENT,
    VkCaps,
)
from ecs import Entity
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.planar_meta import schema_hash_of
from ecs.registry import (
    COMP_FLAGS_REPLACED,
    MAX_COMPONENTS,
    CompMask256,
    FieldDesc,
)
from ecs.world import (
    LocalRotation,
    ecs_basis_component,
    ecs_get_comp_name,
    ecs_get_telemetry,
)
from scene.scene_animation import SCENE_CUE_CAPACITY
from scene.scene_components import SceneCompIds, rhi_lookup_scene_comp_ids
from scene.scene_refs import MeshAssetRef, ecs_get_mesh_asset
from anim_runtime.skin_cues import skin_cue_clock, skin_cue_track
from anim_runtime.skin_instances import skin_runtime_owner, skin_runtime_pose
from anim_runtime.skin_runtime import SKIN_RUNTIME_MAX_MORPHS, skin_runtime_get_slot
from animation.cues import AnimCue
from workbench.anim_cues import anim_cues_card_extra_h, anim_cues_draw_section
from scene.scene_state import scene_root
from sirius.light_guide import LightGuideCell
from ui.ui import (
    ICON_CAMERA, ICON_CHILD, ICON_CUBE, ICON_GIZMO_ROTATE, ICON_KEYS,
    ICON_SEARCH, ICON_TRASH,
    UI_KEY_ESC,
    ui_toggle_pill,
    ICON_CARET_DOWN,
    ICON_CARET_RIGHT,
    ICON_GPU_SLOT,
    ICON_LIGHT,
    ICON_MATERIAL,
    ICON_PANEL_RIGHT,
    ICON_RENDER,
    ICON_SIRIUS,
    ICON_TRANSFORM,
    ICON_VELOCITY,
    ICON_WORLD,
    UI_BTN_LEFT,
    UI_CURSOR_POINTER,
    UiRect,
    ui_button,
    ui_context_menu_item,
    ui_emit_icon_ctx,
    ui_float_scrubber,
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
)
from workbench.commands import (
    CMD_SET_INSPECTOR_SECTION, CMD_ATTACH_SCENE_COMP, CMD_REMOVE_COMPONENT,
    CMD_SET_ANIM,
    CMD_RESET_PROPERTIES,
    CMD_SRC_HUMAN,
    CMD_TOGGLE_DATA,
    CMD_TOGGLE_VELOCITY,
    EditorCommand,
    editor_dispatch_command,
)
from workbench.commands_scene import refresh_morphs
from workbench.state import EDITOR_MODE_PAUSED, EditorWorldState
from workbench.mesh_sources import object_mesh
from workbench.inspector_sections import (
    draw_joint_status, draw_roles, parent_link, property_group, section_bar, section_id, shows_roles,
)
from workbench.material_preview import draw_material_preview
from workbench.state_fmt import LabelText, ui_label_span, ui_text_field
from workbench.inspector_fields import (
    draw_component_fields, draw_rotation, field_changed, field_label, search_matches,
)
from workbench.inspector_values import (
    attachable, attachment_id, has_numeric_defaults, holds_component, inspector_read_field_f32, inspector_write_field_f32,
    project_component,
)
from workbench.property_names import inspector_section_title
from workbench.position import NumericTraversal, cancel_inspector_text
from workbench.scene_tree import editor_entity_icon_and_name
from workbench.selection_bar import draw_selection_bar


def _comp_icon(comp_id: Int, cids: SceneCompIds) -> UInt32:
    if comp_id == 0:
        return ICON_TRANSFORM
    if comp_id == 1:
        return ICON_VELOCITY
    if comp_id == 2:
        return ICON_WORLD
    if comp_id == 3:
        return ICON_RENDER
    if comp_id == cids.light_cid:
        return ICON_LIGHT
    if comp_id == cids.material_cid or comp_id == cids.coverage_cid or comp_id == cids.acoustic_cid:
        return ICON_MATERIAL
    if comp_id == cids.camera_cid:
        return ICON_CAMERA
    if comp_id == cids.env_cid:
        return ICON_SIRIUS
    if comp_id == cids.animator_cid or comp_id == cids.blend_cid or comp_id == cids.ragdoll_cid:
        return ICON_VELOCITY
    if comp_id == cids.collider_cid or comp_id == cids.layers_cid:
        return ICON_CUBE
    if comp_id == cids.joint_cid:
        return ICON_CHILD
    return ICON_GPU_SLOT


def _draw_comp_header(
    mut state: EditorWorldState,
    comp_id: Int,
    cids: SceneCompIds,
    rect: UiRect,
    collapsed: Bool,
) -> Bool:
    var id = ui_id_u64(ui_id("insp_hdr"), UInt64(comp_id))
    var hov = ui_hit_test(state.ui_ctx, rect)
    var toggled = False
    if hov:
        state.ui_ctx.input.hot_id = id
        state.ui_ctx.input.hover_consumed = True
        state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
        if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
            toggled = True

    var bg = state.ui_ctx.theme.bg_hover if hov else state.ui_ctx.theme.bg_header
    ui_panel(state.ui_ctx, rect, bg, state.ui_ctx.theme.border_subtle, state.ui_ctx.theme.radius_sm, 1)
    var cl = state.ui_ctx.clip.current().intersect(rect)
    var pad = state.ui_ctx.theme.pad_xs
    var cs = state.ui_ctx.theme.scaled(11.0)
    _ = ui_emit_icon_ctx(
        state.ui_ctx, rect.x + pad, rect.y + (rect.h - cs) * 0.5, cs,
        ICON_CARET_RIGHT if collapsed else ICON_CARET_DOWN,
        state.ui_ctx.theme.text_muted, cl,
    )
    var ics = state.ui_ctx.theme.scaled(14.0)
    var icx = rect.x + pad + cs + pad
    _ = ui_emit_icon_ctx(
        state.ui_ctx, icx, rect.y + (rect.h - ics) * 0.5, ics,
        _comp_icon(comp_id, cids), state.ui_ctx.theme.accent, cl,
    )

    var title_x = icx + ics + pad
    var title_r = UiRect(title_x, rect.y, max(rect.x1() - title_x, Float32(0)), rect.h)
    var title = inspector_section_title(comp_id, cids)
    if len(title.as_bytes()) > 0:
        ui_label(state.ui_ctx, title_r, title, state.ui_ctx.theme.text_primary, state.ui_ctx.theme.font_md)
    else:
        var name = LabelText[32]()
        name.length = ecs_get_comp_name(state.ecs.raw(), comp_id, name.buffer(), 31)
        ui_label_span(state.ui_ctx, title_r, name.span())
    return toggled


def _anim_scrubber(
    mut state: EditorWorldState, id: UInt64, rect: UiRect, label: String, mut value: Float32, low: Float32, high: Float32,
) -> Bool:
    """Whether to write `value`. As in the numeric fields, typed text stays with its object and untouched text writes nothing."""
    var editing = state.ui_ctx.input.focused_id == id and state.ui_ctx.input.text_edit.active
    var result = ui_float_scrubber(state.ui_ctx, id, rect, label, value, 0.02, low, high, 0, 2)
    if not editing:
        if result.editing:
            state.inspector_input.text_owner = id
            state.inspector_input.modified = False
        return result.changed
    state.inspector_input.modified |= state.ui_ctx.input.text_edit.changed
    var typed = state.inspector_input.modified
    if not result.editing:
        state.inspector_input.text_owner = 0
        state.inspector_input.modified = False
    return result.changed and typed


def draw_inspector_panel(
    mut state: EditorWorldState,
    mut frame: FrameState,
    caps: VkCaps,
    rect: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Draw selection, editable scene fields, world values and optional telemetry."""
    var eid = state.selected_entity_id
    if (
        state.inspector_input.modified and state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT)
        and state.ecs.is_alive(Entity.from_raw(state.inspector_entity))
    ):
        # The tree draws first and may have changed the selection on this click. The typed value still
        # belongs to the previous object, whose field accepts it on a click outside.
        eid = state.inspector_entity
        state.layout_dirty = 1
    if eid != state.inspector_entity:
        cancel_inspector_text(state)
        state.inspector_entity = eid
        state.mat_picker.open = False
        state.insp_scroll.scroll_y = 0
        state.add_comp_open = 0
        state.inspector_input.role_open = False
        state.inspector_input.role_length = 0
        state.inspector_input.cue_length = 0
    if rect.w <= 1.0 or rect.h <= 1.0:
        state.mat_picker.open = False
        state.add_comp_open = 0
        cancel_inspector_text(state)
        return
    ui_panel(state.ui_ctx, rect, state.ui_ctx.theme.bg_panel, 0, 0, 0)
    var th = state.ui_ctx.theme
    var pad = th.pad_sm
    var gap = th.pad_xs
    var hdr_h = min(rect.h, th.scaled(48.0))
    var hdr_r = UiRect(rect.x, rect.y, rect.w, hdr_h)
    ui_panel(state.ui_ctx, hdr_r, th.bg_card, th.border_subtle, 0, 1)
    var bsz = state.ui_ctx.theme.scaled(22.0)
    var filter_r = UiRect(rect.x1() - pad - bsz * 2 - gap, rect.y + (hdr_h - bsz) * 0.5, bsz, bsz)
    if ui_icon_button(state.ui_ctx, ui_id("insp_filter"), filter_r, ICON_SEARCH, state.inspector_input.filtering, 0, String("Filter properties")):
        state.inspector_input.filtering = not state.inspector_input.filtering
        state.inspector_input.length = 0
        state.inspector_input.changed_only = False
        state.insp_scroll.scroll_y = 0
        state.layout_dirty = 1
    if ui_icon_button(state.ui_ctx, ui_id("insp_hide"), UiRect(rect.x1() - pad - bsz, rect.y + (hdr_h - bsz) * 0.5, bsz, bsz), ICON_PANEL_RIGHT, False, 0, String("Hide Inspector  Ctrl+2")):
        state.right_collapsed = 1
        state.layout_dirty = 1

    var tel = ecs_get_telemetry(state.ecs.raw(), eid)
    var cids = rhi_lookup_scene_comp_ids(state.ecs)
    var mask256 = CompMask256.zero()
    if tel.alive != 0:
        var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(eid))]
        var arch = state.ecs.raw().archetypes()[unsafe_offset=Int(rec.archetype_idx)]
        mask256 = arch.mask256()

        # Keep the tree identity visible while the component list scrolls.
        var identity = editor_entity_icon_and_name(state.ecs, cids, eid, tel.prefab_id, state.meshes, frame.render_table())
        var icon = th.scaled(16.0)
        _ = ui_emit_icon_ctx(state.ui_ctx, rect.x + pad, rect.y + (hdr_h - icon) * 0.5,
                             icon, identity[0], th.accent, state.ui_ctx.clip.current().intersect(hdr_r))
        var tx = rect.x + pad * 2.0 + icon
        var tw = max(filter_r.x - tx - pad, Float32(0.0))
        var heading = LabelText[80]()
        heading.text("#"); heading.u64(UInt64(entity_index(eid)))
        heading.text(" "); heading.text(identity[1])
        ui_label_span(state.ui_ctx, UiRect(tx, rect.y + gap, tw, th.scaled(21.0)), heading.span(), th.text_primary, th.font_lg)

        var crumb = UiRect(tx, rect.y + th.scaled(25.0), tw, th.scaled(18.0))
        if parent_link(state, frame, eid, cids, crumb, alloc_fn, free_fn):
            return

    if state.add_comp_open != 0:
        state.ui_ctx.input.hover_consumed = True
    if state.inspector_input.filtering:
        var h = th.scaled(24)
        var w = min(rect.w * Float32(0.35), th.scaled(88))
        var sr = UiRect(rect.x + pad, rect.y + hdr_h + gap, max(rect.w - 2 * pad - gap - w, Float32(0)), h)
        if ui_text_field(
            state.ui_ctx, ui_id("insp_search"), sr, state.inspector_input.search, state.inspector_input.length,
            String("Search properties"),
        ).changed:
            state.insp_scroll.scroll_y = 0
            state.layout_dirty = 1
        if ui_toggle_pill(state.ui_ctx, ui_id("insp_changed"), UiRect(sr.x1() + gap, sr.y, w, h), String("Changed"), state.inspector_input.changed_only):
            state.inspector_input.changed_only = not state.inspector_input.changed_only
            state.insp_scroll.scroll_y = 0
            state.layout_dirty = 1
        hdr_h += h + gap
    if tel.alive != 0:
        hdr_h += section_bar(state, frame, mask256, cids, UiRect(rect.x, rect.y + hdr_h, rect.w, 0), alloc_fn, free_fn)
    var section = section_id(cids, state.inspector_section) if not state.inspector_input.filtering else -1
    var traversal = NumericTraversal()
    var scroll_vp = UiRect(rect.x, rect.y + hdr_h, rect.w, max(rect.h - hdr_h, Float32(0.0)))
    _ = ui_scroll_begin(state.ui_ctx, ui_id("insp_scroll"), scroll_vp, state.insp_scroll, gap, pad)
    if draw_selection_bar(state, frame, alloc_fn, free_fn):
        ui_scroll_end(state.ui_ctx, state.insp_scroll)
        return

    if tel.alive != 0:
        # Dynamic FieldDesc-driven Component Cards (core cid 0..7 + SceneLight/PbrMaterial/SceneCamera/SceneEnvironment)
        var descs = state.ecs.raw().comp_descs()
        var lim = min(Int(state.ecs.raw().comp_count), MAX_COMPONENTS)
        var basis_cid = ecs_basis_component(state.ecs.raw())
        var rotation_cid = state.ecs.component_id[LocalRotation]().raw()
        for cid in range(lim):
            if section >= 0 and cid != section and not (section == cids.material_cid and cid == cids.coverage_cid):
                continue
            var cd = descs[unsafe_offset=cid]
            if cd.name_hash == 0 or (cd.field_desc_count == 0 and not project_component(state.ecs, cids, cid)):
                continue
            # The three angles and the animation card show these.
            if state.profiler_open == 0 and (cid == basis_cid or cid == rotation_cid or cid == cids.cues_cid):
                continue
            if not holds_component(state.ecs, eid, cid):
                continue
            var title = inspector_section_title(cid, cids)
            var match_title = search_matches(state, title.as_bytes())
            var changed = False
            var match_field = False
            for i in range(Int(cd.field_desc_count)):
                var fd = state.ecs.raw().field_descs()[unsafe_offset=Int(cd.field_desc_start) + i]
                var different = field_changed(state, eid, cid, cids, fd)
                changed |= different
                if not match_title and (not state.inspector_input.changed_only or different):
                    match_field |= search_matches(state, field_label(fd, cid == cids.light_cid).span())
            if (not match_title and not match_field) or (state.inspector_input.changed_only and not changed):
                continue
            var cbit = UInt64(1) << UInt64(cid & 63)
            var bits = state.comp_collapsed_mask if cid < 64 else state.inspector_input.collapsed[cid >> 6]
            var is_col = (bits & cbit) != 0
            if cid >= 8 and section != cid:
                _ = ui_next_rect(state.ui_ctx, 0, th.scaled(4))
            var ch_r = ui_next_rect(state.ui_ctx, 0.0, th.scaled(28) if cid >= 8 else th.scaled(24))
            if attachable(state.ecs, eid, cids, cid):
                var bin = UiRect(ch_r.x1() - bsz, ch_r.y + (ch_r.h - bsz) * 0.5, bsz, bsz)
                ch_r.w = max(ch_r.w - bsz - gap, Float32(0.0))
                if ui_icon_button(state.ui_ctx, ui_id_u64(ui_id("insp_remove"), UInt64(cid)), bin, ICON_TRASH, False, 0, String("Remove component")):
                    var cmd = EditorCommand.make(CMD_REMOVE_COMPONENT)
                    cmd.entity_id = eid
                    cmd.arg0 = UInt32(cid)
                    if editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn).ok:
                        cancel_inspector_text(state)
                        state.mat_picker.open = False
                        continue
            if has_numeric_defaults(cid, cids):
                var reset_w = min(th.scaled(54.0), ch_r.w)
                var reset = UiRect(ch_r.x1() - reset_w, ch_r.y, reset_w, ch_r.h)
                ch_r.w = max(ch_r.w - reset_w - gap, Float32(0.0))
                if not changed:
                    ui_label(state.ui_ctx, reset, String("Reset"), th.text_muted, th.font_sm, False, True)
                elif ui_button(state.ui_ctx, ui_id_u64(ui_id("insp_reset"), UInt64(cid)), reset, String("Reset")):
                    var cmd = EditorCommand.make(CMD_RESET_PROPERTIES)
                    cmd.entity_id = eid
                    cmd.arg0 = UInt32(cid)
                    _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
            if _draw_comp_header(state, cid, cids, ch_r, is_col):
                if cid < 64:
                    state.comp_collapsed_mask ^= cbit
                else:
                    state.inspector_input.collapsed[cid >> 6] ^= cbit
                state.layout_dirty = 1
                is_col = not is_col
                cancel_inspector_text(state)
                state.mat_picker.open = False
            if not is_col:
                if cid == cids.material_cid and not state.inspector_input.filtering:
                    draw_material_preview(state, frame, eid, alloc_fn, free_fn)
                if cid == cids.joint_cid and not state.inspector_input.filtering:
                    draw_joint_status(state, frame, eid, cids, alloc_fn, free_fn)
                if cd.name_hash == schema_hash_of[MeshAssetRef]():
                    var asset = ecs_get_mesh_asset(state.ecs, eid).value()
                    ui_label_span(state.ui_ctx, ui_next_rect(state.ui_ctx, 0, th.scaled(22)), asset.file(), th.text_primary, th.font_sm)
                draw_component_fields(state, traversal, match_title, frame, eid, cid, cids, alloc_fn, free_fn)
                if state.mode == EDITOR_MODE_PAUSED:
                    refresh_morphs(state, cid)  # A drag writes its preview without a command.
        if section < 0 and not state.inspector_input.filtering and not mask256.has(3) and eid != scene_root(state.ecs):
            # Groups and lights have no scale section. They turn what they hold, or aim.
            property_group(state, String("Rotation"), ICON_GIZMO_ROTATE)
            draw_rotation(state, traversal, frame, eid, alloc_fn, free_fn)
        if section < 0 and not state.inspector_input.filtering and cids.material_cid >= 0:
            if not mask256.has(cids.material_cid) and object_mesh(state.ecs, eid) >= 0:
                var row = ui_next_rect(state.ui_ctx, 0, th.scaled(28))
                if ui_button(state.ui_ctx, ui_id("insp_add_mat"), row, String("+ Edit material")):
                    var attach = EditorCommand.make(CMD_ATTACH_SCENE_COMP)
                    attach.entity_id = eid
                    attach.arg0 = 2
                    if editor_dispatch_command(state, frame, attach, alloc_fn, free_fn).ok:
                        var focus = EditorCommand.make(CMD_SET_INSPECTOR_SECTION)
                        focus.arg0 = 1
                        _ = editor_dispatch_command(state, frame, focus, alloc_fn, free_fn)
        if (section < 0 or section == cids.material_cid) and cids.material_cid >= 0 and mask256.has(cids.material_cid) and cids.coverage_cid >= 0:
            if not mask256.has(cids.coverage_cid) and not state.inspector_input.changed_only:
                var alpha_row = ui_next_rect(state.ui_ctx, 0.0, th.scaled(26.0))
                if ui_button(state.ui_ctx, ui_id("insp_add_alpha"), alpha_row, String("+ Alpha and transmission")):
                    var attach = EditorCommand.make(CMD_ATTACH_SCENE_COMP)
                    attach.entity_id = eid
                    attach.arg0 = 6
                    _ = editor_dispatch_command(state, frame, attach, alloc_fn, free_fn)
        if section < 0 and not state.inspector_input.filtering and shows_roles(state, eid):
            draw_roles(state, frame, eid, alloc_fn, free_fn)
        traversal.finish(state, scroll_vp)

        # Clean "+ Add Component" Trigger + Data-Oriented Popover (all transitions via EditorCommand)
        var add_r = ui_next_rect(state.ui_ctx, 0.0, state.ui_ctx.theme.scaled(26.0))
        # XCB can deliver both edges of a click in one frame. Route input to
        # the popover only if it was already open before the button ran.
        var was_open = state.add_comp_open != 0
        if ui_button(state.ui_ctx, ui_id("insp_add_comp"), add_r, String("+ Components")):
            state.add_comp_open = 0 if was_open else 1
            state.inspector_input.add_scroll.scroll_y = 0
            state.layout_dirty = 1

        if state.add_comp_open != 0:
            state.ui_ctx.input.keyboard_consumed = True
            if state.ui_ctx.input.key_pressed(UI_KEY_ESC):
                state.add_comp_open = 0
                state.layout_dirty = 1
        if was_open and state.add_comp_open != 0:
            ui_overlay_begin(state.ui_ctx)
            var mw = min(rect.w - pad * 2.0, th.scaled(232.0))
            var ih = th.scaled(25.0)
            var kinds = Array[UInt8, MAX_COMPONENTS](fill=0)  # Of the scene components, then ids of those of the project.
            var offered = 0
            for kind in range(1, lim):
                if kind == 6: continue  # The material section adds it.
                var cid = attachment_id(state.ecs, eid, cids, UInt32(kind))
                if cid >= 0 and not mask256.has(cid) and (state.ecs.raw().comp_descs()[unsafe_offset=cid].flags & COMP_FLAGS_REPLACED) == 0:
                    kinds[offered] = UInt8(kind)
                    offered += 1
            var takes_role = mask256.has(3) and not shows_roles(state, eid)  # A role only finds what is drawn.
            var mh = min(ih * Float32(offered + (3 if takes_role else 2)) + th.pad_xs * 2.0, state.ui_ctx.fb_height - 16.0)
            var mx = rect.x + (rect.w - mw) * 0.5
            var my = min(add_r.y1() + 4.0, max(state.ui_ctx.fb_height - mh - 8.0, Float32(8.0)))
            var mr = UiRect(mx, my, mw, mh)
            ui_panel(state.ui_ctx, mr, th.bg_overlay, th.border, th.radius_md, th.border_px, th.shadow_px)
            _ = ui_scroll_begin(state.ui_ctx, ui_id("attach_scroll"), mr, state.inspector_input.add_scroll, 0.0, th.pad_xs)
            for i in range(offered):
                var kind = UInt32(kinds[i])
                var item = ui_next_rect(state.ui_ctx, 0.0, ih)
                var cid = attachment_id(state.ecs, eid, cids, kind)
                var picked = ui_context_menu_item(
                    state.ui_ctx, ui_id_u64(ui_id("attach"), UInt64(kind)), item,
                    String("Point light") if kind == 1 else inspector_section_title(cid, cids), String(""), _comp_icon(cid, cids),
                )
                if project_component(state.ecs, cids, cid):
                    var name = LabelText[32]()
                    name.length = ecs_get_comp_name(state.ecs.raw(), cid, name.buffer(), 31)
                    ui_label_span(state.ui_ctx, item.inset_xy(2 * th.pad_sm + th.font_md, 0), name.span())
                if picked:
                    var c = EditorCommand.make(CMD_ATTACH_SCENE_COMP, CMD_SRC_HUMAN)
                    c.entity_id = eid
                    c.arg0 = kind
                    _ = editor_dispatch_command(state, frame, c, alloc_fn, free_fn)
                    state.add_comp_open = 0
            if takes_role and ui_context_menu_item(
                state.ui_ctx, ui_id("ac_role"), ui_next_rect(state.ui_ctx, 0.0, ih), String("Role"), String(""), ICON_KEYS,
            ):
                state.inspector_input.role_open = True
                state.add_comp_open = 0
                state.layout_dirty = 1
            var has_vel = mask256.has(1)
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_vel"), ui_next_rect(state.ui_ctx, 0.0, ih), String("Remove Velocity") if has_vel else String("Velocity"), String(""), ICON_VELOCITY):
                var vcmd = EditorCommand.make(CMD_TOGGLE_VELOCITY, CMD_SRC_HUMAN); vcmd.entity_id = eid
                _ = editor_dispatch_command(state, frame, vcmd, alloc_fn, free_fn); state.add_comp_open = 0
            var has_data = mask256.has(7)
            if ui_context_menu_item(state.ui_ctx, ui_id("ac_data"), ui_next_rect(state.ui_ctx, 0.0, ih), String("Remove Custom Data") if has_data else String("Custom Data"), String(""), ICON_GPU_SLOT):
                var dcmd = EditorCommand.make(CMD_TOGGLE_DATA, CMD_SRC_HUMAN); dcmd.entity_id = eid
                _ = editor_dispatch_command(state, frame, dcmd, alloc_fn, free_fn); state.add_comp_open = 0
            ui_scroll_end(state.ui_ctx, state.inspector_input.add_scroll)
            if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and not mr.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y):
                state.add_comp_open = 0
                state.layout_dirty = 1
            ui_overlay_end(state.ui_ctx)

    else:
        ui_label(state.ui_ctx, ui_next_rect(state.ui_ctx, 0.0, 24.0), String("No entity selected"), state.ui_ctx.theme.text_muted)

    # Skeletal Animation & Morph Targets Card (bilingual CMD_SET_ANIM)
    var pose = skin_runtime_pose(state.skin, eid) if eid != INVALID_ENTITY else -1
    if state.skin.slot_count > 0 and pose < 0 and mask256.has(cids.animator_cid):
        ui_label(state.ui_ctx, ui_next_rect(state.ui_ctx, 0.0, th.scaled(24.0)), String("This object has no pose of its own"), th.text_muted)
    elif state.skin.slot_count > 0:
        var clip_names: Array[StaticString, 16] = [
            "C0", "C1", "C2", "C3", "C4", "C5", "C6", "C7", "C8", "C9", "C10", "C11", "C12", "C13", "C14", "C15",
        ]
        var morph_names: Array[StaticString, SKIN_RUNTIME_MAX_MORPHS] = ["M0", "M1", "M2", "M3", "M4", "M5", "M6", "M7"]
        # The selected object if it has a pose, or else the driver of slot 0.
        var object = eid if pose >= 0 else INVALID_ENTITY
        var sl = skin_runtime_get_slot(state.skin, max(pose, 0))
        var n_clips = min(Int(sl.desc.clip_count), len(clip_names))
        var clip_rows = (n_clips + 3) // 4 if n_clips > 1 else 0
        var owner = eid if pose >= 0 else skin_runtime_owner(state.ecs, state.skin, 0)  # Without one, no object can hold weights or cues.
        var driven = owner != INVALID_ENTITY
        var n_morphs = min(Int(sl.desc.morph_target_count), SKIN_RUNTIME_MAX_MORPHS) if driven else 0
        var places = Array[AnimCue, SCENE_CUE_CAPACITY](fill=AnimCue(0, 0.0, 0, 0, 0.0))
        var track = skin_cue_track(state.ecs, owner, Span(places))
        var row_h = state.ui_ctx.theme.scaled(22.0)
        var card_h = state.ui_ctx.theme.scaled(56.0) + Float32(clip_rows + n_morphs) * (row_h + gap) + (anim_cues_card_extra_h(track.count, row_h, gap) if driven else Float32(0.0))
        var ar = ui_next_rect(state.ui_ctx, 0.0, card_h)
        ui_panel(state.ui_ctx, ar, state.ui_ctx.theme.bg_card, state.ui_ctx.theme.border_subtle, state.ui_ctx.theme.radius_md, 1)
        var ay = ar.y + state.ui_ctx.theme.scaled(5.0)
        var aw = max(ar.w - pad * 2.0, Float32(80.0))
        ui_label(state.ui_ctx, UiRect(ar.x + pad, ay, aw, state.ui_ctx.theme.scaled(16.0)), String("Animation & Morphs"), state.ui_ctx.theme.text_secondary, state.ui_ctx.theme.font_sm)
        ay += state.ui_ctx.theme.scaled(21.0)
        var play_w = state.ui_ctx.theme.scaled(58.0)
        if ui_button(state.ui_ctx, ui_id("anim_play"), UiRect(ar.x + pad, ay, play_w, row_h), String("Pause") if sl.playing != 0 else String("Play")):
            var ac = EditorCommand.make(CMD_SET_ANIM, CMD_SRC_HUMAN)
            ac.entity_id = object; ac.arg1 = 0; ac.f0 = Float32(0.0) if sl.playing != 0 else Float32(1.0)
            _ = editor_dispatch_command(state, frame, ac, alloc_fn, free_fn)
        var sp_v = sl.speed
        var sp_r = UiRect(ar.x + pad + play_w + gap, ay, max(aw - play_w - gap, Float32(44.0)), row_h)
        if _anim_scrubber(state, ui_id("anim_spd"), sp_r, String("x"), sp_v, 0.0, 3.0):
            var sc = EditorCommand.make(CMD_SET_ANIM, CMD_SRC_HUMAN)
            sc.entity_id = object; sc.arg1 = 2; sc.f0 = sp_v; sc.merge_key = ui_id_u64(ui_id("anim_spd"), object)
            _ = editor_dispatch_command(state, frame, sc, alloc_fn, free_fn)
        ay += row_h + gap
        if clip_rows > 0:
            var columns = min(n_clips, 4)
            var cw = (aw - gap * Float32(columns - 1)) / Float32(columns)
            for ci in range(n_clips):
                if ci > 0 and ci % 4 == 0: ay += row_h + gap
                var cr = UiRect(ar.x + pad + Float32(ci % 4) * (cw + gap), ay, cw, row_h)
                if ui_button(state.ui_ctx, ui_id_u64(ui_id("anim_c"), UInt64(ci)), cr, String(clip_names[ci]), sl.active_clip == UInt32(ci)):
                    var cc = EditorCommand.make(CMD_SET_ANIM, CMD_SRC_HUMAN)
                    cc.entity_id = object; cc.arg1 = 1; cc.f0 = Float32(ci); cc.f1 = Float32(0.25)
                    _ = editor_dispatch_command(state, frame, cc, alloc_fn, free_fn)
            ay += row_h + gap
        for mi in range(n_morphs):
            var mw = sl.morph[mi]
            if _anim_scrubber(state, ui_id_u64(ui_id("anim_m"), UInt64(mi)), UiRect(ar.x + pad, ay, aw, row_h), String(morph_names[mi]), mw, -2.0, 2.0):
                var mc = EditorCommand.make(CMD_SET_ANIM, CMD_SRC_HUMAN)
                mc.entity_id = object; mc.arg1 = 3; mc.f0 = Float32(mi); mc.f1 = mw
                mc.merge_key = ui_id_u64(ui_id_u64(ui_id("anim_m"), UInt64(mi)), object)
                _ = editor_dispatch_command(state, frame, mc, alloc_fn, free_fn)
            ay += row_h + gap
        if driven:
            var clock = skin_cue_clock(state.skin, max(pose, 0))
            var cue_cmd = anim_cues_draw_section(
                track, state.ui_ctx, state.inspector_input, 0, clock, UiRect(ar.x + pad, ay, aw, row_h), gap,
            )
            if cue_cmd:
                cue_cmd.value().entity_id = object
                _ = editor_dispatch_command(state, frame, cue_cmd.value(), alloc_fn, free_fn)

    if state.profiler_open == 0:
        ui_scroll_end(state.ui_ctx, state.insp_scroll)
        return

    # Live Sirius 32B RCPG + Planar ECS Telemetry Card
    var live_samples: UInt64 = 0
    var live_age: UInt64 = 0
    if frame.light_guides_ptr != 0:
        var cells = Pointer[LightGuideCell, ImmAnyOrigin](unsafe_from_address=Int(frame.light_guides_ptr))
        var probe = Int(entity_index(eid) & 3)
        live_samples = UInt64(cells[unsafe_offset=probe].sample_count)
        live_age = UInt64(cells[unsafe_offset=probe].frame_age)

    var tel_r = ui_next_rect(state.ui_ctx, 0.0, state.ui_ctx.theme.scaled(98.0))
    var tl_h = state.ui_ctx.theme.scaled(19.0)
    var ico_s = state.ui_ctx.theme.scaled(14.0)
    ui_panel(state.ui_ctx, tel_r, state.ui_ctx.theme.bg_card, state.ui_ctx.theme.border_subtle, state.ui_ctx.theme.radius_md, 1)
    var cl = state.ui_ctx.clip.current().intersect(tel_r)
    _ = ui_emit_icon_ctx(state.ui_ctx, tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(7.0), ico_s, ICON_SIRIUS, state.ui_ctx.theme.accent, cl)
    ui_label(state.ui_ctx, UiRect(tel_r.x + pad + ico_s + state.ui_ctx.theme.pad_xs, tel_r.y + state.ui_ctx.theme.scaled(5.0), tel_r.w - pad * 2.0 - ico_s - state.ui_ctx.theme.pad_xs, tl_h), String("Sirius GI & ECS"), state.ui_ctx.theme.text_secondary, state.ui_ctx.theme.font_sm)

    var line1 = LabelText[64]()
    line1.text("GI: "); line1.text("ON" if frame.sirius_guiding_enabled != 0 else "OFF")
    line1.text(" | SG "); line1.u64(UInt64(caps.subgroup_size))
    line1.text(" | SMP "); line1.u64(live_samples)
    line1.text(" | AGE "); line1.u64(live_age)
    ui_label_span(state.ui_ctx, UiRect(tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(28.0), tel_r.w - pad * 2.0, tl_h), line1.span(), state.ui_ctx.theme.text_secondary)

    var line2 = LabelText[64]()
    line2.text("ARCH "); line2.u64(UInt64(state.ecs.archetype_count()))
    line2.text(" | PROMO "); line2.u64(UInt64(state.ecs.raw().total_promotions))
    line2.text(" | FLUSH "); line2.u64(UInt64(state.ecs.raw().last_flushed_tiles))
    ui_label_span(state.ui_ctx, UiRect(tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(50.0), tel_r.w - pad * 2.0, tl_h), line2.span(), state.ui_ctx.theme.text_secondary)

    var line3 = LabelText[64]()
    line3.text("XFER: ")
    if (caps.transfer_caps & VK_CAP_UMA_COHERENT) != 0:
        line3.text("UMA ")
    if (caps.transfer_caps & VK_CAP_REBAR) != 0:
        line3.text("ReBAR ")
    if (caps.transfer_caps & VK_CAP_ASYNC_TRANSFER) != 0:
        line3.text("ASYNC")
    if caps.transfer_caps == 0:
        line3.text("STAGED")
    line3.text(" | RQ "); line3.u64(UInt64(caps.hw_ray_query))
    ui_label_span(state.ui_ctx, UiRect(tel_r.x + pad, tel_r.y + state.ui_ctx.theme.scaled(72.0), tel_r.w - pad * 2.0, tl_h), line3.span(), state.ui_ctx.theme.text_muted)

    _ = ui_next_rect(state.ui_ctx, 0.0, state.ui_ctx.theme.scaled(10.0))
    ui_scroll_end(state.ui_ctx, state.insp_scroll)
