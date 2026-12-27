"""Top-level JSON argument lookup for Workbench commands."""

from abi.host import (
    KEY_DOWN, KEY_ENTER, KEY_LEFT, KEY_NONE, KEY_RIGHT, KEY_SPACE, KEY_TAB, KEY_UP, MOD_ALT, MOD_CTRL, MOD_SHIFT,
)
from ui.ui import ui_parse_f32_bytes
from workbench.command_types import EditorCommand
from workbench.state_fmt import LabelText, bytes_eq


@always_inline
def _is_ws(c: UInt8) -> Bool:
    return c == 32 or c == 9 or c == 10 or c == 13


def find_argument(
    ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan, unique: Bool = False
) -> Int:
    """Return the first argument offset, -1 if absent, or -2 for malformed or ambiguous input."""
    var kb = key.as_bytes()
    var klen = len(kb)
    if klen == 0 or length < klen + 4:
        return -1
    var found = -1
    var i = 0
    var depth = 0
    while i < length:
        var c = ptr[unsafe_offset=i]
        if c == 34:  # '"'
            var ks = i + 1
            var escaped = False
            i += 1
            while i < length and ptr[unsafe_offset=i] != 34:
                if ptr[unsafe_offset=i] == 92 and i + 1 < length:
                    escaped = True
                    i += 2
                else:
                    i += 1
            if i >= length:
                return -2
            var slen = i - ks
            i += 1
            var p = i
            while p < length and _is_ws(ptr[unsafe_offset=p]):
                p += 1
            if unique and escaped and p < length and ptr[unsafe_offset=p] == 58 and depth == 1:
                # The command protocol uses literal field names. Never mistake an escaped key for omission.
                return -2
            if p < length and ptr[unsafe_offset=p] == 58 and depth == 1 and slen == klen:
                var eq = True
                for j in range(klen):
                    if ptr[unsafe_offset=ks + j] != kb[j]:
                        eq = False
                        break
                if eq:
                    p += 1
                    while p < length and _is_ws(ptr[unsafe_offset=p]):
                        p += 1
                    if not unique:
                        return p
                    if found >= 0:
                        return -2
                    found = p
            continue
        if c == 123 or c == 91:  # '{' '['
            depth += 1
        elif (c == 125 or c == 93) and depth > 0:
            depth -= 1
        i += 1
    if unique and depth != 0:
        return -2
    return found


def read_uint32(ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, offset: Int) -> Int:
    """Parse one unsigned decimal argument without silently truncating a value or its suffix."""
    var pos = offset
    var index = 0
    if pos < 0:
        return -1
    while pos < length:
        var digit = Int(ptr[unsafe_offset=pos]) - 48
        if digit < 0 or digit > 9:
            break
        if pos > offset and index == 0:
            return -1
        index = index * 10 + digit
        if index > 0xFFFFFFFF:
            return -1
        pos += 1
    if pos == offset:
        return -1
    while pos < length and _is_ws(ptr[unsafe_offset=pos]):
        pos += 1
    if pos >= length or (ptr[unsafe_offset=pos] != 44 and ptr[unsafe_offset=pos] != 125):
        return -1
    return index


def parse_axis_arg(ptr: Pointer[UInt8, ImmAnyOrigin], length: Int) -> Int:
    """Parse an alignment/distribution axis ('x'/'y'/'z' or 0..2), or -1 if invalid."""
    var off = find_argument(ptr, length, "axis", True)
    guard off >= 0 and off < length else:
        return -1
    var c = ptr[unsafe_offset=off]
    if c == 34 and off + 2 < length and ptr[unsafe_offset=off + 2] == 34:
        var ch = ptr[unsafe_offset=off + 1]
        if ch == 120 or ch == 88: return 0
        if ch == 121 or ch == 89: return 1
        if ch == 122 or ch == 90: return 2
        return -1
    var n = read_uint32(ptr, length, off)
    return n if n >= 0 and n <= 2 else -1


