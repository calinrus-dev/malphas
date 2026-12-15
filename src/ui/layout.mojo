from std.sys import size_of
from std.utils import StaticTuple
from ui.primitive import UIPrimitive
from ui.atlas import (
    UiFontMetrics,
    ui_emit_text_ex, ui_emit_text_bytes_ex, ui_emit_icon,
    ui_measure_text_px_ex, ui_measure_bytes_px_ex,
)
from ui.theme import UiTheme
from ui.input import (
    UiInputEvent, UiInputState, UI_BTN_LEFT, UI_BTN_MIDDLE, UI_BTN_RIGHT,
    UI_CURSOR_GRAB, ui_input_begin_frame,
)

# Standalone UI memory callbacks (zero engine dependencies).
comptime UiAllocFn = def(UInt64, UInt32) thin abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]
comptime UiFreeFn = def(OpaquePointer[MutUntrackedOrigin], UInt64) thin abi("C") -> None

comptime UI_MAX_CLIP_DEPTH: Int = 16
comptime UI_MAX_LAYOUT_DEPTH: Int = 16
comptime UI_MAX_SCROLL_DEPTH: Int = 8
comptime UI_DIR_COL: UInt8 = 0
comptime UI_DIR_ROW: UInt8 = 1


@fieldwise_init
struct UiRect(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var w: Float32
    var h: Float32

    @staticmethod
    @always_inline
    def empty() -> Self: return Self(0.0, 0.0, 0.0, 0.0)
    @always_inline
    def x1(self) -> Float32: return self.x + self.w
    @always_inline
    def y1(self) -> Float32: return self.y + self.h
    @always_inline
    def is_empty(self) -> Bool: return self.w <= 0.0 or self.h <= 0.0
    @always_inline
    def contains(self, px: Float32, py: Float32) -> Bool:
        return px >= self.x and px <= self.x + self.w and py >= self.y and py <= self.y + self.h

    @always_inline
    def intersect(self, other: Self) -> Self:
        var ix0 = max(self.x, other.x); var iy0 = max(self.y, other.y)
        var ix1 = min(self.x + self.w, other.x + other.w); var iy1 = min(self.y + self.h, other.y + other.h)
        return Self(ix0, iy0, 0.0, 0.0) if (ix1 <= ix0 or iy1 <= iy0) else Self(ix0, iy0, ix1 - ix0, iy1 - iy0)

    @always_inline
    def inset(self, pad: Float32) -> Self:
        return Self(self.x + pad, self.y + pad, max(self.w - pad * 2.0, Float32(0.0)), max(self.h - pad * 2.0, Float32(0.0)))

    @always_inline
    def inset_xy(self, px: Float32, py: Float32) -> Self:
        return Self(self.x + px, self.y + py, max(self.w - px * 2.0, Float32(0.0)), max(self.h - py * 2.0, Float32(0.0)))


@fieldwise_init
struct UiSplit3(TrivialRegisterPassable):
    var first: UiRect
    var splitter: UiRect
    var second: UiRect

@always_inline
def ui_split_h(rect: UiRect, left_w: Float32, splitter_w: Float32) -> UiSplit3:
    var lw = min(max(left_w, Float32(0.0)), max(rect.w - splitter_w, Float32(0.0)))
    var sw = min(splitter_w, max(rect.w - lw, Float32(0.0)))
    return UiSplit3(UiRect(rect.x, rect.y, lw, rect.h), UiRect(rect.x + lw, rect.y, sw, rect.h), UiRect(rect.x + lw + sw, rect.y, max(rect.w - lw - sw, Float32(0.0)), rect.h))

@always_inline
def ui_split_v(rect: UiRect, top_h: Float32, splitter_h: Float32) -> UiSplit3:
    var th = min(max(top_h, Float32(0.0)), max(rect.h - splitter_h, Float32(0.0)))
    var sh = min(splitter_h, max(rect.h - th, Float32(0.0)))
    return UiSplit3(UiRect(rect.x, rect.y, rect.w, th), UiRect(rect.x, rect.y + th, rect.w, sh), UiRect(rect.x, rect.y + th + sh, rect.w, max(rect.h - th - sh, Float32(0.0))))


struct UiClipStack(Copyable, Movable):
    var stack: StaticTuple[UiRect, UI_MAX_CLIP_DEPTH]
    var depth: Int

    def __init__(out self):
        self.stack = StaticTuple[UiRect, UI_MAX_CLIP_DEPTH](fill=UiRect.empty())
        self.depth = 0
    def reset(mut self, root: UiRect):
        self.stack[0] = root; self.depth = 1
    @always_inline
    def current(self) -> UiRect:
        return self.stack[self.depth - 1] if self.depth > 0 else UiRect.empty()
    def push(mut self, rect: UiRect):
        var clipped = rect if self.depth == 0 else self.stack[self.depth - 1].intersect(rect)
        if self.depth < UI_MAX_CLIP_DEPTH:
            self.stack[self.depth] = clipped; self.depth += 1
    def push_unclipped(mut self, rect: UiRect):
        if self.depth < UI_MAX_CLIP_DEPTH:
            self.stack[self.depth] = rect; self.depth += 1
    def pop(mut self):
        if self.depth > 1:
            self.depth -= 1
    @always_inline
    def rect_visible(self, rect: UiRect) -> Bool:
        return (not rect.is_empty()) and self.depth > 0 and (not self.stack[self.depth - 1].intersect(rect).is_empty())


@fieldwise_init
struct UiCursor(TrivialRegisterPassable):
    var bounds: UiRect
    var cur_x: Float32
    var cur_y: Float32
    var max_x: Float32
    var max_y: Float32
    var gap: Float32
    var pad: Float32
    var dir: UInt8
    var item_count: UInt16

@fieldwise_init
struct UiScrollState(TrivialRegisterPassable):
    var scroll_y: Float32
    var content_height: Float32
    @staticmethod
    @always_inline
    def init() -> Self: return Self(0.0, 0.0)

@fieldwise_init
struct UiScrollFrame(TrivialRegisterPassable):
    var id: UInt64
    var viewport: UiRect
    var content_top: Float32
    var pad: Float32


struct UiContext(Copyable, Movable):
    """GPU-agnostic UI context: clip stack, flex layout, scroll, deferred Z-overlay."""
    var fb_width: Float32
    var fb_height: Float32
    var theme: UiTheme
    var font_metrics: UiFontMetrics
    var input: UiInputState
    var clip: UiClipStack
    var layout_stack: StaticTuple[UiCursor, UI_MAX_LAYOUT_DEPTH]
    var layout_depth: Int
    var scroll_stack: StaticTuple[UiScrollFrame, UI_MAX_SCROLL_DEPTH]
    var scroll_depth: Int
    var out_prims_ptr: UInt64
    var out_cap: Int
    var prim_count: Int
    var overlay_buf_ptr: UInt64
    var overlay_alloc_bytes: UInt64
    var overlay_cap: Int
    var overlay_count: Int
    var in_overlay: Bool

    def __init__(out self):
        self.fb_width = 1280.0; self.fb_height = 720.0
        self.theme = UiTheme.dark(1.0); self.font_metrics = UiFontMetrics(); self.input = UiInputState(); self.clip = UiClipStack()
        self.layout_stack = StaticTuple[UiCursor, UI_MAX_LAYOUT_DEPTH](fill=UiCursor(UiRect.empty(), 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, UI_DIR_COL, 0))
        self.layout_depth = 0
        self.scroll_stack = StaticTuple[UiScrollFrame, UI_MAX_SCROLL_DEPTH](fill=UiScrollFrame(0, UiRect.empty(), 0.0, 0.0))
        self.scroll_depth = 0
        self.out_prims_ptr = 0; self.out_cap = 0; self.prim_count = 0
        self.overlay_buf_ptr = 0; self.overlay_alloc_bytes = 0; self.overlay_cap = 0; self.overlay_count = 0
        self.in_overlay = False


def ui_ctx_init(mut ctx: UiContext, alloc_fn: UiAllocFn, overlay_cap: Int = 2048) -> Int32:
    ctx = UiContext()
    var cap = max(overlay_cap, 64)
    var alloc_bytes = (UInt64(cap) * UInt64(size_of[UIPrimitive]()) + 4095) & ~UInt64(4095)
    var mem = alloc_fn(alloc_bytes, 64)
    if not mem:
        return -1
    ctx.overlay_buf_ptr = UInt64(Int(mem.value()))
    ctx.overlay_alloc_bytes = alloc_bytes
    ctx.overlay_cap = cap
    return 0


def ui_ctx_destroy(mut ctx: UiContext, free_fn: UiFreeFn):
    if ctx.overlay_buf_ptr != 0 and ctx.overlay_alloc_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ctx.overlay_buf_ptr)), ctx.overlay_alloc_bytes)
    ctx.overlay_buf_ptr = 0; ctx.overlay_alloc_bytes = 0; ctx.overlay_cap = 0; ctx.overlay_count = 0


