"""Timeline cue controls of the Inspector."""

from std.math import isfinite
from animation.cues import AnimCueTrack, CueKind
from scene.scene_animation import cue_tag
from ui.ui import UiContext, UiRect, ui_button, ui_id, ui_id_u64
from workbench.command_types import CMD_ANIM_CUE, CMD_SRC_HUMAN, EditorCommand
from workbench.inspector_input import InspectorInput
from workbench.state_fmt import LabelText, text_span, ui_label_span, ui_text_field

comptime ANIM_CUE_UI_MAX_ROWS: Int = 3


def anim_cues_card_extra_h(count: Int, row_h: Float32, gap: Float32) -> Float32:
    """Height needed inside the Animation & Morphs card for the cue header, the name field and visible markers."""
    var rows = min(count, ANIM_CUE_UI_MAX_ROWS)
    return (row_h + gap) * Float32(2 + rows)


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
    mut input: InspectorInput,
    slot: Int,
    clock: Tuple[UInt32, Float32],
    row_rect: UiRect,
    gap: Float32,
) -> Optional[EditorCommand]:
    """Draws compact timeline cue markers and returns a CMD_ANIM_CUE command if clicked. A new one belongs to the clip of `clock`."""
    var y = row_rect.y + row_rect.h + gap
    # Before the button, as a click on it ends the edit of the name.
    var field = ui_id("anim_cue_name")
    if ui_text_field(
        ctx, field, UiRect(row_rect.x, y, row_rect.w, row_rect.h), input.cue, input.cue_length, String("Name of a custom cue"),
    ).editing:
        input.text_owner = field
    y += row_rect.h + gap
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
        ac.f0 = clock[1] if isfinite(clock[1]) and clock[1] >= 0.0 else Float32(0.0)
        ac.f4 = Float32(clock[0]) + 1.0
        ac.f1 = Float32(CueKind.audio.to_u32())
        ac.merge_key = cue_tag("cue_default")
        if input.cue_length > 0:
            ac.f1 = Float32(CueKind.custom.to_u32())
            ac.merge_key = cue_tag(StringSpan(unsafe_from_utf8=text_span(input.cue, Int(input.cue_length))))
        return ac
    var shown = min(track.count, ANIM_CUE_UI_MAX_ROWS)
    var rm_w = ctx.theme.scaled(24.0)
    var m_w = max(row_rect.w - rm_w - gap, Float32(36.0))
    for i in range(shown):
        var cue = track.storage[i]
        var line = LabelText[64]()
        if cue.clip == 0:
            line.text("all")
        else:
            line.text("C"); line.u64(UInt64(cue.clip - 1))
        line.text(" ")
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
