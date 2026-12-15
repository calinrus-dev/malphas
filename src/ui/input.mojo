from std.sys import size_of
from std.utils import StaticTuple

# Binary-identical 16B input event & normalized key/modifier constants.
comptime UI_EVENT_NONE: UInt32 = 0
comptime UI_EVENT_POINTER_MOV: UInt32 = 1
comptime UI_EVENT_POINTER_BTN: UInt32 = 2
comptime UI_EVENT_KEY: UInt32 = 3
comptime UI_EVENT_RESIZE: UInt32 = 4
comptime UI_EVENT_TEXT_CHAR: UInt32 = 5
comptime UI_EVENT_POINTER_SCROLL: UInt32 = 6
comptime UI_EVENT_KEY_UP: UInt32 = 7

comptime UI_KEY_ESC: UInt32 = 1
comptime UI_KEY_ENTER: UInt32 = 2
comptime UI_KEY_BACKSPACE: UInt32 = 3
comptime UI_KEY_DELETE: UInt32 = 4
comptime UI_KEY_TAB: UInt32 = 5
comptime UI_KEY_SPACE: UInt32 = 6
comptime UI_KEY_LEFT: UInt32 = 7
comptime UI_KEY_RIGHT: UInt32 = 8
comptime UI_KEY_UP: UInt32 = 9
comptime UI_KEY_DOWN: UInt32 = 10
comptime UI_KEY_HOME: UInt32 = 11
comptime UI_KEY_END: UInt32 = 12

comptime UI_MOD_SHIFT: UInt32 = 1
comptime UI_MOD_CTRL: UInt32 = 2
comptime UI_MOD_ALT: UInt32 = 4

comptime UI_BTN_LEFT: UInt32 = 1
comptime UI_BTN_MIDDLE: UInt32 = 2
comptime UI_BTN_RIGHT: UInt32 = 3
comptime UI_BTN_RELEASE_BIT: UInt32 = 0x100

comptime UI_CURSOR_DEFAULT: UInt32 = 0
comptime UI_CURSOR_POINTER: UInt32 = 1
comptime UI_CURSOR_TEXT: UInt32 = 2
comptime UI_CURSOR_RESIZE_EW: UInt32 = 3
comptime UI_CURSOR_RESIZE_NS: UInt32 = 4
comptime UI_CURSOR_GRAB: UInt32 = 5
comptime UI_CURSOR_GRABBING: UInt32 = 6
comptime UI_CURSOR_CROSSHAIR: UInt32 = 7
comptime UI_TEXT_CAP: Int = 256


@fieldwise_init
struct UiInputEvent(TrivialRegisterPassable):
    """16-byte standalone input event mirror (kind, code, x, y)."""
    var kind: UInt32
    var code: UInt32
    var x: Float32
    var y: Float32


@always_inline
def ui_id(label: String, salt: UInt64 = 0) -> UInt64:
    var h: UInt64 = 0xCBF29CE484222325 ^ salt
    var span = label.as_bytes()
    for i in range(len(span)):
        h ^= UInt64(span[i]); h *= 0x00000100000001B3
    return h if h != 0 else 1

@always_inline
def ui_id_u64(base: UInt64, index: UInt64) -> UInt64:
    var h = (base ^ (index * 0x9E3779B97F4A7C15)) * 0xBF58476D1CE4E5B9
    h ^= h >> 31
    return h if h != 0 else 1


def _ui_put_ascii(out_buf: Pointer[UInt8, MutUntrackedOrigin], pos: Int, cap: Int, s: StringLiteral) -> Int:
    var p = pos; var b = s.as_bytes()
    for i in range(len(b)):
        if p < cap:
            out_buf[unsafe_offset=p] = b[i]; p += 1
    return p