def parse_opt_bool_arg(
    ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan, default_val: Bool = False
) -> Int:
    """Parse optional bool/0/1 JSON field; returns 0, 1, or -1 if malformed."""
    var off = find_argument(ptr, length, key, True)
    if off == -1:
        return 1 if default_val else 0
    guard off >= 0 and off < length else:
        return -1
    if off + 4 <= length and ptr[unsafe_offset=off] == 116 and ptr[unsafe_offset=off + 1] == 114 and ptr[unsafe_offset=off + 2] == 117 and ptr[unsafe_offset=off + 3] == 101:
        return 1
    if off + 5 <= length and ptr[unsafe_offset=off] == 102 and ptr[unsafe_offset=off + 1] == 97 and ptr[unsafe_offset=off + 2] == 108 and ptr[unsafe_offset=off + 3] == 115 and ptr[unsafe_offset=off + 4] == 101:
        return 0
    var n = read_uint32(ptr, length, off)
    return n if n == 0 or n == 1 else -1


def _key_code(name: Pointer[UInt8, ImmAnyOrigin], n: Int) -> UInt32:
    """Key code of a letter, a digit or a named key, or `KEY_NONE`."""
    if n == 1:
        var c = UInt32(name[])
        if c >= 97 and c <= 122:
            c -= 32
        return c if (c >= 65 and c <= 90) or (c >= 48 and c <= 57) else KEY_NONE
    if bytes_eq(name, n, "SPACE"): return KEY_SPACE
    if bytes_eq(name, n, "ENTER"): return KEY_ENTER
    if bytes_eq(name, n, "TAB"): return KEY_TAB
    if bytes_eq(name, n, "LEFT"): return KEY_LEFT
    if bytes_eq(name, n, "RIGHT"): return KEY_RIGHT
    if bytes_eq(name, n, "UP"): return KEY_UP
    if bytes_eq(name, n, "DOWN"): return KEY_DOWN
    return KEY_NONE


def parse_held_keys(ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, mut cmd: EditorCommand) -> Bool:
    """Parse the optional `keys` array: up to eight key codes into `cmd.tag`, and SHIFT, CTRL and ALT into `cmd.flags`."""
    var at = find_argument(ptr, length, "keys", True)
    if at == -1:
        return True
    guard at >= 0 and at < length and ptr[unsafe_offset=at] == 91 else:
        return False
    at += 1
    while at < length and ptr[unsafe_offset=at] != 93:
        var c = ptr[unsafe_offset=at]
        at += 1
        if c == 44 or _is_ws(c):
            continue
        var start = at
        while at < length and ptr[unsafe_offset=at] != 34:
            at += 1
        var name = ptr.unsafe_offset(start)
        var n = at - start
        at += 1
        if c != 34:
            return False
        if bytes_eq(name, n, "SHIFT"):
            cmd.flags |= UInt8(MOD_SHIFT)
        elif bytes_eq(name, n, "CTRL"):
            cmd.flags |= UInt8(MOD_CTRL)
        elif bytes_eq(name, n, "ALT"):
            cmd.flags |= UInt8(MOD_ALT)
        else:
            var code = _key_code(name, n)
            if code == KEY_NONE or cmd.tag_len == 8:
                return False
            cmd.tag[Int(cmd.tag_len)] = UInt8(code)
            cmd.tag_len += 1
    return at < length


def _json_hex4(ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, at: Int) -> Int:
    """Value of the four hexadecimal digits at `at`, or -1."""
    if at + 4 > length:
        return -1
    var value = 0
    for i in range(at, at + 4):
        var c = Int(ptr[unsafe_offset=i])
        if c >= 48 and c <= 57: value = value * 16 + c - 48
        elif (c | 32) >= 97 and (c | 32) <= 102: value = value * 16 + (c | 32) - 87
        else: return -1
    return value