def ui_begin_frame(
    mut ctx: UiContext, fb_width: Float32, fb_height: Float32, dpi_scale: Float32,
    out_prims: Pointer[UIPrimitive, MutUntrackedOrigin], out_cap: Int,
    events_ptr: Optional[Pointer[UiInputEvent, ImmutAnyOrigin]], event_count: Int,
    time_seconds: Float32, modifiers: UInt32 = 0,
):
    ctx.fb_width = max(fb_width, Float32(1.0)); ctx.fb_height = max(fb_height, Float32(1.0))
    var s = max(dpi_scale, Float32(0.5))
    if abs(ctx.theme.dpi_scale - s) > 1e-4:
        ctx.theme = UiTheme.make(s, ctx.theme.is_light, ctx.theme.accent_id, ctx.theme.custom_accent)
    ctx.out_prims_ptr = UInt64(Int(out_prims)); ctx.out_cap = max(out_cap, 0)
    ctx.prim_count = 0; ctx.overlay_count = 0; ctx.in_overlay = False
    ctx.layout_depth = 0; ctx.scroll_depth = 0
    ctx.clip.reset(UiRect(0.0, 0.0, ctx.fb_width, ctx.fb_height))
    ui_input_begin_frame(ctx.input, events_ptr, event_count, time_seconds, modifiers)


