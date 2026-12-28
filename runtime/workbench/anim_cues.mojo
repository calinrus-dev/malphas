"""PAL-backed timeline cue authoring bank and inspector controls."""

from std.math import isfinite
from std.sys import size_of
from std.utils import StaticTuple
from abi.host import AllocPagesFn, FreePagesFn
from anim_runtime.skin_cues import SLOT_CUE_CAPACITY, SlotCues
from anim_runtime.skin_runtime import SKIN_RUNTIME_MAX_SLOTS
from animation.cues import AnimCue, AnimCueTrack, CueKind
from ui.ui import UiContext, UiRect, ui_button, ui_id, ui_id_u64
from workbench.command_types import CMD_ANIM_CUE, CMD_SRC_HUMAN, EditorCommand
from workbench.state_fmt import LabelText, ui_label_span
from ecs.world_memory import free_pages

comptime ANIM_CUE_MAX_SLOTS: Int = SKIN_RUNTIME_MAX_SLOTS
comptime ANIM_CUE_MAX_PER_SLOT: Int = SLOT_CUE_CAPACITY
comptime ANIM_CUE_BANK_BYTES: UInt64 = 16384  # 16 slots * 32 cues * 24 B = 12,288 B, rounded to 4 pages.
comptime ANIM_CUE_UI_MAX_ROWS: Int = 3


struct AnimCueBank(Copyable, Movable):
    """Lazily allocated PAL-backed cue tracks per skin slot, retained outside SceneDocument."""

    var ptr: UInt64
    var cap: UInt64
    var counts: StaticTuple[UInt16, ANIM_CUE_MAX_SLOTS]

    def __init__(out self):
        comptime assert size_of[AnimCue]() == 24, "AnimCue must be 24 bytes"
        comptime assert UInt64(ANIM_CUE_MAX_SLOTS * ANIM_CUE_MAX_PER_SLOT * 24) <= ANIM_CUE_BANK_BYTES
        self.ptr = 0
        self.cap = 0
        self.counts = StaticTuple[UInt16, ANIM_CUE_MAX_SLOTS](fill=0)

    def ensure(mut self, alloc_fn: AllocPagesFn) -> Bool:
        if self.ptr != 0:
            return True
        var mem = alloc_fn(ANIM_CUE_BANK_BYTES, 64)
        if not mem:
            return False
        self.ptr = UInt64(Int(mem.value()))
        self.cap = ANIM_CUE_BANK_BYTES
        return True

    def release(mut self, free_fn: FreePagesFn):
        free_pages(free_fn, self.ptr, self.cap)
        self.ptr = 0
        self.cap = 0
        self.counts = StaticTuple[UInt16, ANIM_CUE_MAX_SLOTS](fill=0)

    @always_inline
    def slot_count(self, slot: Int) -> Int:
        if slot < 0 or slot >= ANIM_CUE_MAX_SLOTS:
            return 0
        return Int(self.counts[slot])

    def _slot_span(self, slot: Int) -> Span[AnimCue, MutUntrackedOrigin]:
        var bank = Pointer[AnimCue, MutUntrackedOrigin](unsafe_from_address=Int(self.ptr))
        return Span(unsafe_ptr=bank.unsafe_offset(slot * ANIM_CUE_MAX_PER_SLOT), length=ANIM_CUE_MAX_PER_SLOT)

    def clear_slot(mut self, slot: Int):
        if slot < 0 or slot >= ANIM_CUE_MAX_SLOTS:
            return
        self.counts[slot] = 0

    def add(mut self, alloc_fn: AllocPagesFn, slot: Int, cue: AnimCue) -> Bool:
        if slot < 0 or slot >= ANIM_CUE_MAX_SLOTS:
            return False
        if not isfinite(cue.time_s) or cue.time_s < 0.0:
            return False
        if Int(self.counts[slot]) >= ANIM_CUE_MAX_PER_SLOT:
            return False
        if not self.ensure(alloc_fn):
            return False
        var span = self._slot_span(slot)
        var track = AnimCueTrack(span)
        track.count = Int(self.counts[slot])
        if not track.insert(cue):
            return False
        self.counts[slot] = UInt16(track.count)
        return True

    def remove_at(mut self, slot: Int, index: Int) -> Bool:
        if self.ptr == 0 or slot < 0 or slot >= ANIM_CUE_MAX_SLOTS:
            return False
        var count = Int(self.counts[slot])
        if index < 0 or index >= count:
            return False
        var span = self._slot_span(slot)
        for i in range(index, count - 1):
            span[i] = span[i + 1]
        self.counts[slot] = UInt16(count - 1)
        return True

    def get(self, slot: Int, index: Int) -> AnimCue:
        if self.ptr == 0 or slot < 0 or slot >= ANIM_CUE_MAX_SLOTS:
            return AnimCue(0, 0.0, 0, 0, 0.0)
        if index < 0 or index >= Int(self.counts[slot]):
            return AnimCue(0, 0.0, 0, 0, 0.0)
        return self._slot_span(slot)[index]

    def view(self) -> SlotCues:
        """The cues for `sim_tick`, valid until the bank is released."""
        var cues = SlotCues()
        if self.ptr != 0:
            cues.cues = self._slot_span(0).unsafe_ptr()
            cues.counts = self.counts
        return cues^


def anim_cues_card_extra_h(bank: AnimCueBank, slot: Int, row_h: Float32, gap: Float32) -> Float32:
    """Height needed inside the Animation & Morphs card for the cue header and visible markers."""
    var rows = min(bank.slot_count(slot), ANIM_CUE_UI_MAX_ROWS)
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


def anim_cues_draw_section(
    bank: AnimCueBank,
    mut ctx: UiContext,
    slot: Int,
    current_time_s: Float32,
    row_rect: UiRect,
    gap: Float32,
) -> Optional[EditorCommand]:
    """Draws compact timeline cue markers and returns a CMD_ANIM_CUE command if clicked."""
    var count = bank.slot_count(slot)
    var add_w = ctx.theme.scaled(46.0)
    var lbl_w = max(row_rect.w - add_w - gap, Float32(36.0))
    var header = LabelText[64]()
    header.text("Cues: ")
    header.u64(UInt64(count))
    ui_label_span(ctx, UiRect(row_rect.x, row_rect.y, lbl_w, row_rect.h), header.span(), ctx.theme.text_secondary, ctx.theme.font_sm)
    if ui_button(ctx, ui_id("anim_cue_add"), UiRect(row_rect.x + lbl_w + gap, row_rect.y, add_w, row_rect.h), String("+Cue")):
        var ac = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
        ac.arg0 = UInt32(slot)
        ac.arg1 = 0
        ac.f0 = current_time_s if isfinite(current_time_s) and current_time_s >= 0.0 else Float32(0.0)
        ac.f1 = Float32(CueKind.audio.to_u32())
        ac.merge_key = ui_id("cue_default")
        return ac
    var shown = min(count, ANIM_CUE_UI_MAX_ROWS)
    var rm_w = ctx.theme.scaled(24.0)
    var m_w = max(row_rect.w - rm_w - gap, Float32(36.0))
    var y = row_rect.y + row_rect.h + gap
    for i in range(shown):
        var cue = bank.get(slot, i)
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
