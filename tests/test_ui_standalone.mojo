from std.utils import StaticTuple
from std.ffi import external_call
from std.testing import assert_almost_equal, assert_equal, assert_true, TestSuite
from ui.ui import (
    UI_KIND_RECT_SDF, UI_KIND_GLYPH_MTSDF, UI_KIND_VIEWPORT_HOLE,
    UI_KIND_LINE_SDF, UI_KIND_IMAGE_TEX, UI_FLAG_CLIP_ACTIVE,
    UIPrimitive, rgba8, f32_to_fp16, fp16_to_f32, pack_fp16x2,
    UI_ATLAS_W, UI_ATLAS_H, UI_ATLAS_CELL, UI_ATLAS_BYTES,
    ICON_PLAY, ICON_PAUSE, ICON_STEP, ICON_UNDO, ICON_REDO, ICON_SAVE,
    ICON_LOAD, ICON_PLUS, ICON_TRASH, ICON_CARET_RIGHT, ICON_CARET_DOWN,
    ICON_SIRIUS, ICON_EYE, ICON_CUBE, ICON_GIZMO_MOVE, ICON_SEARCH,
    ICON_SOLID, ICON_CHECK, ICON_LAST, ICON_THEME_SUN,
    ICON_AI_SPARK, ICON_MAXIMIZE, ICON_CLOSE,
    ACCENT_COBALT, ACCENT_SAGE, ACCENT_COUNT, UiTheme, ui_set_theme, ui_tooltip,
    ui_parse_hex_color, ui_format_hex_color, ui_hsv_to_rgba8, ui_rgba8_to_hsv,
    UiColorPickerState, ui_color_picker, ui_segmented_3,
    ui_build_embedded_sdf_atlas, ui_glyph_uv_fp16, ui_measure_text_px,
    UI_EVENT_POINTER_MOV, UI_EVENT_POINTER_BTN, UI_EVENT_KEY,
    UI_EVENT_TEXT_CHAR, UI_EVENT_POINTER_SCROLL,
    UI_KEY_ESC, UI_KEY_ENTER, UI_KEY_BACKSPACE, UI_MOD_SHIFT,
    UI_BTN_LEFT, UI_BTN_RIGHT, UI_BTN_RELEASE_BIT, UI_CURSOR_RESIZE_EW,
    UiInputEvent, UiRect, UiScrollState, UiContext,
    ui_id, ui_split_h, ui_split_v, ui_ctx_init, ui_ctx_destroy,
    ui_begin_frame, ui_end_frame, ui_overlay_begin, ui_overlay_end,
    ui_begin_col, ui_begin_row, ui_end_container, ui_next_rect,
    ui_scroll_begin, ui_scroll_end,
    ui_panel, ui_label, ui_button, ui_icon_button, ui_toggle_pill,
    ui_splitter, ui_float_scrubber, ui_vec3_row, ui_checkbox,
    ui_text_input, ui_tree_row, ui_tab_bar, ui_context_menu_item, ui_line_2d,
    verify_all_ui_layouts,
    ui_format_f32_into, ui_parse_f32_bytes,
)


# --- Exact PAL alloc/free leak tracker ---
def _env_key() -> List[UInt8]:
    var k = List[UInt8](capacity=20)
    var s = String("MALPHAS_UI_TRACK")
    var b = s.as_bytes()
    for i in range(len(b)):
        k.append(b[i])
    k.append(0)
    return k^


def _tracker_addr() -> Int:
    var key = _env_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    var val_addr = external_call["getenv", Int](kp)
    _ = key[0]
    if val_addr == 0:
        return 0
    var val = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=val_addr)
    var addr: UInt64 = 0
    var i = 0
    while True:
        var ch = val[unsafe_offset=i]
        if ch == 0:
            break
        addr = addr * 10 + UInt64(ch - 48)
        i += 1
    return Int(addr)


def _tracker_begin() -> Pointer[UInt64, MutUntrackedOrigin]:
    var blk_addr = external_call["aligned_alloc", Int](UInt64(64), UInt64(64))
    var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=blk_addr)
    for i in range(8):
        blk[unsafe_offset=i] = 0
    var addr = UInt64(Int(blk))
    var buf = List[UInt8](capacity=32)
    var rev = List[UInt8](capacity=32)
    for _ in range(32):
        buf.append(0)
        rev.append(0)
    var n = 0
    var tmp = addr
    while tmp > 0:
        rev[n] = UInt8(48 + (tmp % 10))
        tmp //= 10
        n += 1
    for i in range(n):
        buf[i] = rev[n - 1 - i]
    buf[n] = 0
    var key = _env_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    var vp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    _ = external_call["setenv", Int32](kp, vp, Int32(1))
    _ = key[0]
    _ = buf[0]
    return blk


