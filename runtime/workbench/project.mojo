"""Project paths are relative to the manifest. The editor never changes the process directory."""
from std.sys import size_of
from std.utils import StaticTuple
from abi.host import FRAME_FLAG_PROJECT, FrameState, HostIoTable
from sim_runtime import ProjectIo
from workbench.state_fmt import LabelText, bytes_eq, text_span


def valid_scene_name(ptr: Pointer[UInt8, ImmAnyOrigin], n: Int) -> Bool:
    if n < 1 or n > 31:
        return False
    for i in range(n):
        var c = Int(ptr[unsafe_offset=i])
        if not ((c >= 65 and c <= 90) or (c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 95 or c == 45):
            return False
    # Windows resolves these basenames to devices even with an extension.
    if n == 3 or n == 4:
        var a = ptr[] | 32
        var b = ptr[unsafe_offset=1] | 32
        var c = ptr[unsafe_offset=2] | 32
        if n == 3:
            return not ((a == 99 and b == 111 and c == 110) or (a == 110 and b == 117 and c == 108)
                        or (a == 97 and b == 117 and c == 120) or (a == 112 and b == 114 and c == 110))
        if ptr[unsafe_offset=3] >= 48 and ptr[unsafe_offset=3] <= 57:
            return not ((a == 99 and b == 111 and c == 109) or (a == 108 and b == 112 and c == 116))
    return True


@fieldwise_init
struct ProjectSpec(TrivialRegisterPassable):
    var root: StaticTuple[UInt8, 256]
    var length: Int32
    var scenes: StaticTuple[UInt8, 256]
    var assets: StaticTuple[UInt8, 32]
    var systems: StaticTuple[UInt8, 32]
    var width: UInt32
    var height: UInt32
    var has_pack: Bool  # `pak=` names a scene pack

    @staticmethod
    def empty() -> Self:
        return Self(StaticTuple[UInt8, 256](fill=0), 0, StaticTuple[UInt8, 256](fill=0),
                    StaticTuple[UInt8, 32](fill=0), StaticTuple[UInt8, 32](fill=0), 0, 0, False)

    def path(self, file: Pointer[UInt8, ImmAnyOrigin], n: Int) -> Array[UInt8, 304]:
        var full = LabelText[304]()
        if self.length > 0:
            full.text(text_span(self.root, Int(self.length)))
            full.text("/")
        full.text(Span(unsafe_ptr=file, length=n))
        return full.bytes.copy()


def project_dimension(p: Pointer[UInt8, ImmAnyOrigin], n: Int) -> UInt32:
    if n < 1 or n > 5: return 0
    var v = UInt32(0)
    for i in range(n):
        var c = p[unsafe_offset=i]
        if c < 48 or c > 57: return 0
        v = v * 10 + UInt32(c - 48)
    return v if v <= 16384 else 0


def parse_project(mut spec: ProjectSpec, data: Pointer[UInt8, ImmAnyOrigin], size: Int) -> Bool:
    var seen = 0
    var i = 0
    while i < size:
        var k = i
        while i < size and data[unsafe_offset=i] != 10: i += 1
        var end = i
        i += 1
        if end > k and data[unsafe_offset=end - 1] == 13: end -= 1
        if end == k or data[unsafe_offset=k] == 35: continue
        var eq = k
        while eq < end and data[unsafe_offset=eq] != 61: eq += 1
        if eq == k or eq + 1 >= end: return False
        var key = data.unsafe_offset(k)
        var name_len = eq - k
        var value = data.unsafe_offset(eq + 1)
        var n = end - eq - 1
        var flag = 0
        if bytes_eq(key, name_len, "schema"):
            if not bytes_eq(value, n, "1"): return False
            flag = 1
        elif bytes_eq(key, name_len, "scenes"):
            if n > 255: return False
            var start = 0
            for j in range(n + 1):
                if j == n or value[unsafe_offset=j] == 44:
                    if not valid_scene_name(value.unsafe_offset(start), j - start): return False
                    start = j + 1
                if j < n: spec.scenes[j] = value[unsafe_offset=j]
            flag = 2
        elif bytes_eq(key, name_len, "assets") or bytes_eq(key, name_len, "systems"):
            if not valid_scene_name(value, n): return False
            flag = 4 if bytes_eq(key, name_len, "assets") else 8
            for j in range(n):
                if flag == 4: spec.assets[j] = value[unsafe_offset=j]
                else: spec.systems[j] = value[unsafe_offset=j]
        elif bytes_eq(key, name_len, "pak"):
            if not valid_scene_name(value, n): return False
            spec.has_pack = True
            flag = 64
        elif bytes_eq(key, name_len, "width"):
            spec.width = project_dimension(value, n)
            flag = 16
        elif bytes_eq(key, name_len, "height"):
            spec.height = project_dimension(value, n)
            flag = 32
        if flag == 0 or (seen & flag) != 0: return False
        seen |= flag
    return (seen & 63) == 63 and spec.width != 0 and spec.height != 0


def read_project(mut spec: ProjectSpec, io_addr: UInt64, folder: Pointer[UInt8, ImmAnyOrigin], n: Int) -> Bool:
    var io = HostIoTable.at(io_addr)
    if not io or n < 1 or n > 240: return False
    for i in range(n):
        var c = folder[unsafe_offset=i]
        if c < 32 or c == 127: return False
        spec.root[i] = c
    spec.length = Int32(n)
    var name = StaticString("malphas.project").as_bytes()
    var path = spec.path(name.unsafe_ptr(), len(name))
    var bytes = Array[UInt8, 4096](fill=0)
    var length = UInt64(0)
    var rc = io.value().read_file(path.unsafe_ptr().as_imm(), Span(bytes), length)
    return rc == 0 and length <= 4096 and parse_project(spec, bytes.unsafe_ptr().as_imm(), Int(length))


def _project_service(frame: FrameState) -> Optional[ProjectIo]:
    """The table of the project launcher, which extends the I/O table of the frame."""
    comptime assert size_of[ProjectIo]() == 152
    if (frame.frame_flags & FRAME_FLAG_PROJECT) == 0 or frame.io_table_ptr == 0:
        return None
    return Pointer[ProjectIo, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]


def _launched_root(service: ProjectIo) -> Pointer[UInt8, ImmAnyOrigin]:
    """The folder of the launched project as a C string. Only while `root` is not 0."""
    return Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(service.root))


def launched_project_io(project: ProjectSpec, frame: FrameState) -> Optional[ProjectIo]:
    """The table of the launcher if it started Workbench with `project`."""
    var launched = _project_service(frame)
    if not launched:
        return None
    var service = launched.value()
    var n = Int(project.length)
    if service.root == 0 or n == 0:
        return None
    var root = _launched_root(service)
    for i in range(n):
        if project.root[i] != root[unsafe_offset=i]: return None
    if root[unsafe_offset=n] != 0: return None
    return service