def _json_get_str(
    ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan,
    out_buf: Pointer[UInt8, MutUntrackedOrigin], out_cap: Int, unique: Bool = False,
) -> Int:
    var p = find_argument(ptr, length, key, unique)
    if p < 0 or p >= length or ptr[unsafe_offset=p] != 34:
        return -1
    p += 1
    var w = 0
    while p < length and ptr[unsafe_offset=p] != 34:
        var ch = ptr[unsafe_offset=p]
        if ch == 92 and p + 1 < length:
            p += 1
            var esc = ptr[unsafe_offset=p]
            if esc == 110: ch = 10
            elif esc == 114: ch = 13
            elif esc == 116: ch = 9
            elif esc == 117:
                # Python's json.dumps writes every non-ASCII character this way.
                var code = _json_hex4(ptr, length, p + 1)
                p += 4
                if (code >> 10) == 0x36:
                    var low = -1
                    if p + 2 < length and ptr[unsafe_offset=p + 1] == 92 and ptr[unsafe_offset=p + 2] == 117:
                        low = _json_hex4(ptr, length, p + 3)
                    if (low >> 10) != 0x37:
                        return -1
                    code = 0x10000 + ((code & 0x3FF) << 10) + (low & 0x3FF)
                    p += 6
                if code <= 0 or (code >> 11) == 0x1B:
                    return -1
                var extra = 0 if code < 0x80 else (1 if code < 0x800 else (2 if code < 0x10000 else 3))
                ch = UInt8(code) if extra == 0 else UInt8(((0xFF00 >> (extra + 1)) & 0xFF) | (code >> (6 * extra)))
                while extra > 0:
                    if w + 1 < out_cap:
                        out_buf[unsafe_offset=w] = ch
                        w += 1
                    extra -= 1
                    ch = UInt8(0x80 | ((code >> (6 * extra)) & 0x3F))
            else: ch = esc
        if w + 1 < out_cap:
            out_buf[unsafe_offset=w] = ch
            w += 1
        p += 1
    if p >= length or ptr[unsafe_offset=p] != 34:
        return -1
    if out_cap > 0:
        out_buf[unsafe_offset=w] = 0
    return w


def json_text[cap: Int](
    ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan, unique: Bool = False
) -> LabelText[cap]:
    """A string argument of fewer than `cap` bytes. Empty when it is absent or malformed."""
    var text = LabelText[cap]()
    text.length = max(_json_get_str(ptr, length, key, text.buffer(), cap, unique), 0)
    return text^


def _json_get_f32(
    ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan, mut out_val: Float32
) -> Bool:
    """Parses decimal or scientific notation (e.g. 1.5, -2.5e-3) into Float32."""
    var p = find_argument(ptr, length, key)
    if p < 0 or p >= length:
        return False
    var e = p
    var exp_pos = -1
    while e < length:
        var c = ptr[unsafe_offset=e]
        if (c >= 48 and c <= 57) or c == 45 or c == 43 or c == 46:
            e += 1
        elif (c == 101 or c == 69) and exp_pos < 0:
            exp_pos = e
            e += 1
        else:
            break
    if e <= p:
        return False
    if exp_pos < 0:
        return ui_parse_f32_bytes(ptr.unsafe_offset(p), e - p, out_val)
    var mant: Float32 = 0.0
    if not ui_parse_f32_bytes(ptr.unsafe_offset(p), exp_pos - p, mant):
        return False
    var ep = exp_pos + 1
    var neg_e = False
    if ep < e and ptr[unsafe_offset=ep] == 45:
        neg_e = True; ep += 1
    elif ep < e and ptr[unsafe_offset=ep] == 43:
        ep += 1
    var ex = 0
    var dig = 0
    while ep < e and ptr[unsafe_offset=ep] >= 48 and ptr[unsafe_offset=ep] <= 57:
        ex = ex * 10 + Int(ptr[unsafe_offset=ep] - 48)
        dig += 1; ep += 1
    if dig == 0 or ex > 35:
        return False
    var v = Float64(mant)
    for _ in range(ex):
        v = v * 0.1 if neg_e else v * 10.0
    out_val = Float32(v)
    return True


def _json_get_u32(
    ptr: Pointer[UInt8, ImmAnyOrigin], length: Int, key: StringSpan, mut out_val: UInt32,
    optional: Bool = False,
) -> Bool:
    var offset = find_argument(ptr, length, key, True)
    if offset == -1:
        return optional
    var value = read_uint32(ptr, length, offset)
    if value < 0:
        return False
    out_val = UInt32(value)
    return True
