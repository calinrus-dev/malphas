"""PAL-backed timeline cue authoring bank, pre-wrap playback step hook, and inspector controls."""

from std.math import isfinite
from std.sys import size_of
from std.utils import StaticTuple
from abi.host import AllocPagesFn, FrameState, FreePagesFn, ParticleEmitter, host_emit_particles
from anim_runtime.skin_anim_graph import skin_get_clip_desc
from anim_runtime.skin_runtime import (
    SKIN_RUNTIME_MAX_SLOTS, SkinRuntime, skin_runtime_can_tick, skin_runtime_fsm_trigger, skin_runtime_get_slot,
    skin_runtime_owner, skin_runtime_slot_fsm_clock, skin_runtime_tick,
)
from animation.cues import AnimCue, AnimCueTrack, CueKind, collect_cues_in_step
from animation.curves import WRAP_CLAMP, WRAP_LOOP, CurveWrap
from audio import MalphasAudioWorld, audio_play_foley, foley_kind_from_u32
from ecs import World
from ecs.archetype import INVALID_ENTITY
from ecs.world import ecs_get_telemetry
from math.vec import Vec3f
from ui.ui import UiContext, UiRect, ui_button, ui_id, ui_id_u64
from workbench.command_types import CMD_ANIM_CUE, CMD_SRC_HUMAN, EditorCommand
from workbench.state_fmt import LabelText, ui_label_span
from ecs.world_memory import free_pages

comptime ANIM_CUE_MAX_SLOTS: Int = SKIN_RUNTIME_MAX_SLOTS
comptime ANIM_CUE_MAX_PER_SLOT: Int = 32
comptime ANIM_CUE_STEP_OUT_CAP: Int = 8
comptime ANIM_CUE_BANK_BYTES: UInt64 = 16384  # 16 slots * 32 cues * 24 B = 12,288 B, rounded to 4 pages.
comptime ANIM_CUE_UI_MAX_ROWS: Int = 3


struct AnimCueBank(Copyable, Movable):
    """Lazily allocated PAL-backed cue tracks per skin slot, retained outside SceneDocument."""

    var ptr: UInt64
    var cap: UInt64
    var counts: StaticTuple[UInt16, ANIM_CUE_MAX_SLOTS]
    var last_fired_count: UInt32
    var last_fired_kind: UInt32
    var last_fired_hash: UInt64
    var last_fired_time_s: Float32

    def __init__(out self):
        comptime assert size_of[AnimCue]() == 24, "AnimCue must be 24 bytes"
        comptime assert UInt64(ANIM_CUE_MAX_SLOTS * ANIM_CUE_MAX_PER_SLOT * 24) <= ANIM_CUE_BANK_BYTES
        self.ptr = 0
        self.cap = 0
        self.counts = StaticTuple[UInt16, ANIM_CUE_MAX_SLOTS](fill=0)
        self.last_fired_count = 0
        self.last_fired_kind = 0
        self.last_fired_hash = 0
        self.last_fired_time_s = 0.0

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
        self.last_fired_count = 0
        self.last_fired_kind = 0
        self.last_fired_hash = 0
        self.last_fired_time_s = 0.0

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

    def step_slot[oo: MutOrigin](
        mut self,
        slot: Int,
        prev_t: Float32,
        curr_t: Float32,
        duration: Float32,
        wrap: CurveWrap,
        out_cues: Span[AnimCue, oo],
    ) -> Int:
        if self.ptr == 0 or slot < 0 or slot >= ANIM_CUE_MAX_SLOTS:
            return 0
        var count = Int(self.counts[slot])
        if count <= 0:
            return 0
        var span = self._slot_span(slot)
        var track = AnimCueTrack(span)
        track.count = count
        var fired = collect_cues_in_step(track, prev_t, curr_t, duration, wrap, out_cues)
        self.last_fired_count = UInt32(fired)
        if fired > 0:
            var last = out_cues[fired - 1]
            self.last_fired_hash = last.tag_hash
            self.last_fired_kind = last.kind
            self.last_fired_time_s = last.time_s
        return fired


def _cue_place(world: World, slot: Int, listener: Vec3f) -> Vec3f:
    """Where the entity that drives `slot` stands. The effects of a skin without one go to the listener."""
    var owner = skin_runtime_owner(world.raw(), slot)
    if owner == INVALID_ENTITY:
        return listener
    var pose = ecs_get_telemetry(world.raw(), owner)
    return Vec3f(pose.world_x, pose.world_y, pose.world_z)


