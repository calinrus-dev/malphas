"""Freestanding Workbench workspace persistence: dock layout (.malphas/layout.cfg) and recovery copies."""

from std.benchmark import keep
from std.memory import OpaquePointer, bitcast
from std.utils import StaticTuple
from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from ui.ui import ACCENT_COUNT, ui_set_theme
from workbench.recovery import recovery_tick
from workbench.state import BOTTOM_TAB_CONSOLE, EditorWorldState

comptime WORKSPACE_LAYOUT_MAGIC: UInt32 = 0x3159414C  # "LAY1" little-endian
comptime WORKSPACE_LAYOUT_VERSION: UInt32 = 1
comptime WORKSPACE_LAYOUT_BYTES: Int = 64
comptime WORKSPACE_LAYOUT_SAVE_DEBOUNCE_S: Float32 = 1.0


@always_inline
def _f32_finite(x: Float32) -> Bool:
    return x == x and (x - x) == Float32(0.0)


@always_inline
def _wr_u32(buf: Pointer[UInt8, MutUntrackedOrigin], off: Int, v: UInt32):
    buf[unsafe_offset=off + 0] = UInt8(v & 0xFF)
    buf[unsafe_offset=off + 1] = UInt8((v >> 8) & 0xFF)
    buf[unsafe_offset=off + 2] = UInt8((v >> 16) & 0xFF)
    buf[unsafe_offset=off + 3] = UInt8((v >> 24) & 0xFF)


@always_inline
def _rd_u32(buf: Pointer[UInt8, ImmAnyOrigin], off: Int) -> UInt32:
    return (
        UInt32(buf[unsafe_offset=off + 0])
        | (UInt32(buf[unsafe_offset=off + 1]) << 8)
        | (UInt32(buf[unsafe_offset=off + 2]) << 16)
        | (UInt32(buf[unsafe_offset=off + 3]) << 24)
    )


@always_inline
def _wr_f32(buf: Pointer[UInt8, MutUntrackedOrigin], off: Int, v: Float32):
    _wr_u32(buf, off, bitcast[DType.uint32, 1](v))


@always_inline
def _rd_f32(buf: Pointer[UInt8, ImmAnyOrigin], off: Int) -> Float32:
    return bitcast[DType.float32, 1](_rd_u32(buf, off))


def _fnv1a_bytes(buf: Pointer[UInt8, ImmAnyOrigin], n: Int) -> UInt64:
    var h: UInt64 = 0xCBF29CE484222325
    for i in range(n):
        h ^= UInt64(buf[unsafe_offset=i])
        h *= 0x100000001B3
    return h


def _saved_accent(state: EditorWorldState) -> UInt32:
    """A chosen colour, which carries opaque alpha, or the number of a preset."""
    return state.custom_accent_rgba if state.custom_accent_rgba != 0 else state.ui_ctx.theme.accent_id


def workbench_layout_hash(state: EditorWorldState) -> UInt64:
    """Deterministic hash of the persisted dock geometry, panel visibility and theme."""
    var h: UInt64 = 0xCBF29CE484222325
    var vals = StaticTuple[UInt32, 12](
        bitcast[DType.uint32, 1](state.left_w),
        bitcast[DType.uint32, 1](state.right_w),
        bitcast[DType.uint32, 1](state.ai.panel_w),
        bitcast[DType.uint32, 1](state.console_h),
        bitcast[DType.uint32, 1](state.bottom_h),
        state.left_collapsed,
        state.right_collapsed,
        state.ai.open,
        state.console_open,
        state.bottom_tab,
        UInt32(1) if state.ui_ctx.theme.is_light else UInt32(0),
        _saved_accent(state),
    )
    for i in range(12):
        h ^= UInt64(vals[i])
        h *= 0x100000001B3
    return h


def workbench_layout_save(state: EditorWorldState, frame: FrameState) -> Bool:
    """Atomically persists dock layout & theme preference to `.malphas/layout.cfg` via HostIoTable."""
    if frame.io_table_ptr == 0:
        return False
    var io = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]
    var write_fn = io.write_file_fn
    if Int(Pointer(to=write_fn).unsafe_bitcast[UInt64]()[]) == 0:
        return False

    var buf = Array[UInt8, WORKSPACE_LAYOUT_BYTES](fill=0)
    var wp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    _wr_u32(wp, 0, WORKSPACE_LAYOUT_MAGIC)
    _wr_u32(wp, 4, WORKSPACE_LAYOUT_VERSION)
    _wr_f32(wp, 8, state.left_w)
    _wr_f32(wp, 12, state.right_w)
    _wr_f32(wp, 16, state.ai.panel_w)
    _wr_f32(wp, 20, state.console_h)
    _wr_f32(wp, 24, state.bottom_h)
    _wr_u32(wp, 28, state.left_collapsed)
    _wr_u32(wp, 32, state.right_collapsed)
    _wr_u32(wp, 36, state.ai.open)
    _wr_u32(wp, 40, state.console_open)
    _wr_u32(wp, 44, state.bottom_tab)
    _wr_u32(wp, 48, UInt32(1) if state.ui_ctx.theme.is_light else UInt32(0))
    _wr_u32(wp, 52, _saved_accent(state))
    var csum = _fnv1a_bytes(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(wp)), 56)
    _wr_u32(wp, 56, UInt32(csum & 0xFFFFFFFF))
    _wr_u32(wp, 60, UInt32((csum >> 32) & 0xFFFFFFFF))

    var path = StaticString(".malphas/layout.cfg\0")
    var rc = write_fn(
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path.unsafe_ptr())),
        OpaquePointer[ImmAnyOrigin](unsafe_from_address=Int(wp)),
        UInt64(WORKSPACE_LAYOUT_BYTES),
        0,
    )
    keep(buf)
    return rc == 0


