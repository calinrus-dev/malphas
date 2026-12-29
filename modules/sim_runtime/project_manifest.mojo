"""Project folder manifest: `malphas.project` parsing and the paths it names."""

from std.benchmark import keep
from std.utils import StaticTuple
from abi.host import HostIoTable


@fieldwise_init
struct ProjectIo(TrivialRegisterPassable):
    """152-byte ABI prefix matching pal/pal_project.h ProjectIo."""

    var base: HostIoTable
    var root: UInt64
    var tick: UInt64
    var generation: UInt32
    var status: Int32
    var message: StaticTuple[UInt8, 80]


@fieldwise_init
struct ProjectManifest(TrivialRegisterPassable):
    """Parsed malphas.project manifest (freestanding, zero heap allocations)."""

    var root: StaticTuple[UInt8, 256]
    var length: Int32
    var scenes: StaticTuple[UInt8, 256]
    var width: UInt32
    var height: UInt32

    @staticmethod
    def empty() -> Self:
        return Self(
            StaticTuple[UInt8, 256](fill=0), 0, StaticTuple[UInt8, 256](fill=0), 0, 0
        )


def _bytes_eq(text: Span[UInt8, _], lit: StaticString) -> Bool:
    var b = lit.as_bytes()
    if len(text) != len(b):
        return False
    for i in range(len(b)):
        if text[i] != b[i]:
            return False
    return True