def ui_set_theme(mut ctx: UiContext, light: Bool, accent_id: UInt32, custom_accent_rgba: UInt32 = 0):
    """Switches Dark/Light mode and accent (preset or custom #RRGGBB) while preserving DPI scale."""
    ctx.theme = UiTheme.make(ctx.theme.dpi_scale, light, accent_id, custom_accent_rgba)


def ui_end_frame(mut ctx: UiContext) -> UInt32:
    if ctx.in_overlay:
        ui_overlay_end(ctx)
    if ctx.overlay_count > 0 and ctx.out_prims_ptr != 0 and ctx.overlay_buf_ptr != 0:
        var dst = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ctx.out_prims_ptr))
        var src = Pointer[UIPrimitive, ImmutAnyOrigin](unsafe_from_address=Int(ctx.overlay_buf_ptr))
        var to_copy = min(ctx.overlay_count, max(ctx.out_cap - ctx.prim_count, 0))
        for i in range(to_copy):
            dst[unsafe_offset=ctx.prim_count + i] = src[unsafe_offset=i]
        ctx.prim_count += to_copy
    if not (ctx.input.mouse_down(UI_BTN_LEFT) or ctx.input.mouse_down(UI_BTN_MIDDLE) or ctx.input.mouse_down(UI_BTN_RIGHT)):
        ctx.input.active_id = 0; ctx.input.drag_moved = False
    return UInt32(ctx.prim_count)