def _tracker_end(blk: Pointer[UInt64, MutUntrackedOrigin]):
    var key = _env_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    _ = external_call["unsetenv", Int32](kp)
    _ = key[0]
    external_call["free", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(blk)))


def _mock_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var align = UInt64(align_bytes) if align_bytes >= 64 else UInt64(64)
    var rounded = ((size_bytes + align - 1) // align) * align
    var p = external_call["aligned_alloc", Int](align, rounded)
    if p == 0:
        return None
    var tr = _tracker_addr()
    if tr != 0:
        var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
        blk[unsafe_offset=0] += 1
        blk[unsafe_offset=2] += size_bytes
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def _mock_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C"):
    var tr = _tracker_addr()
    if tr != 0:
        var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
        blk[unsafe_offset=1] += 1
        blk[unsafe_offset=3] += size_bytes
    external_call["free", NoneType](ptr)


def _check_sdf_cell(atlas: List[UInt8], cell_idx: Int) raises:
    var cx = cell_idx & 15
    var cy = cell_idx >> 4
    var min_v: Int = 255
    var max_v: Int = 0
    var mid_count: Int = 0
    var inside_count: Int = 0
    for ly in range(UI_ATLAS_CELL):
        for lx in range(UI_ATLAS_CELL):
            var off = ((cy * UI_ATLAS_CELL + ly) * UI_ATLAS_W + (cx * UI_ATLAS_CELL + lx)) * 4
            var r = Int(atlas[off])
            var g = Int(atlas[off + 1])
            var b = Int(atlas[off + 2])
            var a = Int(atlas[off + 3])
            # R=G=B=A invariant for median(r,g,b) MTSDF/SDF shader compatibility
            assert_equal(r, g)
            assert_equal(r, b)
            assert_equal(r, a)
            if r < min_v:
                min_v = r
            if r > max_v:
                max_v = r
            if r > 128:
                inside_count += 1
            if r > 10 and r < 245:
                mid_count += 1
    assert_true(min_v < 80)
    assert_true(max_v > 128)  # thin 1.5px strokes may straddle texel centers
    assert_true(inside_count >= 4)
    assert_true(mid_count >= 8)


def test_layouts_fp16_and_embedded_sdf_atlas() raises:
    verify_all_ui_layouts()
    assert_equal(rgba8(0x11, 0x22, 0x33, 0x44), UInt32(0x11223344))
    assert_almost_equal(fp16_to_f32(f32_to_fp16(0.5)), Float32(0.5), atol=1e-3)
    assert_almost_equal(fp16_to_f32(f32_to_fp16(0.125)), Float32(0.125), atol=1e-3)
    var packed = pack_fp16x2(0.25, 0.75)
    assert_almost_equal(fp16_to_f32(UInt16(packed & 0xFFFF)), Float32(0.25), atol=1e-3)
    assert_almost_equal(fp16_to_f32(UInt16((packed >> 16) & 0xFFFF)), Float32(0.75), atol=1e-3)

    var atlas = List[UInt8](capacity=UI_ATLAS_BYTES)
    for _ in range(UI_ATLAS_BYTES):
        atlas.append(0)
    var ap = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(atlas.unsafe_ptr()))
    assert_equal(ui_build_embedded_sdf_atlas(ap, UI_ATLAS_W, UI_ATLAS_H), 0)

    # Space (cell 0) must be all zero; ICON_SOLID must be all 255
    for ly in range(16):
        for lx in range(16):
            assert_equal(atlas[(ly * UI_ATLAS_W + lx) * 4], UInt8(0))
    var sx = Int(ICON_SOLID) & 15
    var sy = Int(ICON_SOLID) >> 4
    assert_equal(atlas[((sy * UI_ATLAS_CELL + UI_ATLAS_CELL // 2) * UI_ATLAS_W + (sx * UI_ATLAS_CELL + UI_ATLAS_CELL // 2)) * 4], UInt8(255))

    # Required ASCII glyphs: 'A', '0', '+', '=', '(', ')', plus lowercase & punctuation
    _check_sdf_cell(atlas, 65 - 32)  # 'A'
    _check_sdf_cell(atlas, 48 - 32)  # '0'
    _check_sdf_cell(atlas, 43 - 32)  # '+'
    _check_sdf_cell(atlas, 61 - 32)  # '='
    _check_sdf_cell(atlas, 40 - 32)  # '('
    _check_sdf_cell(atlas, 41 - 32)  # ')'
    _check_sdf_cell(atlas, 103 - 32) # 'g'
    _check_sdf_cell(atlas, 47 - 32)  # '/'

    # All single-stroke editor icons (ICON_SOLID is a flat fill)
    for icon in range(Int(ICON_PLAY), Int(ICON_LAST) + 1):
        if icon != Int(ICON_SOLID):
            _check_sdf_cell(atlas, icon)

    # Corner margin check on 'A' (no bleed to cell edge)
    var ax = (65 - 32) & 15
    var ay = (65 - 32) >> 4
    assert_true(Int(atlas[((ay * UI_ATLAS_CELL) * UI_ATLAS_W + (ax * UI_ATLAS_CELL)) * 4]) < 128)

    var uv_a = ui_glyph_uv_fp16(UInt32(65 - 32))
    assert_true(fp16_to_f32(uv_a[2]) > fp16_to_f32(uv_a[0]))
    assert_true(fp16_to_f32(uv_a[3]) > fp16_to_f32(uv_a[1]))
    assert_true(ui_measure_text_px(String("Malphas"), 14.0) > 50.0)


def test_layout_clip_culling_scroll_and_overlay() raises:
    var blk = _tracker_begin()
    var ctx = UiContext()
    assert_equal(ui_ctx_init(ctx, _mock_alloc, 512), 0)

    var prims = List[UIPrimitive](capacity=1024)
    for _ in range(1024):
        prims.append(UIPrimitive.panel(0, 0, 0, 0, 0, 0))
    var pp = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(prims.unsafe_ptr()))
    # Split arithmetic
    var sp_h = ui_split_h(UiRect(0.0, 0.0, 1000.0, 600.0), 250.0, 6.0)
    assert_almost_equal(sp_h.first.w, Float32(250.0), atol=1e-4)
    assert_almost_equal(sp_h.splitter.x, Float32(250.0), atol=1e-4)
    assert_almost_equal(sp_h.second.w, Float32(744.0), atol=1e-4)
    var sp_v = ui_split_v(UiRect(0.0, 0.0, 800.0, 400.0), 40.0, 4.0)
    assert_almost_equal(sp_v.second.h, Float32(356.0), atol=1e-4)

    # Frame 1: Clip culling + Scroll area + Deferred Z-Overlay ordering
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, None, 0, 1.0)
    ctx.clip.push(UiRect(10.0, 10.0, 100.0, 100.0))
    var before_culled = ctx.prim_count
    ui_panel(ctx, UiRect(300.0, 300.0, 50.0, 50.0))  # fully outside clip -> culled
    ui_label(ctx, UiRect(300.0, 300.0, 50.0, 20.0), String("HIDDEN"))
    ui_line_2d(ctx, 400.0, 400.0, 450.0, 450.0, 2, rgba8(255, 0, 0))
    assert_equal(ctx.prim_count, before_culled)

    # Emit overlay INSIDE tight clip; must escape parent clip and sort AFTER later base panels!
    ui_overlay_begin(ctx)
    ui_panel(ctx, UiRect(500.0, 500.0, 140.0, 60.0), rgba8(20, 24, 32), rgba8(80, 120, 200), 6, 1, 8)
    _ = ui_context_menu_item(ctx, ui_id(String("ctx_del")), UiRect(504.0, 504.0, 132.0, 24.0), String("Delete"), String("Del"), ICON_TRASH, True)
    ui_overlay_end(ctx)
    assert_true(ctx.overlay_count > 0)
    var saved_overlay_cnt = ctx.overlay_count
    ctx.clip.pop()

    # Emit normal panel AFTER overlay -> must still precede overlay in final buffer!
    ui_panel(ctx, UiRect(20.0, 20.0, 80.0, 80.0), rgba8(10, 20, 30), rgba8(40, 50, 60))
    var base_before_scroll = ctx.prim_count

    # Scroll area with 30 items inside 100px tall viewport -> offscreen rows culled
    var scroll = UiScrollState.init()
    var vp = UiRect(10.0, 120.0, 220.0, 100.0)
    _ = ui_scroll_begin(ctx, ui_id(String("scroll_list")), vp, scroll, 2.0, 4.0)
    for _ in range(30):
        var rr = ui_next_rect(ctx, 0.0, 24.0)
        ui_panel(ctx, rr, rgba8(30, 35, 45), rgba8(50, 55, 65))
    ui_scroll_end(ctx, scroll)
    assert_true(scroll.content_height > 700.0)
    var emitted_scroll_prims = ctx.prim_count - base_before_scroll
    assert_true(emitted_scroll_prims < 12)  # ~4-5 visible rows + 2 scrollbar prims (NOT 30!)

    var total = Int(ui_end_frame(ctx))
    assert_equal(total, ctx.prim_count)
    # First overlay prim sits at total - saved_overlay_cnt and is unclipped (x0 == 500, clip_x1 == 1280)
    var first_ov = prims[total - saved_overlay_cnt]
    assert_almost_equal(first_ov.x0, Float32(500.0), atol=1e-3)
    assert_almost_equal(first_ov.clip_x1, Float32(1280.0), atol=1e-3)

    # Frame 2: Mouse wheel scrolls downward cleanly
    var evs = List[UiInputEvent](capacity=2)
    evs.append(UiInputEvent(UI_EVENT_POINTER_MOV, 0, 50.0, 160.0))
    evs.append(UiInputEvent(UI_EVENT_POINTER_SCROLL, 0, 0.0, -3.0))
    var ep = Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr()))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, ep, 2, 1.1)
    _ = ui_scroll_begin(ctx, ui_id(String("scroll_list")), vp, scroll, 2.0, 4.0)
    for _ in range(30):
        var rr = ui_next_rect(ctx, 0.0, 24.0)
        ui_panel(ctx, rr)
    ui_scroll_end(ctx, scroll)
    _ = ui_end_frame(ctx)
    assert_true(scroll.scroll_y > 50.0)

    ui_ctx_destroy(ctx, _mock_free)
    assert_equal(blk[unsafe_offset=0], blk[unsafe_offset=1])
    assert_equal(blk[unsafe_offset=2], blk[unsafe_offset=3])
    _ = prims[0]
    _ = evs[0]
    _tracker_end(blk)