def _valid_ident(text: Span[UInt8, _]) -> Bool:
    if len(text) < 1 or len(text) > 31:
        return False
    for i in range(len(text)):
        var c = Int(text[i])
        if not ((c >= 65 and c <= 90) or (c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 95 or c == 45):
            return False
    return True


def scene_name(text: Span[UInt8, _]) -> SIMD[DType.uint8, 32]:
    """At most 31 bytes, up to a zero or the comma of a list."""
    var name = SIMD[DType.uint8, 32](0)
    for i in range(min(len(text), 31)):
        if text[i] == 0 or text[i] == 44: break
        name[i] = text[i]
    return name


def _parse_dim(text: Span[UInt8, _]) -> UInt32:
    if len(text) < 1 or len(text) > 5:
        return 0
    var v = UInt32(0)
    for i in range(len(text)):
        var c = text[i]
        if c < 48 or c > 57:
            return 0
        v = v * 10 + UInt32(c - 48)
    return v if v <= 16384 else 0


def parse_project_manifest(mut spec: ProjectManifest, bytes: Pointer[UInt8, ImmAnyOrigin], size: Int) -> Bool:
    var data = Span(unsafe_ptr=bytes, length=size)
    var seen = 0
    var i = 0
    while i < size:
        var k = i
        while i < size and data[i] != 10:
            i += 1
        var end = i
        i += 1
        if end > k and data[end - 1] == 13:
            end -= 1
        if end == k or data[k] == 35:
            continue
        var eq = k
        while eq < end and data[eq] != 61:
            eq += 1
        if eq == k or eq + 1 >= end:
            return False
        var key = data[k:eq]
        var val = data[eq + 1 : end]
        var flag = 0
        if _bytes_eq(key, "schema"):
            if not _bytes_eq(val, "1"):
                return False
            flag = 1
        elif _bytes_eq(key, "scenes"):
            if len(val) > 255:
                return False
            var start = 0
            for j in range(len(val) + 1):
                if j == len(val) or val[j] == 44:
                    if not _valid_ident(val[start:j]):
                        return False
                    start = j + 1
                if j < len(val):
                    spec.scenes[j] = val[j]
            flag = 2
        elif _bytes_eq(key, "assets"):
            if not _valid_ident(val):
                return False
            flag = 4
        elif _bytes_eq(key, "systems"):
            if not _valid_ident(val):
                return False
            flag = 8
        elif _bytes_eq(key, "pak"):
            if not _valid_ident(val):
                return False
            flag = 64
        elif _bytes_eq(key, "width"):
            spec.width = _parse_dim(val)
            flag = 16
        elif _bytes_eq(key, "height"):
            spec.height = _parse_dim(val)
            flag = 32
        if flag == 0 or (seen & flag) != 0:
            return False
        seen |= flag
    return (seen & 63) == 63 and spec.width != 0 and spec.height != 0


def _append_bytes(mut dst: Array[UInt8, 304], mut pos: Int, src: Span[UInt8, _]):
    for i in range(min(len(src), 303 - pos)):
        dst[pos] = src[i]
        pos += 1


def read_project_manifest(
    mut spec: ProjectManifest, io_addr: UInt64, folder: Pointer[UInt8, ImmAnyOrigin], n: Int
) -> Bool:
    guard io_addr != 0 and n >= 1 and n <= 240 else:
        return False
    for i in range(n):
        var c = folder[unsafe_offset=i]
        if c < 32 or c == 127:
            return False
        spec.root[i] = c
    spec.length = Int32(n)
    var path = Array[UInt8, 304](fill=0)
    var pos = 0
    _append_bytes(path, pos, Span(unsafe_ptr=folder, length=n))
    _append_bytes(path, pos, StaticString("/malphas.project").as_bytes())
    var bytes = Array[UInt8, 4096](fill=0)
    var length = UInt64(0)
    var io = HostIoTable.at(io_addr).value()
    var rc = io.read_file_fn(
        path.unsafe_ptr().as_imm(),
        bytes.unsafe_ptr().unsafe_bitcast[NoneType]().unsafe_origin_cast[MutUntrackedOrigin](),
        4096,
        Pointer(to=length).unsafe_origin_cast[MutUntrackedOrigin](),
    )
    keep(length)
    var ok = rc == 0 and length <= 4096 and parse_project_manifest(spec, bytes.unsafe_ptr().as_imm(), Int(length))
    keep(bytes)
    return ok


def project_scene_path(spec: ProjectManifest, name: Span[UInt8, _]) -> Optional[Array[UInt8, 304]]:
    """Path of a declared scene as a C string, or None. An empty name is the first scene."""
    var start = 0
    var end = 0
    var scenes = Pointer(to=spec.scenes).unsafe_bitcast[UInt8]()
    while True:
        while spec.scenes[end] != 0 and spec.scenes[end] != 44:
            end += 1
        var found = Span(unsafe_ptr=scenes.unsafe_offset(start), length=end - start)
        if len(name) == 0 or StringSpan(unsafe_from_utf8=found) == StringSpan(unsafe_from_utf8=name):
            break
        if spec.scenes[end] == 0:
            return None
        end += 1
        start = end
    var out_buf = Array[UInt8, 304](fill=0)
    var pos = 0
    if spec.length > 0:
        var root = Pointer(to=spec.root).unsafe_bitcast[UInt8]()
        _append_bytes(out_buf, pos, Span(unsafe_ptr=root, length=Int(spec.length)))
        _append_bytes(out_buf, pos, StaticString("/").as_bytes())
    _append_bytes(out_buf, pos, Span(unsafe_ptr=scenes.unsafe_offset(start), length=end - start))
    _append_bytes(out_buf, pos, StaticString(".mscene").as_bytes())
    return out_buf^


def running_scene_path(io_addr: UInt64, root: Pointer[UInt8, ImmAnyOrigin], name: SIMD[DType.uint8, 32]) -> Optional[Array[UInt8, 304]]:
    """Path of a scene of the project in the folder `root`, or None for a name that its manifest does not list."""
    var length = 0; var size = 0
    while length <= 240 and root[unsafe_offset=length] != 0: length += 1
    while name[size] != 0: size += 1
    var spec = ProjectManifest.empty()
    if size == 0 or not read_project_manifest(spec, io_addr, root, length): return None
    return project_scene_path(spec, Span(unsafe_ptr=Pointer(to=name).unsafe_bitcast[UInt8](), length=size))


def project_file_path(root: Pointer[UInt8, ImmAnyOrigin], file: Span[UInt8, _]) -> Array[UInt8, 304]:
    """Path of a file of the project as a C string. `root` is the folder of the project, also as a C string."""
    var out_buf = Array[UInt8, 304](fill=0)
    var pos = 0
    while pos < 240 and root[unsafe_offset=pos] != 0:
        out_buf[pos] = root[unsafe_offset=pos]
        pos += 1
    _append_bytes(out_buf, pos, StaticString("/").as_bytes())
    _append_bytes(out_buf, pos, file)
    return out_buf^
