"""Upgrade the embedded fallback font from a validated baked atlas."""
from std.memory import OpaquePointer

from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from ui.ui import UI_ATLAS_H, UI_ATLAS_W
from workbench.state import EditorWorldState


def _try_load_baked_atlas_path(
    mut state: EditorWorldState,
    io_tbl: HostIoTable,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    path_str: StringSpan,
    mut out_w: UInt32,
    mut out_h: UInt32,
) -> Bool:
    """Loads a baked MUIA0001 1024x1024 SDF font + icon atlas via HostIoTable (zero leaks on fail)."""
    var pbuf = Array[UInt8, 96](fill=0)
    var pw = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(pbuf.unsafe_ptr()))
    var pb = path_str.as_bytes()
    var pn = min(len(pb), 95)
    for i in range(pn):
        pw[unsafe_offset=i] = pb[i]
    pw[unsafe_offset=pn] = 0
    var cptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(pbuf.unsafe_ptr()))

    var fsz: UInt64 = 0
    var dummy: UInt8 = 0
    var probe_rc = io_tbl.read_file_fn(
        cptr,
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=dummy))),
        0,
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=fsz))),
    )
    _ = dummy
    if (probe_rc != 0 and probe_rc != -2) or fsz < 416 + 256 * 256 or fsz > 32 * 1024 * 1024:
        _ = pbuf.unsafe_ptr()
        return False

    var read_alloc = (fsz + 4095) & ~UInt64(4095)
    var rmem = alloc_fn(read_alloc, 64)
    if not rmem:
        _ = pbuf.unsafe_ptr()
        return False
    var rbase = Int(rmem.value())
    var got: UInt64 = 0
    var rd_rc = io_tbl.read_file_fn(
        cptr,
        rmem.value(),
        read_alloc,
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=got))),
    )
    _ = pbuf.unsafe_ptr()
    if rd_rc != 0 or got < 416:
        free_fn(rmem.value(), read_alloc)
        return False

    var b = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=rbase)
    var magic_ok = (
        b[unsafe_offset=0] == 77 and b[unsafe_offset=1] == 85
        and b[unsafe_offset=2] == 73 and b[unsafe_offset=3] == 65
        and b[unsafe_offset=4] == 48 and b[unsafe_offset=5] == 48
        and b[unsafe_offset=6] == 48 and b[unsafe_offset=7] == 49
    )
    var h32 = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=rbase + 8)
    var ver = h32[unsafe_offset=0]
    var aw = h32[unsafe_offset=1]
    var ah = h32[unsafe_offset=2]
    var flags = h32[unsafe_offset=4]
    var px_count = UInt64(aw) * UInt64(ah)
    var is_r8 = (flags & 1) != 0
    var need_bytes = UInt64(416) + (px_count if is_r8 else px_count * 4)
    if not magic_ok or ver != 1 or aw < 256 or aw > 2048 or ah < 256 or ah > 2048 or got < need_bytes:
        free_fn(rmem.value(), read_alloc)
        return False

    var rgba_alloc = (px_count * 4 + 4095) & ~UInt64(4095)
    var dst_mem = alloc_fn(rgba_alloc, 64)
    if not dst_mem:
        free_fn(rmem.value(), read_alloc)
        return False
    var dbase = Int(dst_mem.value())

    # Load exact proportional + tabular glyph advances from header offset 32 (96x f32)
    state.ui_ctx.font_metrics.load_baked(Pointer[Float32, ImmAnyOrigin](unsafe_from_address=rbase + 32))
    if is_r8:
        var src_r8 = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=rbase + 416)
        var dst_u32 = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=dbase)
        for i in range(Int(px_count)):
            var v = UInt32(src_r8[unsafe_offset=i])
            dst_u32[unsafe_offset=i] = v | (v << 8) | (v << 16) | (v << 24)
    else:
        var qwords = Int((px_count * 4) >> 3)
        var src_q = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=rbase + 416)
        var dst_q = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=dbase)
        for i in range(qwords):
            dst_q[unsafe_offset=i] = src_q[unsafe_offset=i]
    free_fn(rmem.value(), read_alloc)

    if state.ui_atlas_ptr != 0 and state.ui_atlas_bytes > 0:
        free_fn(
            OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(state.ui_atlas_ptr)),
            state.ui_atlas_bytes,
        )
    state.ui_atlas_ptr = UInt64(dbase)
    state.ui_atlas_bytes = rgba_alloc
    out_w = aw
    out_h = ah
    return True


def _try_upgrade_baked_ui_atlas(
    mut state: EditorWorldState,
    frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    mut out_w: UInt32,
    mut out_h: UInt32,
):
    out_w = UInt32(UI_ATLAS_W)
    out_h = UInt32(UI_ATLAS_H)
    if frame.io_table_ptr == 0:
        return
    var io_tbl = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]
    if _try_load_baked_atlas_path(state, io_tbl, alloc_fn, free_fn, "deps/stolas/assets/ui_atlas.mui", out_w, out_h):
        return
    if _try_load_baked_atlas_path(state, io_tbl, alloc_fn, free_fn, "assets/ui_atlas.mui", out_w, out_h):
        return
    if _try_load_baked_atlas_path(state, io_tbl, alloc_fn, free_fn, "build/assets/ui_atlas.mui", out_w, out_h):
        return
    if _try_load_baked_atlas_path(state, io_tbl, alloc_fn, free_fn, "share/malphas/assets/ui_atlas.mui", out_w, out_h):
        return
    _ = _try_load_baked_atlas_path(state, io_tbl, alloc_fn, free_fn, "ui_atlas.mui", out_w, out_h)