@always_inline
def ui_push_prim(mut ctx: UiContext, prim: UIPrimitive):
    if ctx.in_overlay:
        if ctx.overlay_buf_ptr != 0 and ctx.overlay_count < ctx.overlay_cap:
            Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ctx.overlay_buf_ptr))[unsafe_offset=ctx.overlay_count] = prim
            ctx.overlay_count += 1
    elif ctx.out_prims_ptr != 0 and ctx.prim_count < ctx.out_cap:
        Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ctx.out_prims_ptr))[unsafe_offset=ctx.prim_count] = prim
        ctx.prim_count += 1


@always_inline
def ui_measure_text_ctx(ctx: UiContext, text: String, font_size: Float32) -> Float32:
    return ui_measure_text_px_ex(text, font_size, ctx.font_metrics)


@always_inline
def ui_measure_bytes_ctx(ctx: UiContext, bytes_ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, font_size: Float32) -> Float32:
    return ui_measure_bytes_px_ex(bytes_ptr, length, font_size, ctx.font_metrics)


def ui_emit_text_ctx(mut ctx: UiContext, x: Float32, y: Float32, text: String, font_size: Float32, color: UInt32, clip_r: UiRect) -> Int:
    if ctx.in_overlay:
        if ctx.overlay_buf_ptr == 0:
            return 0
        return ui_emit_text_ex(Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ctx.overlay_buf_ptr)), ctx.overlay_count, ctx.overlay_cap, x, y, text, font_size, color, clip_r.x, clip_r.y, clip_r.x1(), clip_r.y1(), ctx.font_metrics)
    if ctx.out_prims_ptr == 0:
        return 0
    return ui_emit_text_ex(Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ctx.out_prims_ptr)), ctx.prim_count, ctx.out_cap, x, y, text, font_size, color, clip_r.x, clip_r.y, clip_r.x1(), clip_r.y1(), ctx.font_metrics)


def ui_emit_bytes_ctx(mut ctx: UiContext, x: Float32, y: Float32, bytes_ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, font_size: Float32, color: UInt32, clip_r: UiRect) -> Int:
    if ctx.in_overlay:
        if ctx.overlay_buf_ptr == 0:
            return 0
        return ui_emit_text_bytes_ex(Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ctx.overlay_buf_ptr)), ctx.overlay_count, ctx.overlay_cap, x, y, bytes_ptr, length, font_size, color, clip_r.x, clip_y0=clip_r.y, clip_x1=clip_r.x1(), clip_y1=clip_r.y1(), metrics=ctx.font_metrics)
    if ctx.out_prims_ptr == 0:
        return 0
    return ui_emit_text_bytes_ex(Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ctx.out_prims_ptr)), ctx.prim_count, ctx.out_cap, x, y, bytes_ptr, length, font_size, color, clip_r.x, clip_r.y, clip_r.x1(), clip_r.y1(), ctx.font_metrics)


def ui_emit_icon_ctx(mut ctx: UiContext, x: Float32, y: Float32, size_px: Float32, icon_id: UInt32, color: UInt32, clip_r: UiRect) -> Int:
    if ctx.in_overlay:
        if ctx.overlay_buf_ptr == 0:
            return 0
        return ui_emit_icon(Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ctx.overlay_buf_ptr)), ctx.overlay_count, ctx.overlay_cap, x, y, size_px, icon_id, color, clip_r.x, clip_r.y, clip_r.x1(), clip_r.y1())
    if ctx.out_prims_ptr == 0:
        return 0
    return ui_emit_icon(Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ctx.out_prims_ptr)), ctx.prim_count, ctx.out_cap, x, y, size_px, icon_id, color, clip_r.x, clip_r.y, clip_r.x1(), clip_r.y1())