def _fire_cue(
    cue: AnimCue, slot: Int, at: Vec3f, mut skin: SkinRuntime, mut audio: MalphasAudioWorld, frame: FrameState,
):
    """Acts on a crossed cue at `at`. The cues of the Inspector have no payload, so 0 stands for a plain footstep."""
    match CueKind.from_u32(cue.kind):
        case CueKind.audio:  # Kind of foley, intensity
            var level = min(cue.payload_f32, Float32(1.0)) if cue.payload_f32 > 0.0 else Float32(1.0)
            _ = audio_play_foley(audio, foley_kind_from_u32(cue.payload_u32), at, level, UInt32(frame.frame_index))
        case CueKind.vfx:  # Particles, m/s
            var count = cue.payload_u32 if cue.payload_u32 != 0 else UInt32(60)
            var speed = cue.payload_f32 if cue.payload_f32 > 0.0 else Float32(1.1)
            var dust = ParticleEmitter(
                at.x, at.y, at.z, 0.2, 0.0, 1.0, 0.0, speed, 0.9, 0.75, 0.55, 0.018,
                0.75, 0.5, 3.0, 1.2, 0.4, at.y, 0.02, count,
            )
            var gpu = frame.gpu_telemetry()
            _ = host_emit_particles(gpu.value().swarm_table_ptr if gpu else 0, dust)
        case CueKind.gameplay:  # Trigger of the state machine of the slot
            skin_runtime_fsm_trigger(skin, slot, cue.payload_u32)
        case CueKind.custom:
            pass  # Its tag is for the code of a project, which has no way to read it yet.


def anim_cues_tick_with_skin(
    mut bank: AnimCueBank,
    mut skin: SkinRuntime,
    mut audio: MalphasAudioWorld,
    world: World,
    frame: FrameState,
    dt: Float32,
    in_play: Bool,
) -> Int:
    """Ticks SkinRuntime while evaluating authored cues against pre-wrap playback times. Crossed cues act only in Play."""
    if bank.ptr == 0 or not skin_runtime_can_tick(skin, frame):
        return skin_runtime_tick(skin, frame, dt)
    var armed = StaticTuple[UInt8, ANIM_CUE_MAX_SLOTS](fill=0)
    var prev_t = StaticTuple[Float32, ANIM_CUE_MAX_SLOTS](fill=0.0)
    var speeds = StaticTuple[Float32, ANIM_CUE_MAX_SLOTS](fill=0.0)
    var durs = StaticTuple[Float32, ANIM_CUE_MAX_SLOTS](fill=0.0)
    var loops = StaticTuple[UInt8, ANIM_CUE_MAX_SLOTS](fill=0)
    var sc = min(Int(skin.slot_count), ANIM_CUE_MAX_SLOTS)
    for i in range(sc):
        if bank.slot_count(i) <= 0:
            continue
        var sl = skin_runtime_get_slot(skin, i)
        if sl.valid != 0 and sl.playing != 0 and sl.skel.bone_count > 0:
            var fsm_t = Float32(0.0)
            var fsm_clip: UInt32 = 0
            var fsm_speed = Float32(1.0)
            var fsm_loop = False
            if skin_runtime_slot_fsm_clock(skin, i, fsm_t, fsm_clip, fsm_speed, fsm_loop):
                var clip = skin_get_clip_desc(sl.desc, fsm_clip)
                armed[i] = 1
                prev_t[i] = fsm_t
                speeds[i] = sl.speed * fsm_speed
                durs[i] = clip.duration
                loops[i] = UInt8(1) if fsm_loop else UInt8(0)
            else:
                var clip = skin_get_clip_desc(sl.desc, sl.active_clip)
                armed[i] = 1
                prev_t[i] = sl.time_s
                speeds[i] = sl.speed
                durs[i] = clip.duration
                loops[i] = UInt8(1) if clip.looping != 0 else UInt8(0)
    var animated = skin_runtime_tick(skin, frame, dt)
    var out_buf = Array[AnimCue, ANIM_CUE_STEP_OUT_CAP](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    var out_span = Span(out_buf)
    for i in range(sc):
        if armed[i] == 0:
            continue
        var wrap = WRAP_LOOP if loops[i] != 0 else WRAP_CLAMP
        var fired = bank.step_slot(i, prev_t[i], prev_t[i] + dt * speeds[i], durs[i], wrap, out_span)
        if in_play and fired > 0:
            var at = _cue_place(world, i, audio.listener)
            for cue in out_span[:fired]:
                _fire_cue(cue, i, at, skin, audio, frame)
    return animated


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
    if bank.last_fired_count > 0:
        header.text("  last ")
        header.f32(bank.last_fired_time_s, 2)
        header.text("s")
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
