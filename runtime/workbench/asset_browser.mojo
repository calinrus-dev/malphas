from std.memory import OpaquePointer
from std.math import cos, sin
from abi.host import AllocPagesFn, FrameState, FreePagesFn, GpuTelemetry, HostIoTable
from ecs.query import sincos_tile
from math.vec import TileF32
from renderer.planner import project_world_to_screen
from scene.scene_prefabs import (
    PREFAB_AMBER,
    PREFAB_CHROME_ORB,
    PREFAB_COLUMN,
    PREFAB_EMERALD,
    PREFAB_GOLD_ORB,
    PREFAB_LIGHT_CANOPY,
    PREFAB_MONOLITH,
    PREFAB_PEDESTAL,
    PREFAB_WALL_BACK,
    PREFAB_WALL_CRIMSON,
    PREFAB_WALL_TEAL,
)
from scene.scene_state import scene_state_get
from ui.ui import (
    ICON_CUBE,
    ICON_GRID,
    ICON_LIGHT,
    ICON_SPHERE,
    UI_BTN_LEFT,
    UI_KEY_ESC,
    UI_CURSOR_GRABBING,
    UI_CURSOR_POINTER,
    UIPrimitive,
    UiRect,
    rgba8,
    ui_button,
    ui_emit_icon_ctx,
    ui_hit_test,
    ui_id,
    ui_id_u64,
    ui_label,
    ui_measure_bytes_ctx,
    ui_text_input,
    ui_line_2d,
    ui_next_rect,
    ui_panel,
    ui_push_prim,
    ui_scroll_begin,
    ui_scroll_end,
    ui_toggle_pill,
)
from vfs.vfs import (
    MpakReader,
    MpakTocEntry,
    VFS_OK,
    mpak_entry_at,
    mpak_load_via_io,
    mpak_unload_io,
)
from workbench.commands import (
    CMD_FLAG_HAS_X,
    CMD_FLAG_HAS_Y,
    CMD_FLAG_HAS_Z,
    CMD_IMPORT_GLB,
    CMD_SPAWN,
    CMD_SRC_HUMAN,
    EditorCommand,
    editor_dispatch_command,
)
from workbench.state import (
    ASSET_FILTER_ALL,
    ASSET_FILTER_ARCH,
    ASSET_FILTER_GEOM,
    ASSET_FILTER_ORBS,
    VIEW_MODE_3D,
    EDITOR_MODE_EDIT,
    GIZMO_AXIS_NONE,
    EditorWorldState,
    ascii_contains_ci,
    editor_set_status,
    fmt_f32,
    fmt_str,
    fmt_u64,
    ui_label_bytes,
)

from workbench.glb_import import dropped_files
from workbench.asset_catalog import ASSET_CATALOG_COUNT, ASSET_FAVORITES, ASSET_RECENT

comptime MPAK_SCAN_MAX_BYTES: UInt64 = 64 * 1024 * 1024
comptime MPAK_KIND_MMESH: UInt32 = 1
comptime MPAK_KIND_MMAT: UInt32 = 2
comptime MPAK_KIND_MTEX: UInt32 = 4


@fieldwise_init
struct AssetCardSpec(Copyable, Movable):
    var prefab_id: UInt32
    var mesh_id: UInt32
    var category: UInt32
    var icon_id: UInt32
    var swatch_rgba: UInt32
    var name: String
    var detail: String