def ui_format_f32_into(val: Float32, decimals: Int, out_buf: Pointer[UInt8, MutUntrackedOrigin], cap: Int) -> Int:
    """Fixed-point ASCII formatting; NaN/Inf spelled out, |v| >= 1e15 in m.ddde<exp> form (never overflows Int64)."""
    if cap <= 0:
        return 0
    var pos = 0; var v = val
    if v != v:
        return _ui_put_ascii(out_buf, 0, cap, "NaN")
    if v < 0.0:
        out_buf[unsafe_offset=pos] = 45; pos += 1; v = -v
    if v > 3.4028234663852886e38:
        return _ui_put_ascii(out_buf, pos, cap, "Inf")
    if v >= 1e15:
        var m = Float64(v); var e = 0
        while m >= 10.0:
            m /= 10.0; e += 1
        pos += ui_format_f32_into(Float32(m), decimals, Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(out_buf) + pos), cap - pos)
        pos = _ui_put_ascii(out_buf, pos, cap, "e")
        if pos + 1 < cap:
            out_buf[unsafe_offset=pos] = UInt8(48 + e // 10); out_buf[unsafe_offset=pos + 1] = UInt8(48 + e % 10); pos += 2
        return pos
    var dec = min(max(decimals, 0), 4)
    var scale: Int64 = 1
    for _ in range(dec):
        scale *= 10
    var scaled = Int64(Float64(v) * Float64(scale) + 0.5)
    var whole = scaled // scale; var frac = scaled % scale
    var rev = StaticTuple[UInt8, 24](fill=0); var n_w = 0
    if whole == 0:
        rev[0] = 48; n_w = 1
    else:
        var tmp = whole
        while tmp > 0 and n_w < 24:
            rev[n_w] = UInt8(48 + Int(tmp % 10)); tmp //= 10; n_w += 1
    for i in range(n_w):
        if pos < cap:
            out_buf[unsafe_offset=pos] = rev[n_w - 1 - i]; pos += 1
    if dec > 0 and pos < cap:
        out_buf[unsafe_offset=pos] = 46; pos += 1
        var f_rev = StaticTuple[UInt8, 8](fill=48); var tmp_f = frac
        for i in range(dec):
            f_rev[i] = UInt8(48 + Int(tmp_f % 10)); tmp_f //= 10
        for i in range(dec):
            if pos < cap:
                out_buf[unsafe_offset=pos] = f_rev[dec - 1 - i]; pos += 1
    return pos


def ui_parse_f32_bytes(ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, mut out_val: Float32) -> Bool:
    var i = 0
    while i < length and ptr[unsafe_offset=i] == 32:
        i += 1
    if i >= length:
        return False
    var neg = False
    if ptr[unsafe_offset=i] == 45:
        neg = True; i += 1
    elif ptr[unsafe_offset=i] == 43:
        i += 1
    var acc: Float64 = 0.0; var digits = 0
    while i < length and ptr[unsafe_offset=i] >= 48 and ptr[unsafe_offset=i] <= 57:
        acc = acc * 10.0 + Float64(ptr[unsafe_offset=i] - 48); digits += 1; i += 1
    if i < length and ptr[unsafe_offset=i] == 46:
        i += 1; var place: Float64 = 0.1
        while i < length and ptr[unsafe_offset=i] >= 48 and ptr[unsafe_offset=i] <= 57:
            acc += Float64(ptr[unsafe_offset=i] - 48) * place; place *= 0.1; digits += 1; i += 1
    while i < length and ptr[unsafe_offset=i] == 32:
        i += 1
    if digits == 0 or i != length or acc > 3.4028234663852886e38:
        return False
    out_val = Float32(-acc if neg else acc)
    return True


struct TextEditState(Copyable, Movable):
    var buf: StaticTuple[UInt8, UI_TEXT_CAP]
    var length: Int32
    var cursor: Int32
    var owner_id: UInt64
    var active: Bool
    var changed: Bool
    var committed: Bool
    var cancelled: Bool

    def __init__(out self):
        self.buf = StaticTuple[UInt8, UI_TEXT_CAP](fill=0)
        self.length = 0; self.cursor = 0; self.owner_id = 0
        self.active = False; self.changed = False; self.committed = False; self.cancelled = False

    def begin(mut self, owner_id: UInt64, init_ptr: Pointer[UInt8, ImmutAnyOrigin], init_len: Int):
        var n = min(max(init_len, 0), UI_TEXT_CAP - 1)
        for i in range(n):
            self.buf[i] = init_ptr[unsafe_offset=i]
        self.buf[n] = 0; self.length = Int32(n); self.cursor = Int32(n)
        self.owner_id = owner_id; self.active = True
        self.changed = False; self.committed = False; self.cancelled = False

    def begin_f32(mut self, owner_id: UInt64, value: Float32, decimals: Int = 2):
        var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=self.buf)))
        var n = ui_format_f32_into(value, decimals, p, UI_TEXT_CAP - 1)
        self.buf[n] = 0; self.length = Int32(n); self.cursor = Int32(n)
        self.owner_id = owner_id; self.active = True
        self.changed = False; self.committed = False; self.cancelled = False

    def insert_char(mut self, ch: UInt8):
        if ch < 32 or ch > 126 or Int(self.length) >= UI_TEXT_CAP - 1:
            return
        var cur = Int(self.cursor); var i = Int(self.length)
        while i > cur:
            self.buf[i] = self.buf[i - 1]; i -= 1
        self.buf[cur] = ch; self.length += 1; self.cursor += 1
        self.buf[Int(self.length)] = 0; self.changed = True

    def backspace(mut self):
        var cur = Int(self.cursor)
        if cur <= 0:
            return
        for i in range(cur - 1, Int(self.length) - 1):
            self.buf[i] = self.buf[i + 1]
        self.length -= 1; self.cursor -= 1; self.buf[Int(self.length)] = 0; self.changed = True

    def delete_forward(mut self):
        var cur = Int(self.cursor); var ln = Int(self.length)
        if cur >= ln:
            return
        for i in range(cur, ln - 1):
            self.buf[i] = self.buf[i + 1]
        self.length -= 1; self.buf[Int(self.length)] = 0; self.changed = True

    def parse_f32(self, mut out_val: Float32) -> Bool:
        return ui_parse_f32_bytes(Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=self.buf))), Int(self.length), out_val)


