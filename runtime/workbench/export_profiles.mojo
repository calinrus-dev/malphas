"""Export profiles of a project: validation, the EXP1 config format and pack arguments.

The caller owns every buffer and does the file I/O. Paths are ASCII, relative to the project
folder, and hold no character that a shell or `argparse` treats specially.
"""

from abi.host import MALPHAS_ABI_VERSION
from vfs.archive import vfs_fnv1a_64_span

comptime EXPORT_PROFILE_CAPACITY: Int = 16
comptime EXPORT_NAME_BYTES: Int = 32
comptime EXPORT_PATH_BYTES: Int = 128
comptime EXPORT_CONFIG_BYTES: Int = 9216  # A full set with every text at its limit takes 9125
comptime EXPORT_PACK_ARGS_BYTES: Int = 160
comptime CHECKSUM_LINE_BYTES: Int = 23  # "fnv1a=", 16 hex digits and a newline


enum ExportTarget(TrivialRegisterPassable, Equatable):
    case linux_x64
    case win64_x64
    case android_arm64

    def label(self) -> StaticString:
        match self:
            case ExportTarget.linux_x64: return "linux_x64"
            case ExportTarget.win64_x64: return "win64_x64"
            case ExportTarget.android_arm64: return "android_arm64"

    @staticmethod
    def from_label(text: Span[UInt8, _]) -> Optional[Self]:
        if _equal(text, "linux_x64".as_bytes()): return ExportTarget.linux_x64
        if _equal(text, "win64_x64".as_bytes()): return ExportTarget.win64_x64
        if _equal(text, "android_arm64".as_bytes()): return ExportTarget.android_arm64
        return None


enum ExportBuildMode(TrivialRegisterPassable, Equatable):
    case debug
    case release
    case shipping

    def label(self) -> StaticString:
        match self:
            case ExportBuildMode.debug: return "debug"
            case ExportBuildMode.release: return "release"
            case ExportBuildMode.shipping: return "shipping"

    @staticmethod
    def from_label(text: Span[UInt8, _]) -> Optional[Self]:
        if _equal(text, "debug".as_bytes()): return ExportBuildMode.debug
        if _equal(text, "release".as_bytes()): return ExportBuildMode.release
        if _equal(text, "shipping".as_bytes()): return ExportBuildMode.shipping
        return None


enum ExportValidationError(TrivialRegisterPassable, Equatable):
    case ok
    case empty_name
    case invalid_path_chars
    case invalid_package_id
    case missing_entry_scene
    case duplicate_profile
    case capacity_full
    case corrupt_config


def _equal(a: Span[UInt8, _], b: Span[UInt8, _]) -> Bool:
    if len(a) != len(b): return False
    for i in range(len(a)):
        if a[i] != b[i]: return False
    return True


def _is_lower(c: UInt8) -> Bool:
    return c >= 97 and c <= 122


def _is_digit(c: UInt8) -> Bool:
    return c >= 48 and c <= 57


def _is_windows_device(part: Span[UInt8, _]) -> Bool:
    """Windows resolves these names to devices even with an extension."""
    var n = 0
    while n < len(part) and part[n] != 46: n += 1
    if n != 3 and n != 4: return False
    var a = part[0] | 32
    var b = part[1] | 32
    var c = part[2] | 32
    if n == 3:
        return ((a == 99 and b == 111 and c == 110) or (a == 112 and b == 114 and c == 110)
                or (a == 97 and b == 117 and c == 120) or (a == 110 and b == 117 and c == 108))
    return _is_digit(part[3]) and ((a == 99 and b == 111 and c == 109) or (a == 108 and b == 112 and c == 116))


def valid_path_component(part: Span[UInt8, _]) -> Bool:
    """Accept `[A-Za-z0-9._-]+` that no tool reads as an option, a parent folder or a device."""
    var n = len(part)
    # A leading `-` is an option. Windows drops a trailing `.`, and the rule also covers `.` and `..`.
    if n == 0 or part[0] == 45 or part[n - 1] == 46: return False
    for i in range(n):
        var c = part[i]
        if not (_is_lower(c | 32) and c >= 65) and not _is_digit(c) and c != 45 and c != 46 and c != 95:
            return False
    return not _is_windows_device(part)