def _asset_card_spec(index: Int) -> AssetCardSpec:
    if index == 0:
        return AssetCardSpec(PREFAB_MONOLITH, 0, ASSET_FILTER_GEOM, ICON_CUBE, rgba8(84, 96, 114), String("Raven Monolith"), String("Mesh #0 | Titanium"))
    if index == 1:
        return AssetCardSpec(PREFAB_AMBER, 1, ASSET_FILTER_ORBS, ICON_SPHERE, rgba8(224, 158, 62), String("Armillary Gyro"), String("Mesh #1 | Brass"))
    if index == 2:
        return AssetCardSpec(PREFAB_EMERALD, 2, ASSET_FILTER_GEOM, ICON_CUBE, rgba8(28, 168, 118), String("Jade Toroid"), String("Mesh #2 | Jade"))
    if index == 3:
        return AssetCardSpec(PREFAB_COLUMN, 4, ASSET_FILTER_ARCH, ICON_CUBE, rgba8(92, 96, 106), String("Fluted Pilaster"), String("Mesh #4 | Basalt"))
    if index == 4:
        return AssetCardSpec(PREFAB_LIGHT_CANOPY, 5, ASSET_FILTER_ARCH, ICON_LIGHT, rgba8(248, 220, 174), String("Skylight Cove"), String("Mesh #5 | Cove"))
    if index == 5:
        return AssetCardSpec(PREFAB_CHROME_ORB, 9, ASSET_FILTER_ARCH, ICON_GRID, rgba8(24, 28, 36), String("Obsidian Basin"), String("Mesh #9 | Mirror"))
    if index == 6:
        return AssetCardSpec(PREFAB_GOLD_ORB, 10, ASSET_FILTER_ARCH, ICON_GRID, rgba8(218, 160, 68), String("Brass Inlays"), String("Mesh #10 | Brass"))
    if index == 7:
        return AssetCardSpec(PREFAB_PEDESTAL, 3, ASSET_FILTER_ARCH, ICON_GRID, rgba8(108, 112, 120), String("Sanctum Floor"), String("Mesh #3 | Basalt"))
    if index == 8:
        return AssetCardSpec(PREFAB_WALL_CRIMSON, 6, ASSET_FILTER_ARCH, ICON_GRID, rgba8(72, 76, 86), String("Brise-Soleil Wall"), String("Mesh #6 | Basalt"))
    if index == 9:
        return AssetCardSpec(PREFAB_WALL_TEAL, 7, ASSET_FILTER_ARCH, ICON_GRID, rgba8(214, 138, 64), String("Travertine Wall"), String("Mesh #7 | Ochre"))
    return AssetCardSpec(PREFAB_WALL_BACK, 8, ASSET_FILTER_ARCH, ICON_GRID, rgba8(34, 92, 76), String("Emerald Apse"), String("Mesh #8 | Bronze"))


def _copy_pak_name(mut state: EditorWorldState, s: StringSpan):
    var b = s.as_bytes()
    var n = min(len(b), 47)
    for i in range(n):
        state.pak_name_buf[i] = b[i]
    state.pak_name_buf[n] = 0
    state.pak_name_len = Int32(n)


def _try_scan_pak_path(
    mut state: EditorWorldState,
    io_tbl: HostIoTable,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    path_str: StringSpan,
    display_name: StringSpan,
) -> Bool:
    var pbuf = Array[UInt8, 96](fill=0)
    var pw = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(pbuf.unsafe_ptr()))
    var b = path_str.as_bytes()
    var n = min(len(b), 95)
    for i in range(n):
        pw[unsafe_offset=i] = b[i]
    pw[unsafe_offset=n] = 0
    var cptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(pbuf.unsafe_ptr()))

    # Probe exact file size first via non-null 0-cap read (returns -2 with *out_size = fsz)
    var fsz: UInt64 = 0
    var dummy: UInt8 = 0
    var probe_rc = io_tbl.read_file_fn(
        cptr,
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=dummy))),
        0,
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=fsz))),
    )
    _ = dummy
    if (probe_rc != 0 and probe_rc != -2) or fsz < 64 or fsz > MPAK_SCAN_MAX_BYTES:
        _ = pbuf.unsafe_ptr()
        return False

    var reader = MpakReader.empty()
    var alloc_ptr: UInt64 = 0
    var alloc_bytes: UInt64 = 0
    var rc = mpak_load_via_io(
        io_tbl.read_file_fn, alloc_fn, free_fn, cptr, fsz,
        reader, alloc_ptr, alloc_bytes,
    )
    _ = pbuf.unsafe_ptr()
    if rc != VFS_OK:
        return False

    var meshes: UInt32 = 0
    var texs: UInt32 = 0
    var mats: UInt32 = 0
    for i in range(Int(reader.entry_count)):
        var ent = MpakTocEntry.empty()
        if mpak_entry_at(reader, UInt32(i), ent) == VFS_OK:
            if ent.kind == MPAK_KIND_MMESH:
                meshes += 1
            elif ent.kind == MPAK_KIND_MTEX:
                texs += 1
            elif ent.kind == MPAK_KIND_MMAT:
                mats += 1

    state.pak_ok = 1
    state.pak_entry_count = reader.entry_count
    state.pak_mesh_count = meshes
    state.pak_tex_count = texs
    state.pak_mat_count = mats
    state.pak_total_bytes = reader.total_size
    _copy_pak_name(state, display_name)
    mpak_unload_io(free_fn, alloc_ptr, alloc_bytes)
    return True