def test_splitter_scrubber_text_edit_and_widgets() raises:
    var blk = _tracker_begin()
    var ctx = UiContext()
    assert_equal(ui_ctx_init(ctx, _mock_alloc, 512), 0)

    var prims = List[UIPrimitive](capacity=1024)
    for _ in range(1024):
        prims.append(UIPrimitive.panel(0, 0, 0, 0, 0, 0))
    var pp = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(prims.unsafe_ptr()))

    # 1. Splitter drag test across 3 frames
    var pane_w: Float32 = 260.0
    var split_id = ui_id(String("left_split"))
    var evs = List[UiInputEvent](capacity=16)

    # Frame A: press on splitter at x=262
    evs.clear()
    evs.append(UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT, 262.0, 200.0))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 0.1)
    _ = ui_splitter(ctx, split_id, UiRect(260.0, 0.0, 6.0, 720.0), True, pane_w, 180.0, 420.0)
    assert_equal(ctx.input.cursor_shape, UI_CURSOR_RESIZE_EW)
    _ = ui_end_frame(ctx)

    # Frame B: drag right by +60 px
    evs.clear()
    evs.append(UiInputEvent(UI_EVENT_POINTER_MOV, 0, 322.0, 200.0))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 0.12)
    assert_true(ui_splitter(ctx, split_id, UiRect(pane_w, 0.0, 6.0, 720.0), True, pane_w, 180.0, 420.0))
    assert_almost_equal(pane_w, Float32(320.0), atol=1e-3)
    _ = ui_end_frame(ctx)

    # Frame C: release
    evs.clear()
    evs.append(UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT | UI_BTN_RELEASE_BIT, 322.0, 200.0))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 0.14)
    _ = ui_splitter(ctx, split_id, UiRect(pane_w, 0.0, 6.0, 720.0), True, pane_w, 180.0, 420.0)
    _ = ui_end_frame(ctx)

    # 2. Float scrubber drag -> changed, release -> committed (Undo coalescing!)
    var val: Float32 = 1.0
    var sc_id = ui_id(String("pos_x"))
    var sc_rect = UiRect(100.0, 100.0, 90.0, 24.0)
    evs.clear()
    evs.append(UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT, 120.0, 112.0))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 1.0)
    var r1 = ui_float_scrubber(ctx, sc_id, sc_rect, String("X"), val, 0.05, -100.0, 100.0, ctx.theme.axis_x)
    assert_true(not r1.changed and not r1.committed)
    _ = ui_end_frame(ctx)

    evs.clear()
    evs.append(UiInputEvent(UI_EVENT_POINTER_MOV, 0, 160.0, 112.0))  # +40px * 0.05 = +2.0 -> 3.0
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 1.02)
    var r2 = ui_float_scrubber(ctx, sc_id, sc_rect, String("X"), val, 0.05, -100.0, 100.0, ctx.theme.axis_x)
    assert_true(r2.changed and not r2.committed)
    assert_almost_equal(val, Float32(3.0), atol=1e-4)
    _ = ui_end_frame(ctx)

    evs.clear()
    evs.append(UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT | UI_BTN_RELEASE_BIT, 160.0, 112.0))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 1.05)
    var r3 = ui_float_scrubber(ctx, sc_id, sc_rect, String("X"), val, 0.05, -100.0, 100.0, ctx.theme.axis_x)
    assert_true(r3.committed)
    _ = ui_end_frame(ctx)

    # 3. Float scrubber click-to-type numeric edit -> Enter commit
    evs.clear()
    evs.append(UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT, 120.0, 112.0))
    evs.append(UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT | UI_BTN_RELEASE_BIT, 120.0, 112.0))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 2.0)
    var r4 = ui_float_scrubber(ctx, sc_id, sc_rect, String("X"), val, 0.05, -100.0, 100.0, ctx.theme.axis_x)
    assert_true(r4.editing)
    _ = ui_end_frame(ctx)

    # Clear "3.00" (4 backspaces) and type "-12.5" + Enter
    evs.clear()
    for _ in range(4):
        evs.append(UiInputEvent(UI_EVENT_KEY, UI_KEY_BACKSPACE, 0.0, 0.0))
    var typed = String("-12.5")
    var tb = typed.as_bytes()
    for i in range(len(tb)):
        evs.append(UiInputEvent(UI_EVENT_TEXT_CHAR, UInt32(tb[i]), 0.0, 0.0))
    evs.append(UiInputEvent(UI_EVENT_KEY, UI_KEY_ENTER, 0.0, 0.0))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 2.1)
    var r5 = ui_float_scrubber(ctx, sc_id, sc_rect, String("X"), val, 0.05, -100.0, 100.0, ctx.theme.axis_x)
    assert_true(r5.changed and r5.committed and not r5.editing)
    assert_almost_equal(val, Float32(-12.5), atol=1e-4)
    _ = ui_end_frame(ctx)

    # 3b. Escape cancels edit without mutating value
    evs.clear()
    evs.append(UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT, 120.0, 112.0))
    evs.append(UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT | UI_BTN_RELEASE_BIT, 120.0, 112.0))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 2.5)
    assert_true(ui_float_scrubber(ctx, sc_id, sc_rect, String("X"), val, 0.05, -100.0, 100.0, ctx.theme.axis_x).editing)
    _ = ui_end_frame(ctx)
    evs.clear()
    evs.append(UiInputEvent(UI_EVENT_TEXT_CHAR, UInt32(57), 0.0, 0.0))  # '9'
    evs.append(UiInputEvent(UI_EVENT_KEY, UI_KEY_ESC, 0.0, 0.0))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 2.6)
    var r6 = ui_float_scrubber(ctx, sc_id, sc_rect, String("X"), val, 0.05, -100.0, 100.0, ctx.theme.axis_x)
    assert_true(not r6.changed and not r6.committed and not r6.editing)
    assert_almost_equal(val, Float32(-12.5), atol=1e-4)
    _ = ui_end_frame(ctx)

    # 4. Rich widget smoke: button, icon_button, toggle_pill, vec3_row, checkbox, text_input, tree_row, tab_bar, line_2d
    var vx: Float32 = 1.0; var vy: Float32 = 2.0; var vz: Float32 = 3.0
    var chk = False
    var tab = 0
    var tbuf = StaticTuple[UInt8, 64](fill=0)
    var tlen: Int32 = 0
    evs.clear()
    evs.append(UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_RIGHT, 60.0, 260.0))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, pp, 1024, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), len(evs), 3.0, UI_MOD_SHIFT)
    ui_begin_col(ctx, UiRect(10.0, 10.0, 300.0, 400.0), 4.0, 4.0)
    _ = ui_button(ctx, ui_id(String("btn")), ui_next_rect(ctx, 0.0, 24.0), String("Spawn"), True)
    _ = ui_icon_button(ctx, ui_id(String("ib")), ui_next_rect(ctx, 28.0, 24.0), ICON_PLAY, True)
    _ = ui_toggle_pill(ctx, ui_id(String("tp")), ui_next_rect(ctx, 110.0, 24.0), String("Sirius"), True, ICON_SIRIUS)
    _ = ui_vec3_row(ctx, ui_id(String("vec3")), ui_next_rect(ctx, 0.0, 24.0), String("Pos"), vx, vy, vz)
    _ = ui_checkbox(ctx, ui_id(String("cb")), ui_next_rect(ctx, 0.0, 24.0), String("Visible"), chk)
    var ro_chk = True
    assert_true(not ui_checkbox(ctx, ui_id(String("cb_ro")), UiRect(50.0, 250.0, 100.0, 24.0), String("Locked"), ro_chk, False))
    assert_true(ro_chk)
    _ = ui_text_input(ctx, ui_id(String("ti")), ui_next_rect(ctx, 0.0, 24.0), Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=tbuf))), tlen, 64, String("Search..."))
    _ = ui_tab_bar(ctx, ui_id(String("tb")), ui_next_rect(ctx, 0.0, 24.0), String("Scene"), String("Assets"), String("Sirius"), String(""), 3, tab)
    _ = ui_end_container(ctx)
    var tr = ui_tree_row(ctx, ui_id(String("tr0")), UiRect(10.0, 250.0, 220.0, 24.0), 1, True, True, True, ICON_CUBE, String("Monolith"), String("1K"))
    assert_true(tr.right_clicked)
    ui_line_2d(ctx, 500.0, 300.0, 580.0, 300.0, 3, ctx.theme.axis_x)
    var cnt = Int(ui_end_frame(ctx))
    assert_true(cnt > 20)
    assert_equal(prims[cnt - 1].kind, UI_KIND_LINE_SDF)
    assert_equal(prims[cnt - 1].radius_tl, UInt8(3))
    assert_equal(prims[cnt - 1].flags, UI_FLAG_CLIP_ACTIVE)

    ui_ctx_destroy(ctx, _mock_free)
    assert_equal(blk[unsafe_offset=0], blk[unsafe_offset=1])
    assert_equal(blk[unsafe_offset=2], blk[unsafe_offset=3])
    _ = prims[0]
    _ = evs[0]
    _ = tbuf[0]
    _tracker_end(blk)