def valid_relative_path(path: Span[UInt8, _]) -> Bool:
    """Accept components joined by single `/`. Absolute paths have an empty first component."""
    var start = 0
    for i in range(len(path) + 1):
        if i == len(path) or path[i] == 47:
            if not valid_path_component(path[start:i]): return False
            start = i + 1
    return True


def valid_package_id(id: Span[UInt8, _]) -> Bool:
    """Match `[a-z][a-z0-9_]*(\\.[a-z][a-z0-9_]*)+`."""
    var dots = 0
    var at_start = True
    for i in range(len(id)):
        var c = id[i]
        if at_start:
            if not _is_lower(c): return False
            at_start = False
        elif c == 46:
            dots += 1
            at_start = True
        elif not _is_lower(c) and not _is_digit(c) and c != 95:
            return False
    return dots > 0 and not at_start


struct ExportText[capacity: Int](Copyable, Movable):
    """Inline ASCII text. `assign` refuses text over `capacity` instead of truncating it."""

    var _bytes: Array[UInt8, Self.capacity]
    var _length: Int

    def __init__(out self):
        self._bytes = Array[UInt8, Self.capacity](fill=0)
        self._length = 0

    def assign(mut self, text: Span[UInt8, _]) -> Bool:
        if len(text) > Self.capacity: return False
        for i in range(len(text)): self._bytes[i] = text[i]
        self._length = len(text)
        return True

    def as_bytes(self) -> Span[UInt8, origin_of(self._bytes)]:
        return Span(self._bytes)[:self._length]


struct ExportProfile(Copyable, Movable):
    var target: ExportTarget
    var build_mode: ExportBuildMode
    var name: ExportText[EXPORT_NAME_BYTES]
    var output_dir: ExportText[EXPORT_PATH_BYTES]
    var entry_scene: ExportText[EXPORT_PATH_BYTES]
    var package_id: ExportText[EXPORT_PATH_BYTES]
    var strip_editor_symbols: Bool
    var compress_mpak: Bool
    var include_shaders: Bool
    var sign_release: Bool
    var abi_version: UInt32

    def __init__(out self, target: ExportTarget, build_mode: ExportBuildMode):
        """Start with the bundle contents `pack_project.py` produces for `build_mode`."""
        self.target = target
        self.build_mode = build_mode
        self.name = ExportText[EXPORT_NAME_BYTES]()
        self.output_dir = ExportText[EXPORT_PATH_BYTES]()
        self.entry_scene = ExportText[EXPORT_PATH_BYTES]()
        self.package_id = ExportText[EXPORT_PATH_BYTES]()
        self.strip_editor_symbols = True
        self.compress_mpak = build_mode != ExportBuildMode.debug
        self.include_shaders = True
        self.sign_release = False
        self.abi_version = MALPHAS_ABI_VERSION

    def set_text(
        mut self, name: Span[UInt8, _], output_dir: Span[UInt8, _], entry_scene: Span[UInt8, _],
        package_id: Span[UInt8, _],
    ) -> ExportValidationError:
        """Assign all four texts atomically, then validate. `capacity_full` leaves every field unchanged."""
        if (len(name) > EXPORT_NAME_BYTES or len(output_dir) > EXPORT_PATH_BYTES
                or len(entry_scene) > EXPORT_PATH_BYTES or len(package_id) > EXPORT_PATH_BYTES):
            return ExportValidationError.capacity_full
        _ = self.name.assign(name)
        _ = self.output_dir.assign(output_dir)
        _ = self.entry_scene.assign(entry_scene)
        _ = self.package_id.assign(package_id)
        return self.validate()

    def validate(self) -> ExportValidationError:
        var name = self.name.as_bytes()
        if len(name) == 0: return ExportValidationError.empty_name
        if not valid_path_component(name) or not valid_relative_path(self.output_dir.as_bytes()):
            return ExportValidationError.invalid_path_chars
        var scene = self.entry_scene.as_bytes()
        if len(scene) == 0: return ExportValidationError.missing_entry_scene
        if not valid_relative_path(scene): return ExportValidationError.invalid_path_chars
        var suffix = ".mscene".as_bytes()
        if len(scene) <= len(suffix) or not _equal(scene[len(scene) - len(suffix):], suffix):
            return ExportValidationError.missing_entry_scene
        var id = self.package_id.as_bytes()
        if (self.target == ExportTarget.android_arm64 or len(id) > 0) and not valid_package_id(id):
            return ExportValidationError.invalid_package_id
        return ExportValidationError.ok


