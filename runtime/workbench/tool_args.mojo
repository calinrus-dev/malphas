"""Top-level JSON argument lookup for Workbench commands."""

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