def test_capacity_clamping_16384_and_zero_oob() raises:
    var blk = _tracker_begin()
    var ctx = UiContext()
    assert_equal(ui_ctx_init(ctx, _mock_alloc, 256), 0)

    # 1. Tiny buffer with sentinel at index 16 -> verify 0 OOB even with overlay overflow!
    var small = List[UIPrimitive](capacity=17)
    for _ in range(17):
        small.append(UIPrimitive.panel(0, 0, 0, 0, 0xDEADBEEF, 0))
    var sp = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(small.unsafe_ptr()))
    ui_begin_frame(ctx, 1280.0, 720.0, 1.0, sp, 16, None, 0, 0.0)
    for i in range(40):
        ui_panel(ctx, UiRect(Float32(i), 0.0, 10.0, 10.0), rgba8(10, 20, 30), rgba8(40, 50, 60))
    ui_overlay_begin(ctx)
    for i in range(40):
        ui_panel(ctx, UiRect(Float32(i), 20.0, 10.0, 10.0), rgba8(50, 60, 70), rgba8(80, 90, 100))
    ui_overlay_end(ctx)
    var small_cnt = ui_end_frame(ctx)
    assert_equal(small_cnt, UInt32(16))
    assert_equal(small[16].bg_rgba8, UInt32(0xDEADBEEF))  # sentinel intact -> 0 OOB!

    # 2. Full 16,384 stress + sentinel at index 16384
    var big = List[UIPrimitive](capacity=16385)
    for _ in range(16385):
        big.append(UIPrimitive.panel(0, 0, 0, 0, 0xCAFEBABE, 0))
    var bp = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(big.unsafe_ptr()))
    ui_begin_frame(ctx, 1920.0, 1080.0, 1.0, bp, 16384, None, 0, 0.0)
    for i in range(18000):
        ui_panel(ctx, UiRect(Float32(i % 1900), Float32((i // 1900) * 12), 10.0, 10.0), rgba8(20, 30, 40), rgba8(50, 60, 70))
    var big_cnt = ui_end_frame(ctx)
    assert_equal(big_cnt, UInt32(16384))
    assert_equal(big[16384].bg_rgba8, UInt32(0xCAFEBABE))

    ui_ctx_destroy(ctx, _mock_free)
    assert_equal(blk[unsafe_offset=0], blk[unsafe_offset=1])
    assert_equal(blk[unsafe_offset=2], blk[unsafe_offset=3])
    _ = small[0]
    _ = big[0]
    _tracker_end(blk)


def _fmt(v: Float32, dec: Int, cap: Int = 32) -> String:
    var buf = StaticTuple[UInt8, 32](fill=0)
    var n = ui_format_f32_into(v, dec, Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=buf))), cap)
    var s = String()
    for i in range(n):
        s += chr(Int(buf[i]))
    return s^


def _parse(s: String, mut out_val: Float32) -> Bool:
    var b = s.as_bytes()
    return ui_parse_f32_bytes(Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(b.unsafe_ptr())), len(b), out_val)