struct UiInputState(Copyable, Movable):
    var hot_id: UInt64
    var active_id: UInt64
    var focused_id: UInt64
    var hover_consumed: Bool
    var keyboard_consumed: Bool
    var cursor_shape: UInt32
    var mouse_x: Float32
    var mouse_y: Float32
    var prev_mouse_x: Float32
    var prev_mouse_y: Float32
    var mouse_dx: Float32
    var mouse_dy: Float32
    var scroll_x: Float32
    var scroll_y: Float32
    var mouse_down_mask: UInt32
    var mouse_pressed_mask: UInt32
    var mouse_released_mask: UInt32
    var modifiers: UInt32
    var time_seconds: Float32
    var last_click_time: Float32
    var last_click_x: Float32
    var last_click_y: Float32
    var double_clicked: Bool
    var drag_origin_x: Float32
    var drag_origin_y: Float32
    var drag_start_val: Float32
    var drag_moved: Bool
    var keys_pressed: StaticTuple[UInt32, 16]
    var keys_pressed_count: Int32
    var text_chars: StaticTuple[UInt8, 32]
    var text_chars_count: Int32
    var edit_ops: StaticTuple[UInt32, 32]
    var edit_ops_count: Int32
    var text_edit: TextEditState

    def __init__(out self):
        self.hot_id = 0; self.active_id = 0; self.focused_id = 0
        self.hover_consumed = False; self.keyboard_consumed = False
        self.cursor_shape = UI_CURSOR_DEFAULT
        self.mouse_x = 0.0; self.mouse_y = 0.0; self.prev_mouse_x = 0.0; self.prev_mouse_y = 0.0
        self.mouse_dx = 0.0; self.mouse_dy = 0.0; self.scroll_x = 0.0; self.scroll_y = 0.0
        self.mouse_down_mask = 0; self.mouse_pressed_mask = 0; self.mouse_released_mask = 0
        self.modifiers = 0; self.time_seconds = 0.0; self.last_click_time = -10.0
        self.last_click_x = 0.0; self.last_click_y = 0.0; self.double_clicked = False
        self.drag_origin_x = 0.0; self.drag_origin_y = 0.0; self.drag_start_val = 0.0; self.drag_moved = False
        self.keys_pressed = StaticTuple[UInt32, 16](fill=0); self.keys_pressed_count = 0
        self.text_chars = StaticTuple[UInt8, 32](fill=0); self.text_chars_count = 0
        self.edit_ops = StaticTuple[UInt32, 32](fill=0); self.edit_ops_count = 0
        self.text_edit = TextEditState()

    @always_inline
    def mouse_down(self, btn: UInt32) -> Bool: return (self.mouse_down_mask & (UInt32(1) << btn)) != 0
    @always_inline
    def mouse_pressed(self, btn: UInt32) -> Bool: return (self.mouse_pressed_mask & (UInt32(1) << btn)) != 0
    @always_inline
    def mouse_released(self, btn: UInt32) -> Bool: return (self.mouse_released_mask & (UInt32(1) << btn)) != 0

    def key_pressed(self, key: UInt32) -> Bool:
        for i in range(Int(self.keys_pressed_count)):
            if self.keys_pressed[i] == key:
                return True
        return False