@always_inline
def ui_hit_test(ctx: UiContext, rect: UiRect) -> Bool:
    if ctx.input.hover_consumed and not ctx.in_overlay:
        return False
    var vis = ctx.clip.current().intersect(rect)
    return (not vis.is_empty()) and vis.contains(ctx.input.mouse_x, ctx.input.mouse_y)

def ui_overlay_begin(mut ctx: UiContext):
    ctx.in_overlay = True
    ctx.clip.push_unclipped(UiRect(0.0, 0.0, ctx.fb_width, ctx.fb_height))

def ui_overlay_end(mut ctx: UiContext):
    if ctx.in_overlay:
        ctx.clip.pop(); ctx.in_overlay = False

def ui_begin_col(mut ctx: UiContext, rect: UiRect, gap: Float32 = -1.0, pad: Float32 = 0.0):
    var g = ctx.theme.gap if gap < 0.0 else gap
    var inner = rect.inset(pad) if pad > 0.0 else rect
    if ctx.layout_depth < UI_MAX_LAYOUT_DEPTH:
        ctx.layout_stack[ctx.layout_depth] = UiCursor(inner, inner.x, inner.y, inner.x, inner.y, g, pad, UI_DIR_COL, 0)
        ctx.layout_depth += 1

def ui_begin_row(mut ctx: UiContext, rect: UiRect, gap: Float32 = -1.0, pad: Float32 = 0.0):
    var g = ctx.theme.gap if gap < 0.0 else gap
    var inner = rect.inset(pad) if pad > 0.0 else rect
    if ctx.layout_depth < UI_MAX_LAYOUT_DEPTH:
        ctx.layout_stack[ctx.layout_depth] = UiCursor(inner, inner.x, inner.y, inner.x, inner.y, g, pad, UI_DIR_ROW, 0)
        ctx.layout_depth += 1

def ui_end_container(mut ctx: UiContext) -> UiRect:
    if ctx.layout_depth <= 0:
        return UiRect.empty()
    ctx.layout_depth -= 1
    var c = ctx.layout_stack[ctx.layout_depth]
    return UiRect(c.bounds.x, c.bounds.y, max(c.max_x - c.bounds.x, Float32(0.0)), max(c.max_y - c.bounds.y, Float32(0.0)))


def ui_next_rect(mut ctx: UiContext, w: Float32 = 0.0, h: Float32 = 0.0) -> UiRect:
    if ctx.layout_depth <= 0:
        return UiRect(0.0, 0.0, max(w, Float32(0.0)), max(h, Float32(0.0)))
    var idx = ctx.layout_depth - 1; var c = ctx.layout_stack[idx]
    var rx = c.cur_x; var ry = c.cur_y; var rw: Float32; var rh: Float32
    if c.dir == UI_DIR_COL:
        if c.item_count > 0:
            ry += c.gap
        rw = c.bounds.w if w <= 0.0 else min(w, c.bounds.w)
        rh = ctx.theme.row_height if h <= 0.0 else h
        c.cur_y = ry + rh
    else:
        if c.item_count > 0:
            rx += c.gap
        rw = max(c.bounds.x1() - rx, Float32(0.0)) if w <= 0.0 else w
        rh = c.bounds.h if h <= 0.0 else min(h, c.bounds.h)
        c.cur_x = rx + rw
    c.max_x = max(c.max_x, rx + rw); c.max_y = max(c.max_y, ry + rh); c.item_count += 1
    ctx.layout_stack[idx] = c
    return UiRect(rx, ry, rw, rh)