def test_format_parse_f32_non_finite_and_overflow() raises:
    var inf = Float32(1e38) * Float32(10.0)
    var cases = [
        (Float32(-12.5), 2, "-12.50"), (Float32(0.0), 0, "0"), (inf, 2, "Inf"), (-inf, 2, "-Inf"),
        (inf - inf, 2, "NaN"), (Float32(1e20), 2, "1.00e20"), (Float32(-3.5e15), 1, "-3.5e15"),
    ]
    for c in cases:
        assert_equal(_fmt(c[0], c[1]), String(c[2]))
    assert_equal(_fmt(inf, 2, 2), String("In"))  # truncated, never past cap
    var out_v: Float32 = 7.0
    assert_true(_parse(String(" -3.25 "), out_v))
    assert_almost_equal(out_v, Float32(-3.25), atol=1e-6)
    var nines = String()
    for _ in range(45):
        nines += "9"
    assert_true(not _parse(nines, out_v))
    assert_true(not _parse(String("1.2.3"), out_v))
    assert_almost_equal(out_v, Float32(-3.25), atol=1e-6)


def _luma(c: UInt32) -> Int:
    return Int((c >> 24) & 0xFF) * 3 + Int((c >> 16) & 0xFF) * 6 + Int((c >> 8) & 0xFF)


