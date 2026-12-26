"""Upgrade the embedded fallback font from a validated baked atlas."""
from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from ecs.world_memory import free_pages
from ui.ui import UI_ATLAS_H, UI_ATLAS_W
from workbench.state import EditorWorldState
from workbench.state_fmt import LabelText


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
    var path = LabelText[96]()
    path.text(path_str)
    var fsz = io_tbl.file_size(path.ptr())
    if fsz < 416 + 256 * 256 or fsz > 32 * 1024 * 1024:
        return False

    var read_alloc = (fsz + 4095) & ~UInt64(4095)
    var rmem = alloc_fn(read_alloc, 64)
    if not rmem:
        return False
    var b = rmem.value().unsafe_bitcast[UInt8]()
    var got: UInt64 = 0
    var rd_rc = io_tbl.read_file(path.ptr(), Span(unsafe_ptr=b, length=Int(read_alloc)), got)
    if rd_rc != 0 or got < 416:
        free_fn(rmem.value(), read_alloc)
        return False

    var magic_ok = (
        b[unsafe_offset=0] == 77 and b[unsafe_offset=1] == 85
        and b[unsafe_offset=2] == 73 and b[unsafe_offset=3] == 65
        and b[unsafe_offset=4] == 48 and b[unsafe_offset=5] == 48
        and b[unsafe_offset=6] == 48 and b[unsafe_offset=7] == 49
    )
    var h32 = b.unsafe_offset(8).unsafe_bitcast[UInt32]()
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

    # Load exact proportional + tabular glyph advances from header offset 32 (96x f32)
    state.ui_ctx.font_metrics.load_baked(b.unsafe_offset(32).unsafe_bitcast[Float32]().as_imm())
    if is_r8:
        var src_r8 = b.unsafe_offset(416)
        var dst_u32 = dst_mem.value().unsafe_bitcast[UInt32]()
        for i in range(Int(px_count)):
            var v = UInt32(src_r8[unsafe_offset=i])
            dst_u32[unsafe_offset=i] = v | (v << 8) | (v << 16) | (v << 24)
    else:
        var qwords = Int((px_count * 4) >> 3)
        var src_q = b.unsafe_offset(416).unsafe_bitcast[UInt64]()
        var dst_q = dst_mem.value().unsafe_bitcast[UInt64]()
        for i in range(qwords):
            dst_q[unsafe_offset=i] = src_q[unsafe_offset=i]
    free_fn(rmem.value(), read_alloc)

    free_pages(free_fn, state.ui_atlas_ptr, state.ui_atlas_bytes)
    state.ui_atlas_ptr = UInt64(Int(dst_mem.value()))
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
    var table = frame.io_table()
    if not table:
        return
    ref io_tbl = table.value()
    if _try_load_baked_atlas_path(state, io_tbl, alloc_fn, free_fn, "deps/stolas/assets/ui_atlas.mui", out_w, out_h):
        return
    if _try_load_baked_atlas_path(state, io_tbl, alloc_fn, free_fn, "assets/ui_atlas.mui", out_w, out_h):
        return
    if _try_load_baked_atlas_path(state, io_tbl, alloc_fn, free_fn, "build/assets/ui_atlas.mui", out_w, out_h):
        return
    if _try_load_baked_atlas_path(state, io_tbl, alloc_fn, free_fn, "share/malphas/assets/ui_atlas.mui", out_w, out_h):
        return
    _ = _try_load_baked_atlas_path(state, io_tbl, alloc_fn, free_fn, "ui_atlas.mui", out_w, out_h)
