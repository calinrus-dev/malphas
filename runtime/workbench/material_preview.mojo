"""Inspect a mesh's actual material under a fixed light and inspect its texture channels."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import entity_index
from ecs.slab import COL_PACKED_META, slab_col_u32, unpack_material_id
from ui.ui import (
    UIPrimitive, UiRect, ui_button, ui_id, ui_id_u64, ui_label, ui_next_rect, ui_panel, ui_push_prim,
)
from workbench.commands import CMD_SET_MATERIAL_PREVIEW, EditorCommand, editor_dispatch_command
from workbench.mesh_sources import object_mesh
from workbench.state import EditorWorldState


enum SurfaceSample(TrivialRegisterPassable, Equatable):
    """Decoded `EditorWorldState.material_preview`. Commands and the sample shader keep the integer."""

    case studio
    case albedo
    case normal
    case roughness

    @staticmethod
    def from_u32(raw: UInt32) -> Self:
        match raw:
            case 1: return SurfaceSample.albedo
            case 2: return SurfaceSample.normal
            case 3: return SurfaceSample.roughness
            case _: return SurfaceSample.studio

    def to_u32(self) -> UInt32:
        match self:
            case SurfaceSample.studio: return 0
            case SurfaceSample.albedo: return 1
            case SurfaceSample.normal: return 2
            case SurfaceSample.roughness: return 3

    def label(self) -> String:
        match self:
            case SurfaceSample.studio: return String("Studio")
            case SurfaceSample.albedo: return String("Albedo")
            case SurfaceSample.normal: return String("Normal")
            case SurfaceSample.roughness: return String("Roughness")


def _sample(mut state: EditorWorldState, rect: UiRect, entity: UInt32, material: UInt32, mode: SurfaceSample):
    var clip = state.ui_ctx.clip.current().intersect(rect)
    if clip.w <= 0 or clip.h <= 0:
        return
    var item = UIPrimitive.panel_clipped(
        rect.x, rect.y, rect.x1(), rect.y1(), clip.x, clip.y, clip.x1(), clip.y1(), material, 0, 0, 0,
    )
    item.kind = 128
    item.glyph_or_tex_id = entity
    item.fg_rgba8 = mode.to_u32()
    ui_push_prim(state.ui_ctx, item)


def draw_material_preview(
    mut state: EditorWorldState, mut frame: FrameState, eid: UInt64, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    if object_mesh(state.ecs, eid) < 0:
        return
    var entity = entity_index(eid)
    var rec = state.ecs.entities()[unsafe_offset=Int(entity)]
    var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
    var material = unpack_material_id(meta)
    var th = state.ui_ctx.theme
    var gap = th.pad_xs
    var h = th.scaled(26)
    var area = ui_next_rect(state.ui_ctx, 0, h * 4 + gap * 3)
    var side = min(area.h, max(area.w * 0.43, Float32(0)))
    var box = UiRect(area.x, area.y, side, area.h)
    ui_panel(state.ui_ctx, box, th.bg_input, th.border_subtle, th.radius_md, th.border_px)
    var size = max(side - gap * 3, Float32(1))
    var sample = UiRect(box.x + (side - size) / 2, box.y + (box.h - size) / 2, size, size)
    var current = SurfaceSample.from_u32(state.material_preview)
    _sample(state, sample, entity, material, current)
    var x = box.x1() + th.pad_sm
    for i in range(4):
        var mode = SurfaceSample.from_u32(UInt32(i))
        var active = current == mode
        var control = UiRect(x, area.y + Float32(i) * (h + gap), max(area.x1() - x, Float32(0)), h)
        if ui_button(state.ui_ctx, ui_id_u64(ui_id("surface_sample"), UInt64(i)), control, String(""), active):
            var cmd = EditorCommand.make(CMD_SET_MATERIAL_PREVIEW)
            cmd.arg0 = mode.to_u32()
            _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
        var icon = UiRect(x + gap, control.y + gap, h - gap * 2, h - gap * 2)
        _sample(state, icon, entity, material, mode)
        var tx = icon.x1() + th.pad_sm
        var color = th.text_on_accent if active else th.text_primary
        ui_label(state.ui_ctx, UiRect(tx, control.y, max(control.x1() - tx, Float32(0)), h), mode.label(), color, th.font_sm)
