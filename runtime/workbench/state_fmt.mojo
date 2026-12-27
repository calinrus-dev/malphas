from std.utils import StaticTuple
from ecs.slab import SLAB_SMALL_BYTES, SLAB_SMALL_2K_BYTES, SLAB_MEDIUM_BYTES
from scene.scene_prefabs import (
    PREFAB_MONOLITH,
    PREFAB_AMBER,
    PREFAB_EMERALD,
    PREFAB_PEDESTAL,
    PREFAB_WALL_CRIMSON,
    PREFAB_WALL_TEAL,
    PREFAB_WALL_BACK,
    PREFAB_COLUMN,
    PREFAB_LIGHT_CANOPY,
    PREFAB_CHROME_ORB,
    PREFAB_GOLD_ORB,
)
from ui.ui import (
    UiContext,
    UiRect,
    UiScrubResult,
    ui_emit_bytes_ctx,
    ui_format_f32_into,
    ui_measure_bytes_ctx,
    ui_text_input,
)


# =========================================================================
# Freestanding Zero-Alloc ASCII Formatting & Label Helpers
# =========================================================================
@always_inline
def fmt_str(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, s: StringSpan):
    var b = s.as_bytes()
    var n = min(len(b), max(cap - pos, 0))
    for i in range(n):
        buf[unsafe_offset=pos + i] = b[i]
    pos += n


@always_inline
def fmt_string(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, s: String):
    var b = s.as_bytes()
    var n = min(len(b), max(cap - pos, 0))
    for i in range(n):
        buf[unsafe_offset=pos + i] = b[i]
    pos += n


@always_inline
def fmt_bytes(
    buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int,
    src: Pointer[UInt8, ImmAnyOrigin], src_len: Int,
):
    var n = min(max(src_len, 0), max(cap - pos, 0))
    for i in range(n):
        buf[unsafe_offset=pos + i] = src[unsafe_offset=i]
    pos += n


def fmt_json_text(
    buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int,
    src: Pointer[UInt8, ImmAnyOrigin], src_len: Int,
):
    """Escapes `src` for the body of a JSON string. Control bytes become spaces."""
    for k in range(src_len):
        var ch = src[unsafe_offset=k]
        if ch == 34 or ch == 92:
            fmt_str(buf, pos, cap, "\\")
        if ch < 32:
            fmt_str(buf, pos, cap, " ")
        else:
            fmt_bytes(buf, pos, cap, src.unsafe_offset(k), 1)


def fmt_u64(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, val: UInt64):
    if pos >= cap:
        return
    if val == 0:
        buf[unsafe_offset=pos] = 48
        pos += 1
        return
    var rev = StaticTuple[UInt8, 24](fill=0)
    var tmp = val
    var n = 0
    while tmp > 0 and n < 24:
        rev[n] = UInt8(48 + Int(tmp % 10))
        tmp //= 10
        n += 1
    for i in range(n):
        if pos < cap:
            buf[unsafe_offset=pos] = rev[n - 1 - i]
            pos += 1


def fmt_i32(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, val: Int32):
    if val < 0:
        if pos < cap:
            buf[unsafe_offset=pos] = 45
            pos += 1
        fmt_u64(buf, pos, cap, UInt64(-Int64(val)))
    else:
        fmt_u64(buf, pos, cap, UInt64(val))


def fmt_f32(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, val: Float32, decimals: Int = 2):
    if pos >= cap:
        return
    pos += ui_format_f32_into(val, decimals, buf.unsafe_offset(pos), cap - pos)


@always_inline
def _ascii_lower(c: UInt8) -> UInt8:
    return c + 32 if (c >= 65 and c <= 90) else c


def bytes_eq(ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, lit: StringSpan) -> Bool:
    var b = lit.as_bytes()
    if length != len(b):
        return False
    for i in range(length):
        if ptr[unsafe_offset=i] != b[i]:
            return False
    return True


def ascii_contains_ci(
    hay_ptr: Pointer[UInt8, ImmAnyOrigin], hay_len: Int,
    needle_ptr: Pointer[UInt8, ImmAnyOrigin], needle_len: Int,
) -> Bool:
    if needle_len <= 0:
        return True
    if hay_len < needle_len:
        return False
    for i in range(hay_len - needle_len + 1):
        var ok = True
        for j in range(needle_len):
            if _ascii_lower(hay_ptr[unsafe_offset=i + j]) != _ascii_lower(needle_ptr[unsafe_offset=j]):
                ok = False
                break
        if ok:
            return True
    return False