def test_fluent_themes_accent_and_tooltip_overlay() raises:
    var dk = UiTheme.dark(2.0)
    var lt = UiTheme.light(2.0, ACCENT_SAGE)
    assert_true(not dk.is_light and lt.is_light)
    assert_true(_luma(dk.text_primary) > _luma(dk.bg_panel) and _luma(lt.text_primary) < _luma(lt.bg_panel))
    # Elevation ramp: chrome < panel < card in dark; card is brightest in light
    assert_true(_luma(dk.bg_chrome) < _luma(dk.bg_panel) and _luma(dk.bg_panel) < _luma(dk.bg_card))
    assert_true(_luma(lt.bg_card) >= _luma(lt.bg_panel))
    assert_true(lt.accent != UiTheme.light(2.0, ACCENT_COBALT).accent)
    assert_equal(UiTheme.dark(1.0, ACCENT_COUNT + ACCENT_SAGE).accent_id, ACCENT_SAGE)
    assert_almost_equal(lt.font_sm, Float32(24.0), atol=1e-4)

    var blk = _tracker_begin()
    var ctx = UiContext()
    assert_equal(ui_ctx_init(ctx, _mock_alloc, 128), 0)
    var prims = List[UIPrimitive](capacity=256)
    for _ in range(256):
        prims.append(UIPrimitive.panel(0, 0, 0, 0, 0, 0))
    var pp = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(prims.unsafe_ptr()))
    var evs = [UiInputEvent(UI_EVENT_POINTER_MOV, 0, 20.0, 20.0)]
    ui_begin_frame(ctx, 800.0, 600.0, 1.5, pp, 256, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), 1, 0.0)
    ui_set_theme(ctx, True, ACCENT_SAGE)
    assert_true(ctx.theme.is_light)
    assert_almost_equal(ctx.theme.dpi_scale, Float32(1.5), atol=1e-6)
    _ = ui_icon_button(ctx, ui_id(String("theme")), UiRect(8.0, 8.0, 28.0, 28.0), ICON_THEME_SUN, False, 0, String("Light theme"))
    assert_true(ctx.overlay_count > 4)  # panel + glyphs deferred to Z-overlay
    ui_tooltip(ctx, UiRect(300.0, 300.0, 20.0, 20.0), String("not hovered"))
    var before = ctx.overlay_count
    assert_equal(ctx.overlay_count, before)
    var cnt = Int(ui_end_frame(ctx))
    assert_true(cnt > before)
    assert_equal(prims[cnt - before].bg_rgba8, ctx.theme.bg_overlay)
    # DPI refresh keeps Light mode + accent
    ui_begin_frame(ctx, 800.0, 600.0, 1.0, pp, 256, None, 0, 0.1)
    assert_true(ctx.theme.is_light and ctx.theme.accent_id == ACCENT_SAGE)
    _ = ui_end_frame(ctx)
    ui_ctx_destroy(ctx, _mock_free)
    assert_equal(blk[unsafe_offset=0], blk[unsafe_offset=1])
    _ = prims[0]
    _ = evs[0]
    _tracker_end(blk)


