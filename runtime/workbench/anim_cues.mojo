"""Timeline cue controls of the Inspector."""

from std.math import isfinite
from animation.cues import AnimCueTrack, CueKind
from ui.ui import UiContext, UiRect, ui_button, ui_id, ui_id_u64
from workbench.command_types import CMD_ANIM_CUE, CMD_SRC_HUMAN, EditorCommand
from workbench.state_fmt import LabelText, ui_label_span

comptime ANIM_CUE_UI_MAX_ROWS: Int = 3


def anim_cues_card_extra_h(count: Int, row_h: Float32, gap: Float32) -> Float32:
    """Height needed inside the Animation & Morphs card for the cue header and visible markers."""
    var rows = min(count, ANIM_CUE_UI_MAX_ROWS)
    return (row_h + gap) * Float32(1 + rows)


def _cue_kind_tag(kind_code: UInt32) -> StaticString:
    var k = CueKind.from_u32(kind_code)
    if k == CueKind.audio:
        return "aud"
    if k == CueKind.vfx:
        return "vfx"
    if k == CueKind.gameplay:
        return "gpy"
    return "cst"


def anim_cues_draw_section[o: MutOrigin, //](
    track: AnimCueTrack[o],
    mut ctx: UiContext,
    slot: Int,
    current_time_s: Float32,
    row_rect: UiRect,
    gap: Float32,
) -> Optional[EditorCommand]:
    """Draws compact timeline cue markers and returns a CMD_ANIM_CUE command if clicked."""
    var add_w = ctx.theme.scaled(46.0)
    var lbl_w = max(row_rect.w - add_w - gap, Float32(36.0))
    var header = LabelText[64]()
    header.text("Cues: ")
    header.u64(UInt64(track.count))
    ui_label_span(ctx, UiRect(row_rect.x, row_rect.y, lbl_w, row_rect.h), header.span(), ctx.theme.text_secondary, ctx.theme.font_sm)
    if ui_button(ctx, ui_id("anim_cue_add"), UiRect(row_rect.x + lbl_w + gap, row_rect.y, add_w, row_rect.h), String("+Cue")):
        var ac = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
        ac.arg0 = UInt32(slot)
        ac.arg1 = 0
        ac.f0 = current_time_s if isfinite(current_time_s) and current_time_s >= 0.0 else Float32(0.0)
        ac.f1 = Float32(CueKind.audio.to_u32())
        ac.merge_key = ui_id("cue_default")
        return ac
    var shown = min(track.count, ANIM_CUE_UI_MAX_ROWS)
    var rm_w = ctx.theme.scaled(24.0)
    var m_w = max(row_rect.w - rm_w - gap, Float32(36.0))
    var y = row_rect.y + row_rect.h + gap
    for i in range(shown):
        var cue = track.storage[i]
        var line = LabelText[64]()
        line.text(_cue_kind_tag(cue.kind))
        line.text(" t=")
        line.f32(cue.time_s, 2)
        line.text("s")
        ui_label_span(ctx, UiRect(row_rect.x, y, m_w, row_rect.h), line.span(), ctx.theme.text_primary, ctx.theme.font_sm)
        if ui_button(ctx, ui_id_u64(ui_id("anim_cue_rm"), UInt64(i)), UiRect(row_rect.x + m_w + gap, y, rm_w, row_rect.h), String("x")):
            var rc = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
            rc.arg0 = UInt32(slot)
            rc.arg1 = 1
            rc.f0 = Float32(i)
            return rc
        y += row_rect.h + gap
    return None