def ui_input_begin_frame(
    mut inp: UiInputState, events_ptr: Optional[Pointer[UiInputEvent, ImmutAnyOrigin]],
    event_count: Int, time_seconds: Float32, modifiers: UInt32 = 0,
):
    inp.hot_id = 0; inp.hover_consumed = False; inp.keyboard_consumed = False
    inp.cursor_shape = UI_CURSOR_DEFAULT
    inp.prev_mouse_x = inp.mouse_x; inp.prev_mouse_y = inp.mouse_y
    inp.scroll_x = 0.0; inp.scroll_y = 0.0
    inp.mouse_pressed_mask = 0; inp.mouse_released_mask = 0; inp.double_clicked = False
    inp.keys_pressed_count = 0; inp.text_chars_count = 0; inp.edit_ops_count = 0
    inp.time_seconds = time_seconds; inp.modifiers = modifiers
    inp.text_edit.changed = False; inp.text_edit.committed = False; inp.text_edit.cancelled = False
    if events_ptr and event_count > 0:
        var evs = events_ptr.value()
        for i in range(event_count):
            var ev = evs[unsafe_offset=i]
            if ev.kind == UI_EVENT_POINTER_MOV:
                inp.mouse_x = ev.x; inp.mouse_y = ev.y
            elif ev.kind == UI_EVENT_POINTER_BTN:
                inp.mouse_x = ev.x; inp.mouse_y = ev.y
                var is_rel = (ev.code & UI_BTN_RELEASE_BIT) != 0
                var btn = ev.code & 0xFF
                if not is_rel and (btn == 4 or btn == 5):
                    inp.scroll_y += Float32(1.0) if btn == 4 else Float32(-1.0)
                elif btn >= 1 and btn <= 3:
                    var bit = UInt32(1) << btn
                    if is_rel:
                        inp.mouse_down_mask &= ~bit; inp.mouse_released_mask |= bit
                    else:
                        if (inp.mouse_down_mask & bit) == 0:
                            inp.mouse_pressed_mask |= bit
                            if btn == UI_BTN_LEFT:
                                var dt = time_seconds - inp.last_click_time
                                if dt >= 0.0 and dt <= 0.35 and abs(ev.x - inp.last_click_x) <= 6.0 and abs(ev.y - inp.last_click_y) <= 6.0:
                                    inp.double_clicked = True; inp.last_click_time = -10.0
                                else:
                                    inp.last_click_time = time_seconds; inp.last_click_x = ev.x; inp.last_click_y = ev.y
                        inp.mouse_down_mask |= bit
            elif ev.kind == UI_EVENT_POINTER_SCROLL:
                inp.scroll_x += ev.x; inp.scroll_y += ev.y
            elif ev.kind == UI_EVENT_KEY:
                if Int(inp.keys_pressed_count) < 16:
                    inp.keys_pressed[Int(inp.keys_pressed_count)] = ev.code; inp.keys_pressed_count += 1
                if Int(inp.edit_ops_count) < 32:
                    inp.edit_ops[Int(inp.edit_ops_count)] = ev.code & 0xFFFF; inp.edit_ops_count += 1
            elif ev.kind == UI_EVENT_TEXT_CHAR:
                if ev.code >= 32 and ev.code <= 126:
                    if Int(inp.text_chars_count) < 32:
                        inp.text_chars[Int(inp.text_chars_count)] = UInt8(ev.code); inp.text_chars_count += 1
                    if Int(inp.edit_ops_count) < 32:
                        inp.edit_ops[Int(inp.edit_ops_count)] = 0x10000 | (ev.code & 0xFF); inp.edit_ops_count += 1
    inp.mouse_dx = inp.mouse_x - inp.prev_mouse_x
    inp.mouse_dy = inp.mouse_y - inp.prev_mouse_y


def ui_input_process_text_edit(mut inp: UiInputState):
    """Replays buffered text chars and navigation keys in exact FIFO order."""
    if not inp.text_edit.active:
        return
    inp.keyboard_consumed = True
    for i in range(Int(inp.edit_ops_count)):
        var op = inp.edit_ops[i]
        if (op & 0x10000) != 0:
            inp.text_edit.insert_char(UInt8(op & 0xFF))
            continue
        var k = op & 0xFFFF
        if k == UI_KEY_BACKSPACE: inp.text_edit.backspace()
        elif k == UI_KEY_DELETE: inp.text_edit.delete_forward()
        elif k == UI_KEY_LEFT and inp.text_edit.cursor > 0: inp.text_edit.cursor -= 1
        elif k == UI_KEY_RIGHT and inp.text_edit.cursor < inp.text_edit.length: inp.text_edit.cursor += 1
        elif k == UI_KEY_HOME: inp.text_edit.cursor = 0
        elif k == UI_KEY_END: inp.text_edit.cursor = inp.text_edit.length
        elif k == UI_KEY_ENTER:
            inp.text_edit.committed = True; inp.text_edit.active = False; inp.focused_id = 0; break
        elif k == UI_KEY_ESC:
            inp.text_edit.cancelled = True; inp.text_edit.active = False; inp.focused_id = 0; break


def verify_ui_input_layouts():
    comptime assert size_of[UiInputEvent]() == 16, "UiInputEvent must be 16 bytes"