def test_color_hex_hsv_picker_and_segmented() raises:
    # 1. Exact #RRGGBB parse & format round-trip
    var col: UInt32 = 0
    var s_hex = String("#4C9AEC")
    var sb = s_hex.as_bytes()
    assert_true(ui_parse_hex_color(Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(sb.unsafe_ptr())), len(sb), col))
    assert_equal(col, rgba8(0x4C, 0x9A, 0xEC, 0xFF))
    var out_b = StaticTuple[UInt8, 16](fill=0)
    var op = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=out_b)))
    assert_equal(ui_format_hex_color(col, op, 16), 7)
    var fmt_s = String()
    for i in range(7):
        fmt_s += chr(Int(out_b[i]))
    assert_equal(fmt_s, String("#4C9AEC"))
    # Invalid hex fails without mutating col
    var bad = String("#ZZZZZZ")
    var bb = bad.as_bytes()
    assert_true(not ui_parse_hex_color(Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(bb.unsafe_ptr())), len(bb), col))
    assert_equal(col, rgba8(0x4C, 0x9A, 0xEC, 0xFF))

    # 2. HSV round-trip accuracy
    var hsv = ui_rgba8_to_hsv(col)
    var back = ui_hsv_to_rgba8(hsv[0], hsv[1], hsv[2])
    var dr = abs(Int((back >> 24) & 0xFF) - 0x4C)
    var dg = abs(Int((back >> 16) & 0xFF) - 0x9A)
    var db = abs(Int((back >> 8) & 0xFF) - 0xEC)
    assert_true(dr <= 2 and dg <= 2 and db <= 2)

    # 3. Interactive color picker popover + segmented 3D/2D/UI widget
    var blk = _tracker_begin()
    var ctx = UiContext()
    assert_equal(ui_ctx_init(ctx, _mock_alloc, 512), 0)
    var prims = List[UIPrimitive](capacity=512)
    for _ in range(512):
        prims.append(UIPrimitive.panel(0, 0, 0, 0, 0, 0))
    var pp = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(prims.unsafe_ptr()))
    var picker = UiColorPickerState()
    var mode: UInt32 = 0

    # Click swatch at (20, 20) to open HSV overlay (press + release)
    var evs = [
        UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT, 20.0, 20.0),
        UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT | UI_BTN_RELEASE_BIT, 20.0, 20.0),
    ]
    ui_begin_frame(ctx, 800.0, 600.0, 1.0, pp, 512, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs.unsafe_ptr())), 2, 0.1)
    _ = ui_color_picker(ctx, ui_id(String("accent_pick")), UiRect(10.0, 10.0, 120.0, 24.0), col, picker)
    assert_true(picker.open)
    assert_true(ctx.overlay_count > 100)  # 12x8 SV grid + 18 hue steps + 6 presets
    _ = ui_end_frame(ctx)

    # Click middle segment ("2D") of ui_segmented_3
    var evs2 = [
        UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT, 250.0, 20.0),
        UiInputEvent(UI_EVENT_POINTER_BTN, UI_BTN_LEFT | UI_BTN_RELEASE_BIT, 250.0, 20.0),
    ]
    ui_begin_frame(ctx, 800.0, 600.0, 1.0, pp, 512, Pointer[UiInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(evs2.unsafe_ptr())), 2, 0.2)
    var seg_ch = ui_segmented_3(ctx, ui_id(String("vmode")), UiRect(200.0, 10.0, 100.0, 24.0), String("3D"), String("2D"), String("UI"), mode)
    assert_true(seg_ch)
    assert_equal(mode, UInt32(1))
    _ = ui_end_frame(ctx)

    ui_ctx_destroy(ctx, _mock_free)
    assert_equal(blk[unsafe_offset=0], blk[unsafe_offset=1])
    _ = prims[0]
    _ = evs[0]
    _ = evs2[0]
    _tracker_end(blk)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