def ui_label_bytes(
    mut ctx: UiContext, rect: UiRect,
    bytes_ptr: Pointer[UInt8, ImmAnyOrigin], length: Int,
    color_rgba8: UInt32 = 0, font_size: Float32 = 0.0,
    align_right: Bool = False, align_center: Bool = False,
):
    if length <= 0 or not ctx.clip.rect_visible(rect):
        return
    var fs = ctx.theme.font_sm if font_size <= 0.0 else font_size
    var col = ctx.theme.text_primary if color_rgba8 == 0 else color_rgba8
    var tw = ui_measure_bytes_ctx(ctx, bytes_ptr, length, fs)
    var tx = rect.x
    if align_center:
        tx = rect.x + max((rect.w - tw) * 0.5, Float32(0.0))
    elif align_right:
        tx = rect.x + max(rect.w - tw, Float32(0.0))
    var ty = rect.y + (rect.h - fs) * 0.5
    var cl = ctx.clip.current().intersect(rect)
    _ = ui_emit_bytes_ctx(ctx, tx, ty, bytes_ptr, length, fs, col, cl)


struct LabelText[cap: Int](Movable):
    """Text in a buffer of its own: a label, a file name or a tool argument. Truncated at `cap` bytes."""

    var bytes: Array[UInt8, Self.cap]
    var length: Int

    def __init__(out self):
        self.bytes = Array[UInt8, Self.cap](fill=0)
        self.length = 0

    def buffer(mut self) -> Pointer[UInt8, MutUntrackedOrigin]:
        return self.bytes.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()

    def ptr(self) -> Pointer[UInt8, ImmAnyOrigin]:
        """The text for calls that also take its length. A C string while it is shorter than `cap`."""
        return self.bytes.unsafe_ptr()

    def span(self) -> Span[UInt8, origin_of(self.bytes)]:
        return Span(self.bytes)[:self.length]

    def __eq__(self, value: StringSpan) -> Bool:
        return bytes_eq(self.ptr(), self.length, value)

    def text(mut self, value: StringSpan):
        fmt_str(self.buffer(), self.length, Self.cap, value)

    def text(mut self, value: Span[UInt8, _]):
        fmt_bytes(self.buffer(), self.length, Self.cap, value.unsafe_ptr().as_imm(), len(value))

    def u64(mut self, value: UInt64):
        fmt_u64(self.buffer(), self.length, Self.cap, value)

    def i32(mut self, value: Int32):
        fmt_i32(self.buffer(), self.length, Self.cap, value)

    def f32(mut self, value: Float32, decimals: Int = 2):
        fmt_f32(self.buffer(), self.length, Self.cap, value, decimals)


def ui_label_span(
    mut ctx: UiContext, rect: UiRect, text: Span[UInt8, _], color_rgba8: UInt32 = 0, font_size: Float32 = 0.0,
    align_right: Bool = False, align_center: Bool = False,
):
    ui_label_bytes(ctx, rect, text.unsafe_ptr().as_imm(), len(text), color_rgba8, font_size, align_right, align_center)


@always_inline
def text_span[cap: Int](ref field: StaticTuple[UInt8, cap], length: Int = cap) -> Span[UInt8, origin_of(field)]:
    """The first `length` bytes of a fixed-capacity text field."""
    return Span(unsafe_ptr=Pointer(to=field).unsafe_bitcast[UInt8](), length=length)


@always_inline
def text_ptr[cap: Int](ref field: StaticTuple[UInt8, cap]) -> Pointer[UInt8, ImmAnyOrigin]:
    """A fixed-capacity text field for calls that also take its length."""
    return Pointer(to=field).as_imm().unsafe_bitcast[UInt8]()


def ui_text_field[cap: Int](
    mut ctx: UiContext, id: UInt64, rect: UiRect, mut field: StaticTuple[UInt8, cap], mut length: Int32, hint: String,
) -> UiScrubResult:
    """`ui_text_input` over a field of the state. The type of the field sets the capacity."""
    return ui_text_input(ctx, id, rect, text_span(field).unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin](), length, cap, hint)


@always_inline
def prefab_display_name(prefab_id: UInt32) -> StaticString:
    if prefab_id == PREFAB_MONOLITH:
        return "Raven Monolith"
    if prefab_id == PREFAB_AMBER:
        return "Armillary Gyro"
    if prefab_id == PREFAB_EMERALD:
        return "Jade Toroid"
    if prefab_id == PREFAB_PEDESTAL:
        return "Sanctum Floor"
    if prefab_id == PREFAB_WALL_CRIMSON:
        return "Brise-Soleil Wall"
    if prefab_id == PREFAB_WALL_TEAL:
        return "Travertine Wall"
    if prefab_id == PREFAB_WALL_BACK:
        return "Emerald Apse"
    if prefab_id == PREFAB_COLUMN:
        return "Fluted Pilaster"
    if prefab_id == PREFAB_LIGHT_CANOPY:
        return "Skylight Cove"
    if prefab_id == PREFAB_CHROME_ORB:
        return "Obsidian Basin"
    if prefab_id == PREFAB_GOLD_ORB:
        return "Brass Inlays"
    return "Entity"


@always_inline
def slab_tier_name(slab_bytes: UInt32) -> String:
    if Int(slab_bytes) <= SLAB_SMALL_BYTES:
        return String("1K")
    if Int(slab_bytes) <= SLAB_SMALL_2K_BYTES:
        return String("2K")
    if Int(slab_bytes) <= SLAB_MEDIUM_BYTES:
        return String("4K")
    return String("16K")