def ui_scroll_begin(mut ctx: UiContext, id: UInt64, viewport: UiRect, mut state: UiScrollState, gap: Float32 = -1.0, pad: Float32 = -1.0) -> UiRect:
    var p = ctx.theme.pad_xs if pad < 0.0 else pad
    var max_scroll = max(Float32(0.0), state.content_height - viewport.h)
    if ui_hit_test(ctx, viewport) and ctx.input.scroll_y != 0.0:
        state.scroll_y -= ctx.input.scroll_y * Float32(28.0) * ctx.theme.dpi_scale
        ctx.input.hover_consumed = True
    state.scroll_y = min(max(state.scroll_y, Float32(0.0)), max_scroll)
    ctx.clip.push(viewport)
    var inner_w = max(viewport.w - (ctx.theme.scrollbar_w + ctx.theme.scaled(3.0)) - p * 2.0, Float32(0.0))
    var start_y = viewport.y + p - state.scroll_y
    var content_rect = UiRect(viewport.x + p, start_y, inner_w, max(viewport.h, state.content_height))
    ui_begin_col(ctx, content_rect, gap, 0.0)
    if ctx.scroll_depth < UI_MAX_SCROLL_DEPTH:
        ctx.scroll_stack[ctx.scroll_depth] = UiScrollFrame(id, viewport, start_y, p)
        ctx.scroll_depth += 1
    return content_rect


def ui_scroll_end(mut ctx: UiContext, mut state: UiScrollState):
    var used = ui_end_container(ctx)
    if ctx.scroll_depth <= 0:
        ctx.clip.pop(); return
    ctx.scroll_depth -= 1
    var sf = ctx.scroll_stack[ctx.scroll_depth]
    state.content_height = used.h + sf.pad * 2.0
    var max_scroll = max(Float32(0.0), state.content_height - sf.viewport.h)
    state.scroll_y = min(max(state.scroll_y, Float32(0.0)), max_scroll)
    if state.content_height > sf.viewport.h + 1.0:
        var sb_w = ctx.theme.scrollbar_w
        var track = UiRect(sf.viewport.x1() - sb_w - 1.0, sf.viewport.y + 2.0, sb_w, max(sf.viewport.h - 4.0, Float32(8.0)))
        var thumb_h = max(track.h * min(sf.viewport.h / state.content_height, Float32(1.0)), ctx.theme.scaled(18.0))
        var travel = max(track.h - thumb_h, Float32(1.0))
        var hov = ui_hit_test(ctx, track)
        if hov and ctx.input.mouse_pressed(UI_BTN_LEFT):
            ctx.input.active_id = sf.id; ctx.input.drag_origin_y = ctx.input.mouse_y
            ctx.input.drag_start_val = state.scroll_y; ctx.input.hover_consumed = True
        if ctx.input.active_id == sf.id and ctx.input.mouse_down(UI_BTN_LEFT):
            var dy = ctx.input.mouse_y - ctx.input.drag_origin_y
            state.scroll_y = min(max(ctx.input.drag_start_val + (dy / travel) * max_scroll, Float32(0.0)), max_scroll)
            ctx.input.cursor_shape = UI_CURSOR_GRAB; ctx.input.hover_consumed = True
        var thumb = UiRect(track.x + 1.0, track.y + (state.scroll_y / max(max_scroll, Float32(1.0))) * travel, max(track.w - 2.0, Float32(2.0)), thumb_h)
        var cl = ctx.clip.current()
        ui_push_prim(ctx, UIPrimitive.panel_clipped(track.x, track.y, track.x1(), track.y1(), cl.x, cl.y, cl.x1(), cl.y1(), ctx.theme.bg_input, 0, ctx.theme.radius_sm, 0))
        var t_col = ctx.theme.accent if ctx.input.active_id == sf.id else (ctx.theme.bg_active if hov else ctx.theme.border)
        ui_push_prim(ctx, UIPrimitive.panel_clipped(thumb.x, thumb.y, thumb.x1(), thumb.y1(), cl.x, cl.y, cl.x1(), cl.y1(), t_col, 0, ctx.theme.radius_sm, 0))
    ctx.clip.pop()