def asset_browser_scan_pak(
    mut state: EditorWorldState,
    frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Inspects local MPAK0001 archives through malphas_vfs + HostIoTable (0 resident memory kept)."""
    state.asset_shelf.invalidate_names()
    state.pak_scanned = 1
    state.pak_ok = 0
    state.pak_entry_count = 0
    state.pak_mesh_count = 0
    state.pak_tex_count = 0
    state.pak_mat_count = 0
    state.pak_total_bytes = 0
    _copy_pak_name(state, "procedural-pool")

    if frame.io_table_ptr == 0:
        return
    var io_tbl = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]
    if _try_scan_pak_path(state, io_tbl, alloc_fn, free_fn, "build/assets/showcase.mpak", "build/assets/showcase.mpak"):
        return
    if _try_scan_pak_path(state, io_tbl, alloc_fn, free_fn, "assets/showcase.mpak", "assets/showcase.mpak"):
        return
    _ = _try_scan_pak_path(state, io_tbl, alloc_fn, free_fn, "showcase.mpak", "showcase.mpak")


def _spawn_asset_card(
    mut state: EditorWorldState,
    mut frame: FrameState,
    spec: AssetCardSpec,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Emits a bilingual CMD_SPAWN command placing the chosen asset near the viewport focus."""
    var seq = Float32(state.asset_spawn_seq)
    var ang = seq * Float32(1.18)
    var sc = sincos_tile(TileF32(ang, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    var ring = Float32(1.15) + Float32(Int(state.asset_spawn_seq) % 3) * Float32(0.45)
    var st = scene_state_get(state.ecs)
    var px = st.cam_target_x + sc[1][0] * ring
    var py = Float32(0.75) if spec.prefab_id != PREFAB_LIGHT_CANOPY else Float32(2.65)
    var pz = st.cam_target_z + sc[0][0] * ring
    state.asset_spawn_seq += 1

    var cmd = EditorCommand.make(CMD_SPAWN, CMD_SRC_HUMAN)
    cmd.arg0 = spec.prefab_id
    cmd.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z
    cmd.f0 = px
    cmd.f1 = py
    cmd.f2 = pz
    var res = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    if res.ok:
        state.asset_shelf.spawned(spec.prefab_id)
        editor_set_status(state, "Spawned asset from browser")


def asset_import_tick(mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    """Imports the files dropped on the window. They wait for playback and gizmo drags to end."""
    while state.mode == EDITOR_MODE_EDIT and state.gizmo_drag_axis == GIZMO_AXIS_NONE and dropped_files(frame) > 0:
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_IMPORT_GLB, CMD_SRC_HUMAN), alloc_fn, free_fn)


def draw_asset_browser_body(
    mut state: EditorWorldState,
    mut frame: FrameState,
    rect: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Renders the VFS .mpak summary ribbon, category filters, and 1-click spawn Asset Browser grid."""
    if rect.h <= 4.0 or rect.w <= 4.0:
        return
    if state.pak_scanned == 0:
        asset_browser_scan_pak(state, frame, alloc_fn, free_fn)

    var th = state.ui_ctx.theme
    var pad = th.pad_sm
    var bar_h = th.scaled(28.0)

    # 1. Sub-header ribbon: category filters (left) + live VFS .mpak & GPU pool info + Rescan button (right)
    var bar_r = UiRect(rect.x, rect.y, rect.w, bar_h)
    ui_panel(state.ui_ctx, bar_r, th.bg_header, 0, 0, 0)
    var fx = bar_r.x + th.pad_md
    var fy = bar_r.y + (bar_h - th.scaled(22.0)) * 0.5
    var fh = th.scaled(22.0)

    var show_shelf = rect.w >= th.scaled(720)
    var shelf_w = th.scaled(160) if show_shelf else Float32(0)
    if not show_shelf and state.asset_filter >= ASSET_FAVORITES:
        state.asset_filter = ASSET_FILTER_ALL
    var previous_filter = state.asset_filter
    var fw0 = th.scaled(54.0)
    if ui_toggle_pill(state.ui_ctx, ui_id("ab_f_all"), UiRect(fx, fy, fw0, fh), String("All"), state.asset_filter == ASSET_FILTER_ALL):
        state.asset_filter = ASSET_FILTER_ALL; state.layout_dirty = 1
    fx += fw0 + th.pad_xs
    var fw1 = th.scaled(72.0)
    if ui_toggle_pill(state.ui_ctx, ui_id("ab_f_geom"), UiRect(fx, fy, fw1, fh), String("Meshes"), state.asset_filter == ASSET_FILTER_GEOM):
        state.asset_filter = ASSET_FILTER_GEOM; state.layout_dirty = 1
    fx += fw1 + th.pad_xs
    var fw2 = th.scaled(58.0)
    if ui_toggle_pill(state.ui_ctx, ui_id("ab_f_orbs"), UiRect(fx, fy, fw2, fh), String("Orbs"), state.asset_filter == ASSET_FILTER_ORBS):
        state.asset_filter = ASSET_FILTER_ORBS; state.layout_dirty = 1
    fx += fw2 + th.pad_xs
    var fw3 = th.scaled(68.0)
    if ui_toggle_pill(state.ui_ctx, ui_id("ab_f_arch"), UiRect(fx, fy, fw3, fh), String("Studio"), state.asset_filter == ASSET_FILTER_ARCH):
        state.asset_filter = ASSET_FILTER_ARCH; state.layout_dirty = 1
    fx += fw3 + th.pad_md

    # Right-side Rescan VFS button
    var rescan_w = th.scaled(72.0)
    var rescan_r = UiRect(bar_r.x1() - th.pad_md - rescan_w, fy, rescan_w, fh)
    if ui_button(state.ui_ctx, ui_id("ab_rescan"), rescan_r, String("Rescan"), False):
        asset_browser_scan_pak(state, frame, alloc_fn, free_fn)
        editor_set_status(state, "Rescanned VFS .mpak archive" if state.pak_ok != 0 else "No .mpak found (procedural pool)")
        state.layout_dirty = 1

    # Keep search independent from the Scene panel and preserve original catalog indices.
    var search_w = min(th.scaled(240.0), max(rescan_r.x - fx - pad - th.scaled(120.0) - shelf_w, Float32(0)))
    var query = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.asset_search_buf)))
    if search_w >= th.scaled(96.0):
        var result = ui_text_input(
            state.ui_ctx, ui_id("asset_search"), UiRect(fx, fy, search_w, fh),
            query, state.asset_search_len, 64, String("Search assets"),
        )
        if result.changed or result.committed:
            state.asset_scroll.scroll_y = 0
            state.layout_dirty = 1
        fx += search_w + th.pad_xs
    if state.asset_search_len > 0 and fx + th.scaled(56.0) <= rescan_r.x:
        if ui_button(state.ui_ctx, ui_id("asset_clear"), UiRect(fx, fy, th.scaled(52.0), fh), String("Clear")):
            query[] = 0
            state.asset_search_len = 0
            state.asset_scroll.scroll_y = 0
            state.layout_dirty = 1
        fx += th.scaled(56.0)
    if show_shelf:
        if ui_toggle_pill(state.ui_ctx, ui_id("ab_f_pins"), UiRect(fx, fy, th.scaled(84), fh), String("Favorites"), state.asset_filter == ASSET_FAVORITES):
            state.asset_filter = ASSET_FAVORITES
        fx += th.scaled(88)
        if ui_toggle_pill(state.ui_ctx, ui_id("ab_f_recent"), UiRect(fx, fy, th.scaled(68), fh), String("Recent"), state.asset_filter == ASSET_RECENT):
            state.asset_filter = ASSET_RECENT
        fx += th.scaled(72)
    if previous_filter != state.asset_filter:
        state.layout_dirty = 1
        state.asset_scroll.scroll_y = 0

    # Filter by stable prefab identity. A search never changes the spawn target.
    var names = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.asset_shelf.names)))
    var vis_idx = Array[Int, ASSET_CATALOG_COUNT](fill=0)
    var vptr = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=Int(vis_idx.unsafe_ptr()))
    var vis_cnt = 0
    var recent = state.asset_filter == ASSET_RECENT
    for rank in range(8 if recent else ASSET_CATALOG_COUNT):
        var i = rank
        if recent:
            var id = state.asset_shelf.recent[rank]
            if id == 0:
                break
            for k in range(ASSET_CATALOG_COUNT):
                if _asset_card_spec(k).prefab_id == id:
                    i = k
                    break
        var sp = _asset_card_spec(i)
        if state.asset_filter == ASSET_FAVORITES:
            if not state.asset_shelf.favorite(sp.prefab_id):
                continue
        elif not recent and state.asset_filter != ASSET_FILTER_ALL and sp.category != state.asset_filter:
            continue
        if state.asset_search_len > 0:
            var slot = Int(sp.prefab_id) - 1
            var length = Int(state.asset_shelf.lengths[slot])
            var name = sp.name.as_bytes()
            var ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(names) + slot * 48 if length > 0 else Int(name.unsafe_ptr()))
            if not ascii_contains_ci(ptr, length if length > 0 else len(name),
                Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(query)), Int(state.asset_search_len)):
                continue
        vptr[unsafe_offset=vis_cnt] = i
        vis_cnt += 1

    if fx + th.scaled(60) < rescan_r.x:
        var count_buf = Array[UInt8, 24](fill=0)
        var cp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(count_buf.unsafe_ptr()))
        var cn = 0
        fmt_u64(cp, cn, 24, UInt64(vis_cnt))
        fmt_str(cp, cn, 24, " / ")
        fmt_u64(cp, cn, 24, UInt64(ASSET_CATALOG_COUNT))
        ui_label_bytes(state.ui_ctx, UiRect(fx, fy, th.scaled(56), fh),
                       Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(cp)), cn, th.text_secondary, th.font_sm, False, True)
        _ = count_buf.unsafe_ptr()
        fx += th.scaled(60)

    # Skip metadata that cannot fit to avoid truncating pack paths and counts.
    var info_w = rescan_r.x - fx - pad
    var ibuf = Array[UInt8, 128](fill=0)
    var ip = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ibuf.unsafe_ptr()))
    var in_len = 0
    if state.pak_ok != 0:
        fmt_str(ip, in_len, 128, "VFS MPAK0001 | ")
        var p_im = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.pak_name_buf)))
        var pn = Int(state.pak_name_len)
        for k in range(min(pn, 36)):
            if in_len < 128:
                ip[unsafe_offset=in_len] = p_im[unsafe_offset=k]
                in_len += 1
        fmt_str(ip, in_len, 128, " | ")
        fmt_u64(ip, in_len, 128, UInt64(state.pak_entry_count))
        fmt_str(ip, in_len, 128, " entries (")
        fmt_u64(ip, in_len, 128, UInt64(state.pak_mesh_count)); fmt_str(ip, in_len, 128, "m ")
        fmt_u64(ip, in_len, 128, UInt64(state.pak_tex_count)); fmt_str(ip, in_len, 128, "t) | ")
        fmt_f32(ip, in_len, 128, Float32(state.pak_total_bytes) / Float32(1024.0), 1)
        fmt_str(ip, in_len, 128, " KiB")
    else:
        fmt_str(ip, in_len, 128, "VFS | Built-in Procedural Pool")
    if frame.gpu_telemetry_ptr != 0:
        var gt = Pointer[GpuTelemetry, ImmAnyOrigin](unsafe_from_address=Int(frame.gpu_telemetry_ptr))[]
        if gt.mesh_count > 0:
            fmt_str(ip, in_len, 128, " | GPU ")
            fmt_u64(ip, in_len, 128, UInt64(gt.mesh_count)); fmt_str(ip, in_len, 128, "m ")
            fmt_u64(ip, in_len, 128, UInt64(gt.material_count)); fmt_str(ip, in_len, 128, "mat ")
            fmt_u64(ip, in_len, 128, UInt64(gt.pbr_tex_count)); fmt_str(ip, in_len, 128, "tex")
    var info = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ip))
    if ui_measure_bytes_ctx(state.ui_ctx, info, in_len, th.font_sm) <= info_w:
        ui_label_bytes(state.ui_ctx, UiRect(fx, bar_r.y, info_w, bar_h), info, in_len,
                       th.accent if state.pak_ok != 0 else th.text_muted, th.font_sm, True, False)
    _ = ibuf.unsafe_ptr()

    # 2. Scrollable responsive card grid
    var grid_vp = UiRect(rect.x, rect.y + bar_h, rect.w, max(rect.h - bar_h, Float32(0.0)))
    _ = ui_scroll_begin(state.ui_ctx, ui_id("asset_grid_scroll"), grid_vp, state.asset_scroll, pad, pad)

    var card_min_w = th.scaled(204.0)
    var card_h = th.scaled(58.0)
    var avail_w = max(grid_vp.w - pad * 2.0 - th.scaled(10.0), card_min_w)
    var cols = max(Int((avail_w + pad) / (card_min_w + pad)), 1)
    var card_w = (avail_w - pad * Float32(cols - 1)) / Float32(cols)

    if state.glb_imported and state.asset_filter == ASSET_FILTER_ALL and state.asset_search_len == 0:
        if ui_button(state.ui_ctx, ui_id("import_again"), ui_next_rect(state.ui_ctx, 0.0, th.row_height), String("Import the last .glb again")):
            var again = EditorCommand.make(CMD_IMPORT_GLB, CMD_SRC_HUMAN)
            again.arg0 = 1
            _ = editor_dispatch_command(state, frame, again, alloc_fn, free_fn)
    if vis_cnt == 0:
        var empty = ui_next_rect(state.ui_ctx, 0.0, card_h)
        ui_label(state.ui_ctx, empty, String("No matching assets"), th.text_secondary, th.font_md, False, True)

    var rows = (vis_cnt + cols - 1) // cols
    var cl_base = state.ui_ctx.clip.current()
    for row in range(rows):
        var row_r = ui_next_rect(state.ui_ctx, 0.0, card_h)
        for col in range(cols):
            var k = row * cols + col
            if k >= vis_cnt:
                break
            var idx = vptr[unsafe_offset=k]
            var spec = _asset_card_spec(idx)
            var cx = row_r.x + Float32(col) * (card_w + pad)
            var cr = UiRect(cx, row_r.y, card_w, card_h)
            var cid = ui_id_u64(UInt64(0xA55E7000 + idx), UInt64(spec.prefab_id))
            var pin = UiRect(cr.x1() - th.scaled(40), cr.y + th.pad_xs, th.scaled(36), th.scaled(22))
            var hov = ui_hit_test(state.ui_ctx, cr) and not pin.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y)
            var clicked = False
            if hov:
                state.ui_ctx.input.hot_id = cid
                state.ui_ctx.input.hover_consumed = True
                state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
                if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
                    state.ui_ctx.input.active_id = cid
                    state.asset_drag_active = 1
                    state.asset_drag_idx = Int32(idx)
                    state.layout_dirty = 1
            if state.ui_ctx.input.active_id == cid and state.ui_ctx.input.mouse_released(UI_BTN_LEFT):
                if hov:
                    clicked = True
                    state.asset_drag_active = 0
                    state.asset_drag_idx = -1
                state.ui_ctx.input.active_id = 0

            if state.ui_ctx.clip.rect_visible(cr):
                var is_act = state.ui_ctx.input.active_id == cid
                var bg = th.bg_active if is_act else (th.bg_hover if hov else th.bg_card)
                var bd = th.accent if hov else th.border
                ui_panel(state.ui_ctx, cr, bg, bd, th.radius_sm, th.border_px)

                # Recessed Obsidian thumbnail well + subtle material swatch dot
                var cl = cl_base.intersect(cr)
                var well_s = cr.h - th.scaled(12.0)
                var well_x = cr.x + th.scaled(6.0)
                var well_y = cr.y + (cr.h - well_s) * 0.5
                ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
                    well_x, well_y, well_x + well_s, well_y + well_s,
                    cl.x, cl.y, cl.x1(), cl.y1(), th.bg_input, th.border_subtle, th.radius_sm, 1,
                ))
                var isz = th.scaled(20.0)
                var ix = well_x + (well_s - isz) * 0.5
                var iy = well_y + (well_s - isz) * 0.5
                _ = ui_emit_icon_ctx(state.ui_ctx, ix, iy, isz, spec.icon_id, th.text_primary if hov else th.text_secondary, cl)
                var dot_s = th.scaled(7.0)
                ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(
                    well_x + well_s - dot_s - 3.0, well_y + 3.0,
                    well_x + well_s - 3.0, well_y + 3.0 + dot_s,
                    cl.x, cl.y, cl.x1(), cl.y1(), spec.swatch_rgba, 0, UInt8(4), 0,
                ))

                # Asset title & subtitle
                var tx = well_x + well_s + pad
                var tw = max(cr.x1() - tx - pad, Float32(20.0))
                var title_h = cr.h * Float32(0.52)
                var title = UiRect(tx, cr.y + th.scaled(4), max(pin.x - tx - th.pad_xs, Float32(0)), title_h)
                var slot = Int(spec.prefab_id) - 1
                var length = Int(state.asset_shelf.lengths[slot])
                if length > 0:
                    ui_label_bytes(state.ui_ctx, title, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(names) + slot * 48), length, th.text_primary, th.font_sm)
                else:
                    ui_label(state.ui_ctx, title, spec.name, th.text_primary, th.font_sm)
                ui_label(state.ui_ctx, UiRect(tx, cr.y + title_h, tw, cr.h - title_h - th.scaled(4.0)), String("Pack prefab") if length > 0 else spec.detail, th.text_muted, th.font_sm)
                if ui_toggle_pill(state.ui_ctx, ui_id_u64(cid, 1), pin, String("Pin"), state.asset_shelf.favorite(spec.prefab_id)):
                    state.asset_shelf.toggle(spec.prefab_id)
                    state.layout_dirty = 1

            if clicked:
                _spawn_asset_card(state, frame, spec, alloc_fn, free_fn)

    _ = vis_idx.unsafe_ptr()
    ui_scroll_end(state.ui_ctx, state.asset_scroll)


def _project_cursor_to_ground(
    state: EditorWorldState,
    vp: UiRect,
    mx: Float32,
    my: Float32,
    ground_y: Float32,
) -> Tuple[Float32, Float32, Float32]:
    """Unprojects cursor screen coordinate onto the horizontal placement plane y = ground_y."""
    var aspect = vp.w / max(vp.h, Float32(1.0))
    var ndc_x = ((mx - vp.x) / max(vp.w, Float32(1.0))) * Float32(2.0) - Float32(1.0)
    var ndc_y = Float32(1.0) - ((my - vp.y) / max(vp.h, Float32(1.0))) * Float32(2.0)
    if state.view_mode != VIEW_MODE_3D:
        var wx = state.ortho_pan_x + ndc_x * state.ortho_zoom * aspect
        var wy = state.ortho_pan_y + ndc_y * state.ortho_zoom
        return (wx, wy, Float32(0.0))

    var st = scene_state_get(state.ecs)
    var cy = cos(st.cam_yaw)
    var sy = sin(st.cam_yaw)
    var cp = cos(st.cam_pitch)
    var sp = sin(st.cam_pitch)
    var dist = max(st.cam_dist, Float32(0.5))
    var ex = st.cam_target_x + sy * cp * dist
    var ey = st.cam_target_y + sp * dist
    var ez = st.cam_target_z + cy * cp * dist

    # Camera orthonormal basis (matching build_orbit_camera_gpu)
    var fx = -sy * cp
    var fy = -sp
    var fz = -cy * cp
    var rx = cy
    var ry = Float32(0.0)
    var rz = -sy
    var ux = ry * fz - rz * fy
    var uy = rz * fx - rx * fz
    var uz = rx * fy - ry * fx

    var half_h = Float32(0.41421356237)  # tan(fov_y / 2), fov_y = 45 deg
    var half_w = half_h * aspect
    var dx = fx + rx * (ndc_x * half_w) + ux * (ndc_y * half_h)
    var dy = fy + ry * (ndc_x * half_w) + uy * (ndc_y * half_h)
    var dz = fz + rz * (ndc_x * half_w) + uz * (ndc_y * half_h)

    var t = Float32(5.0)
    if dy < Float32(-1e-4) or dy > Float32(1e-4):
        var t_hit = (ground_y - ey) / dy
        if t_hit > Float32(0.25) and t_hit < Float32(45.0) + dist:
            t = t_hit
    return (ex + dx * t, ground_y, ez + dz * t)


def asset_drag_interact_and_draw(
    mut state: EditorWorldState,
    mut frame: FrameState,
    vp: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Handles Asset Browser -> Viewport drag-and-drop with 3D ghost footprint preview & bilingual CMD_SPAWN."""
    if state.asset_drag_active == 0:
        return
    if state.ui_ctx.input.key_pressed(UI_KEY_ESC):
        state.ui_ctx.input.keyboard_consumed = True
        state.ui_ctx.input.active_id = 0
        state.asset_drag_active = 0
        state.asset_drag_idx = -1
        state.layout_dirty = 1
        return
    var idx = Int(state.asset_drag_idx)
    if idx < 0 or idx >= ASSET_CATALOG_COUNT:
        state.asset_drag_active = 0
        state.asset_drag_idx = -1
        return

    var spec = _asset_card_spec(idx)
    var mx = state.ui_ctx.input.mouse_x
    var my = state.ui_ctx.input.mouse_y
    var in_vp = vp.contains(mx, my)
    var gy = Float32(0.75) if spec.prefab_id != PREFAB_LIGHT_CANOPY else Float32(2.65)
    var pos = _project_cursor_to_ground(state, vp, mx, my, gy)
    state.asset_drag_wx = pos[0]
    state.asset_drag_wy = pos[1]
    state.asset_drag_wz = pos[2]
    state.ui_ctx.input.cursor_shape = UI_CURSOR_GRABBING

    if state.ui_ctx.input.mouse_released(UI_BTN_LEFT):
        state.asset_drag_active = 0
        state.asset_drag_idx = -1
        state.ui_ctx.input.active_id = 0
        if in_vp:
            var cmd = EditorCommand.make(CMD_SPAWN, CMD_SRC_HUMAN)
            cmd.arg0 = spec.prefab_id
            cmd.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z
            cmd.f0 = pos[0]
            cmd.f1 = pos[1]
            cmd.f2 = pos[2]
            var res = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
            if res.ok:
                state.asset_shelf.spawned(spec.prefab_id)
                editor_set_status(state, "Dropped asset into viewport")
            state.layout_dirty = 1
        return

    # Draw 3D wireframe placement ghost inside viewport + floating frosted cursor pill
    var th = state.ui_ctx.theme
    if in_vp:
        state.ui_ctx.clip.push(vp)
        var half = Float32(0.55)
        var c0 = project_world_to_screen(state.last_cam, pos[0] - half, Float32(0.02), pos[2] - half, vp.x, vp.y, vp.w, vp.h)
        var c1 = project_world_to_screen(state.last_cam, pos[0] + half, Float32(0.02), pos[2] - half, vp.x, vp.y, vp.w, vp.h)
        var c2 = project_world_to_screen(state.last_cam, pos[0] + half, Float32(0.02), pos[2] + half, vp.x, vp.y, vp.w, vp.h)
        var c3 = project_world_to_screen(state.last_cam, pos[0] - half, Float32(0.02), pos[2] + half, vp.x, vp.y, vp.w, vp.h)
        var cp = project_world_to_screen(state.last_cam, pos[0], Float32(0.02), pos[2], vp.x, vp.y, vp.w, vp.h)
        var ct = project_world_to_screen(state.last_cam, pos[0], pos[1] + Float32(0.65), pos[2], vp.x, vp.y, vp.w, vp.h)
        var gcol = th.accent
        if c0.visible and c1.visible and c2.visible and c3.visible:
            ui_line_2d(state.ui_ctx, c0.sx, c0.sy, c1.sx, c1.sy, UInt8(2), gcol)
            ui_line_2d(state.ui_ctx, c1.sx, c1.sy, c2.sx, c2.sy, UInt8(2), gcol)
            ui_line_2d(state.ui_ctx, c2.sx, c2.sy, c3.sx, c3.sy, UInt8(2), gcol)
            ui_line_2d(state.ui_ctx, c3.sx, c3.sy, c0.sx, c0.sy, UInt8(2), gcol)
        if cp.visible and ct.visible:
            ui_line_2d(state.ui_ctx, cp.sx, cp.sy, ct.sx, ct.sy, UInt8(2), gcol)
        state.ui_ctx.clip.pop()

    # Floating cursor drag badge (works across bottom drawer -> viewport boundary)
    var bw = th.scaled(192.0)
    var bh = th.scaled(28.0)
    var br = UiRect(mx + th.scaled(14.0), my - bh - th.scaled(6.0), bw, bh)
    ui_panel(state.ui_ctx, br, th.bg_overlay, th.accent if in_vp else th.border, th.radius_md, th.border_px, th.shadow_px)
    var cl_b = state.ui_ctx.clip.current().intersect(br)
    var isz = th.scaled(14.0)
    _ = ui_emit_icon_ctx(state.ui_ctx, br.x + th.pad_sm, br.y + (bh - isz) * 0.5, isz, spec.icon_id, th.accent, cl_b)
    var lbuf = Array[UInt8, 64](fill=0)
    var lp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(lbuf.unsafe_ptr()))
    var ln = 0
    if in_vp:
        fmt_str(lp, ln, 64, "Drop (")
        fmt_f32(lp, ln, 64, pos[0], 1); fmt_str(lp, ln, 64, ", ")
        fmt_f32(lp, ln, 64, pos[2], 1); fmt_str(lp, ln, 64, ")")
    else:
        fmt_str(lp, ln, 64, "Drag to Viewport...")
    ui_label_bytes(
        state.ui_ctx, UiRect(br.x + th.pad_sm + isz + th.pad_xs, br.y, bw - isz - th.pad_md * 2.0, bh),
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(lp)), ln, th.text_primary, th.font_sm * Float32(0.90),
    )
    _ = lbuf.unsafe_ptr()