def workbench_layout_load(mut state: EditorWorldState, frame: FrameState) -> Bool:
    """Loads and validates persisted dock layout from `.malphas/layout.cfg` (rejects corrupt/NaN)."""
    if frame.io_table_ptr == 0:
        return False
    var io = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]
    var read_fn = io.read_file_fn
    if Int(Pointer(to=read_fn).unsafe_bitcast[UInt64]()[]) == 0:
        return False

    var buf = Array[UInt8, WORKSPACE_LAYOUT_BYTES](fill=0)
    var rp = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var out_sz: UInt64 = 0
    var path = StaticString(".malphas/layout.cfg\0")
    var rc = read_fn(
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path.unsafe_ptr())),
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr())),
        UInt64(WORKSPACE_LAYOUT_BYTES),
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=out_sz))),
    )
    keep(out_sz)
    if rc != 0 or out_sz != UInt64(WORKSPACE_LAYOUT_BYTES):
        keep(buf)
        return False
    if _rd_u32(rp, 0) != WORKSPACE_LAYOUT_MAGIC or _rd_u32(rp, 4) != WORKSPACE_LAYOUT_VERSION:
        keep(buf)
        return False
    var expect = _fnv1a_bytes(rp, 56)
    var got = UInt64(_rd_u32(rp, 56)) | (UInt64(_rd_u32(rp, 60)) << 32)
    if expect != got:
        keep(buf)
        return False

    var lw = _rd_f32(rp, 8)
    var rw = _rd_f32(rp, 12)
    var aw = _rd_f32(rp, 16)
    var ch = _rd_f32(rp, 20)
    var bh = _rd_f32(rp, 24)
    if not (_f32_finite(lw) and _f32_finite(rw) and _f32_finite(aw) and _f32_finite(ch) and _f32_finite(bh)):
        keep(buf)
        return False

    # compute_dock_layout limits the panels to a share of the window.
    state.left_w = max(lw, Float32(180.0))
    state.right_w = max(rw, Float32(220.0))
    state.ai.panel_w = max(aw, Float32(260.0))
    state.console_h = min(max(ch, Float32(100.0)), Float32(520.0))
    state.bottom_h = min(max(bh, Float32(24.0)), Float32(96.0))
    state.left_collapsed = 1 if _rd_u32(rp, 28) != 0 else 0
    state.right_collapsed = 1 if _rd_u32(rp, 32) != 0 else 0
    state.ai.open = 1 if _rd_u32(rp, 36) != 0 else 0
    state.console_open = 1 if _rd_u32(rp, 40) != 0 else 0
    var bt = _rd_u32(rp, 44)
    state.bottom_tab = bt if bt <= 2 else BOTTOM_TAB_CONSOLE
    var is_light = _rd_u32(rp, 48) != 0
    var accent = _rd_u32(rp, 52)
    state.custom_accent_rgba = accent if accent >= ACCENT_COUNT else UInt32(0)
    ui_set_theme(state.ui_ctx, is_light, accent if accent < ACCENT_COUNT else UInt32(0), state.custom_accent_rgba)
    state.layout_dirty = 1
    keep(buf)
    return True


def workbench_layout_flush(mut state: EditorWorldState, frame: FrameState):
    """Saves a changed layout now."""
    var now = workbench_layout_hash(state)
    if now != state.layout_last_hash:
        _ = workbench_layout_save(state, frame)
        state.layout_last_hash = now
    state.layout_save_timer_s = 0.0


def workbench_workspace_tick(
    mut state: EditorWorldState,
    frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Per-frame workspace persistence: one-shot layout restore, debounced layout save, and recovery copies."""
    if frame.io_table_ptr == 0:
        return
    if state.workspace_loaded == 0:
        _ = workbench_layout_load(state, frame)
        state.layout_last_hash = workbench_layout_hash(state)
        state.workspace_loaded = 1
        return

    var dt = frame.dt_seconds if (_f32_finite(frame.dt_seconds) and frame.dt_seconds > Float32(0.0)) else Float32(0.0)
    if dt > Float32(0.25):
        dt = Float32(0.25)

    if workbench_layout_hash(state) != state.layout_last_hash:
        state.layout_save_timer_s += dt
        if state.layout_save_timer_s >= WORKSPACE_LAYOUT_SAVE_DEBOUNCE_S:
            workbench_layout_flush(state, frame)
    else:
        state.layout_save_timer_s = 0.0

    _ = recovery_tick(state, frame, alloc_fn, free_fn)