struct _Writer[o: MutOrigin]:
    """Counts every byte but stores only those that fit."""

    var out_buf: Span[UInt8, Self.o]
    var pos: Int

    def __init__(out self, out_buf: Span[UInt8, Self.o]):
        self.out_buf = out_buf
        self.pos = 0

    def put_byte(mut self, c: UInt8):
        if self.pos < len(self.out_buf): self.out_buf[self.pos] = c
        self.pos += 1

    def put(mut self, text: Span[UInt8, _]):
        for i in range(len(text)): self.put_byte(text[i])

    def field(mut self, key: StaticString, value: Span[UInt8, _]):
        self.put(key.as_bytes())
        self.put(value)
        self.put_byte(10)

    def number(mut self, key: StaticString, value: UInt32):
        self.put(key.as_bytes())
        var divisor = UInt32(1)
        while value // divisor >= 10: divisor *= 10
        while divisor > 0:
            self.put_byte(UInt8(48 + value // divisor % 10))
            divisor //= 10
        self.put_byte(10)

    def written(self) -> Int:
        return self.pos if self.pos <= len(self.out_buf) else -1


struct _Reader[o: ImmOrigin]:
    """Reads `key=value` lines in the order `_Writer` emits them."""

    var data: Span[UInt8, Self.o]
    var pos: Int

    def __init__(out self, data: Span[UInt8, Self.o]):
        self.data = data
        self.pos = 0

    def field(mut self, key: StaticString) -> Optional[Span[UInt8, Self.o]]:
        var start = self.pos + key.byte_length()
        if start > len(self.data) or not _equal(self.data[self.pos:start], key.as_bytes()): return None
        var end = start
        while end < len(self.data) and self.data[end] != 10: end += 1
        if end == len(self.data): return None
        self.pos = end + 1
        return self.data[start:end]

    def number(mut self, key: StaticString) -> Optional[UInt32]:
        """Accept only the form `_Writer.number` emits: no sign, no leading zero."""
        var text = self.field(key)
        if not text: return None
        var digits = text.value()
        if len(digits) == 0 or len(digits) > 10 or (digits[0] == 48 and len(digits) > 1): return None
        var value = UInt64(0)
        for i in range(len(digits)):
            if not _is_digit(digits[i]): return None
            value = value * 10 + UInt64(digits[i] - 48)
        if value > 0xFFFFFFFF: return None
        return UInt32(value)


def _checksum_line(body: ImmSpan[UInt8, _]) -> Array[UInt8, CHECKSUM_LINE_BYTES]:
    var line = Array[UInt8, CHECKSUM_LINE_BYTES](fill=10)
    var key = "fnv1a=".as_bytes()
    for i in range(len(key)): line[i] = key[i]
    var hash = vfs_fnv1a_64_span(body)
    for i in range(16):
        var digit = UInt8((hash >> UInt64(60 - 4 * i)) & 15)
        line[len(key) + i] = digit + (UInt8(48) if digit < 10 else UInt8(87))
    return line^


def _write_profile(mut w: _Writer, profile: ExportProfile):
    w.field("target=", profile.target.label().as_bytes())
    w.field("mode=", profile.build_mode.label().as_bytes())
    w.field("name=", profile.name.as_bytes())
    w.field("output=", profile.output_dir.as_bytes())
    w.field("scene=", profile.entry_scene.as_bytes())
    w.field("package=", profile.package_id.as_bytes())
    w.number("strip_editor_symbols=", UInt32(profile.strip_editor_symbols))
    w.number("compress_mpak=", UInt32(profile.compress_mpak))
    w.number("include_shaders=", UInt32(profile.include_shaders))
    w.number("sign_release=", UInt32(profile.sign_release))
    w.number("abi=", profile.abi_version)


def _read_flag(mut r: _Reader, key: StaticString, mut flag: Bool) -> Bool:
    var value = r.number(key)
    if not value or value.value() > 1: return False
    flag = value.value() == 1
    return True


def _read_profile(mut r: _Reader) -> Optional[ExportProfile]:
    var target_text = r.field("target=")
    var mode_text = r.field("mode=")
    var name = r.field("name=")
    var output_dir = r.field("output=")
    var scene = r.field("scene=")
    var package_id = r.field("package=")
    if not target_text or not mode_text or not name or not output_dir or not scene or not package_id: return None
    var target = ExportTarget.from_label(target_text.value())
    var mode = ExportBuildMode.from_label(mode_text.value())
    if not target or not mode: return None
    var profile = ExportProfile(target.value(), mode.value())
    if profile.set_text(name.value(), output_dir.value(), scene.value(), package_id.value()) != ExportValidationError.ok:
        return None
    if not (_read_flag(r, "strip_editor_symbols=", profile.strip_editor_symbols)
            and _read_flag(r, "compress_mpak=", profile.compress_mpak)
            and _read_flag(r, "include_shaders=", profile.include_shaders)
            and _read_flag(r, "sign_release=", profile.sign_release)):
        return None
    var abi = r.number("abi=")
    if not abi: return None
    profile.abi_version = abi.value()
    return profile^


struct ExportProfileSet(Copyable, Movable, Sized):
    """Up to 16 valid profiles with unique names, in the order they were added."""

    var _profiles: Array[ExportProfile, EXPORT_PROFILE_CAPACITY]
    var _count: Int

    def __init__(out self):
        self._profiles = Array[ExportProfile, EXPORT_PROFILE_CAPACITY](
            fill=ExportProfile(ExportTarget.linux_x64, ExportBuildMode.debug))
        self._count = 0

    @staticmethod
    def default_linux() -> ExportProfile:
        var profile = ExportProfile(ExportTarget.linux_x64, ExportBuildMode.release)
        _ = profile.set_text(
            "linux-x64".as_bytes(), "dist/linux-x64".as_bytes(), "main.mscene".as_bytes(), "".as_bytes())
        return profile^

    @staticmethod
    def default_win64() -> ExportProfile:
        var profile = ExportProfile(ExportTarget.win64_x64, ExportBuildMode.release)
        _ = profile.set_text(
            "win64-x64".as_bytes(), "dist/win64-x64".as_bytes(), "main.mscene".as_bytes(), "".as_bytes())
        return profile^

    @staticmethod
    def default_android() -> ExportProfile:
        var profile = ExportProfile(ExportTarget.android_arm64, ExportBuildMode.release)
        _ = profile.set_text(
            "android-arm64".as_bytes(), "dist/android-arm64".as_bytes(), "main.mscene".as_bytes(),
            "com.example.game".as_bytes())
        return profile^

    @staticmethod
    def with_defaults() -> Self:
        var profiles = Self()
        _ = profiles.add(Self.default_linux())
        _ = profiles.add(Self.default_win64())
        _ = profiles.add(Self.default_android())
        return profiles^

    def __len__(self) -> Int:
        return self._count

    def at(self, index: Int) -> Optional[ExportProfile]:
        if index < 0 or index >= self._count: return None
        return self._profiles[index].copy()

    def find(self, name: Span[UInt8, _]) -> Int:
        """Index of the profile called `name`, or -1."""
        for i in range(self._count):
            if _equal(self._profiles[i].name.as_bytes(), name): return i
        return -1

    def add(mut self, profile: ExportProfile) -> ExportValidationError:
        var status = profile.validate()
        if status != ExportValidationError.ok: return status
        if self.find(profile.name.as_bytes()) >= 0: return ExportValidationError.duplicate_profile
        if self._count == EXPORT_PROFILE_CAPACITY: return ExportValidationError.capacity_full
        self._profiles[self._count] = profile.copy()
        self._count += 1
        return ExportValidationError.ok

    def remove(mut self, name: Span[UInt8, _]) -> Bool:
        var index = self.find(name)
        if index < 0: return False
        self._count -= 1
        for i in range(index, self._count): self._profiles[i] = self._profiles[i + 1].copy()
        return True

    def serialize[o: MutOrigin](self, out_buf: Span[UInt8, o]) -> Int:
        """Write the EXP1 config and return its size, or -1 if `out_buf` is too small."""
        var w = _Writer(out_buf)
        w.put("EXP1\n".as_bytes())
        w.number("count=", UInt32(self._count))
        for i in range(self._count): _write_profile(w, self._profiles[i])
        var body = w.written()
        if body < 0: return -1
        var line = _checksum_line(out_buf[:body])
        w.put(Span(line))
        return w.written()

    def deserialize(mut self, data: ImmSpan[UInt8, _]) -> ExportValidationError:
        """Replace the set with an EXP1 config, or return `corrupt_config` and keep it unchanged.

        Only bytes that `serialize` can produce are accepted. The checksum finds damage, not
        tampering, so each profile is validated again.
        """
        var body = len(data) - CHECKSUM_LINE_BYTES
        if body < 0: return ExportValidationError.corrupt_config
        var line = _checksum_line(data[:body])
        if not _equal(data[body:], Span(line)): return ExportValidationError.corrupt_config
        var r = _Reader(data[:body])
        var magic = r.field("EXP1")
        var count = r.number("count=")
        if not magic or len(magic.value()) != 0 or not count or count.value() > UInt32(EXPORT_PROFILE_CAPACITY):
            return ExportValidationError.corrupt_config
        var loaded = Self()
        for _ in range(Int(count.value())):
            var profile = _read_profile(r)
            if not profile or loaded.add(profile.value()) != ExportValidationError.ok:
                return ExportValidationError.corrupt_config
        if r.pos != body: return ExportValidationError.corrupt_config
        self = loaded^
        return ExportValidationError.ok


def pack_script_supports(profile: ExportProfile) -> Bool:
    """True when `pack_project.py` builds what `profile` asks for.

    The script has no target, signing, symbol or shader option: it packs for Linux, never signs,
    always strips the editor and ships shaders, and compresses the assets except in debug.
    """
    return (
        profile.target == ExportTarget.linux_x64
        and profile.abi_version == MALPHAS_ABI_VERSION
        and profile.strip_editor_symbols
        and profile.include_shaders
        and not profile.sign_release
        and profile.compress_mpak == (profile.build_mode != ExportBuildMode.debug)
    )


def format_pack_args[o: MutOrigin](profile: ExportProfile, out_buf: Span[UInt8, o]) -> Int:
    """Write `. --profile <debug|release> --out <dir>` and return its size.

    The arguments fit `scripts/pack_project.py` and `malphas pack`, run from the project folder.
    No argument contains a space, so splitting at spaces gives the argv. Shipping uses the script's
    `release` profile. Returns -1 for an invalid profile, one the script does not support, or a
    small buffer.
    """
    if profile.validate() != ExportValidationError.ok or not pack_script_supports(profile): return -1
    var w = _Writer(out_buf)
    w.put(". --profile ".as_bytes())
    w.put(("debug" if profile.build_mode == ExportBuildMode.debug else "release").as_bytes())
    w.put(" --out ".as_bytes())
    w.put(profile.output_dir.as_bytes())
    return w.written()
