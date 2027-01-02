"""Scene document helpers and a path-aware HostIoTable on real files."""
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import assert_true
from abi.host import FileEntry, FileTable, FrameState, HostIoTable
from ecs.world import ecs_get_telemetry
from test_core import _test_alloc_pages, _test_free_pages, _trk_addr
from workbench.commands import (
    CMD_FLAG_HAS_X, CMD_SET_TRANSFORM, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command,
)
from workbench.state import EditorWorldState

comptime WRITE_ATTEMPTS: Int = 0
comptime WRITE_FAILS: Int = 1
comptime FILE_TABLE: Int = 2  # Four words.


def disk_counter(i: Int) -> Pointer[UInt64, MutUntrackedOrigin]:
    return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr() + 64 + i * 8)


def _ptr(s: String) -> Pointer[UInt8, ImmAnyOrigin]:
    return Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(s.as_bytes().unsafe_ptr()))


def _write(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], n: UInt64, flags: UInt32) abi("C") -> Int32:
    if path[] == 0:
        return 1  # Create-only support probe.
    if path[] != 47:
        return 0  # Workspace files relative to the engine root are not under test.
    disk_counter(WRITE_ATTEMPTS)[] += 1
    if disk_counter(WRITE_FAILS)[] != 0:
        return -2
    if flags == 1 and external_call["access", Int32](path, Int32(0)) == 0:
        return -9
    var fd = external_call["creat", Int32](path, UInt32(420))
    if fd < 0:
        return -1
    var done = external_call["write", Int](fd, data, Int(n))
    _ = external_call["close", Int32](fd)
    return 0 if done == Int(n) else -1


def _read(path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64, out_n: Pointer[UInt64, MutUntrackedOrigin]) abi("C") -> Int32:
    if path[] != 47:
        return -1
    # openat ignores the directory fd for an absolute path, and `open` clashes with the stdlib declaration.
    var fd = external_call["openat", Int32](Int32(0), path, Int32(0))
    if fd < 0:
        return -1
    out_n[] = external_call["lseek", UInt64](fd, Int(0), Int32(2))
    _ = external_call["lseek", UInt64](fd, Int(0), Int32(0))
    var got = external_call["read", Int](fd, dst, Int(cap))
    _ = external_call["close", Int32](fd)
    if got < 0:
        return -3
    return 0 if out_n[] <= cap else -2


def _remove(root: Pointer[UInt8, ImmAnyOrigin], path: Pointer[UInt8, ImmAnyOrigin]) abi("C") -> Int32:
    var folder = external_call["openat", Int32](Int32(0), root, Int32(0))
    var rc = external_call["unlinkat", Int32](folder, path, Int32(0))
    _ = external_call["close", Int32](folder)
    return 0 if rc == 0 else -7


def _remove_locked(root: Pointer[UInt8, ImmAnyOrigin], path: Pointer[UInt8, ImmAnyOrigin]) abi("C") -> Int32:
    return -11


def _rename(
    root: Pointer[UInt8, ImmAnyOrigin], source: Pointer[UInt8, ImmAnyOrigin], target: Pointer[UInt8, ImmAnyOrigin], flags: UInt32
) abi("C") -> Int32:
    return -11


def _list(
    root: Pointer[UInt8, ImmAnyOrigin], folder: Pointer[UInt8, ImmAnyOrigin],
    entries: Optional[Pointer[FileEntry, MutUntrackedOrigin]], capacity: UInt32,
) abi("C") -> Int32:
    return -11


def disk_io(locked: Bool = False) -> HostIoTable:
    """`locked` refuses every delete, as Windows does for a file that another process holds."""
    # The counters share the tracker block with the one-file mock, so clear its bytes.
    disk_counter(WRITE_ATTEMPTS)[] = 0
    disk_counter(WRITE_FAILS)[] = 0
    var files = Int(disk_counter(FILE_TABLE))
    Pointer[FileTable, MutUntrackedOrigin](unsafe_from_address=files)[] = FileTable(_remove, _rename, _list, 0)
    if locked:
        Pointer[FileTable, MutUntrackedOrigin](unsafe_from_address=files)[].remove_file_fn = _remove_locked
    return HostIoTable(_read, _write, 0, 0, 0, UInt64(files))


def disk_temp_dir() raises -> String:
    var name = Array[UInt8, 27](fill=0)  # mkdtemp rewrites the template in place.
    var template = StaticString("/tmp/malphas-scene-XXXXXX").as_bytes()
    for i in range(len(template)):
        name[i] = template[i]
    assert_true(external_call["mkdtemp", Int](name.unsafe_ptr()) != 0)
    var out = String("")
    for i in range(len(template)):
        out += chr(Int(name[i]))
    return out


def disk_read(path: String) -> List[UInt8]:
    """Whole file, empty when missing."""
    var buf = _test_alloc_pages(1 << 22, 64).value()
    var n = UInt64(0)
    var out = List[UInt8]()
    var c = path + "\0"
    if _read(_ptr(c), buf, 1 << 22, Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=n)))) == 0:
        var bytes = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(buf))
        for i in range(Int(n)):
            out.append(bytes[unsafe_offset=i])
    _ = c.as_bytes()[0]
    _test_free_pages(buf, 1 << 22)
    return out^


def disk_exists(path: String) -> Bool:
    var c = path + "\0"
    var found = external_call["access", Int32](_ptr(c), Int32(0)) == 0
    _ = c.as_bytes()[0]
    return found


def disk_write(path: String, data: List[UInt8]) raises:
    var c = path + "\0"
    var fd = external_call["creat", Int32](c.as_bytes().unsafe_ptr(), UInt32(420))
    assert_true(fd >= 0)
    assert_true(external_call["write", Int](fd, data.unsafe_ptr(), len(data)) == len(data))
    _ = external_call["close", Int32](fd)


def put_u32[o: MutOrigin](data: Span[UInt8, o], at: Int, value: UInt32):
    for i in range(4):
        data[at + i] = UInt8((value >> UInt32(8 * i)) & 0xFF)


def disk_remove_dir(dir: String, files: List[String]):
    for f in files:
        var c = dir + "/" + f + "\0"
        _ = external_call["unlink", Int32](c.as_bytes().unsafe_ptr())
    var d = dir + "\0"
    _ = external_call["rmdir", Int32](d.as_bytes().unsafe_ptr())


def use_project(mut state: EditorWorldState, dir: String):
    var bytes = dir.as_bytes()
    for i in range(len(bytes)):
        state.document.project.root[i] = bytes[i]
    state.document.project.length = Int32(len(bytes))


def name_scene(mut state: EditorWorldState, name: String):
    var bytes = name.as_bytes()
    for i in range(len(bytes)):
        state.document.name[i] = bytes[i]
    state.document.name_len = Int32(len(bytes))
    state.document.untitled = False


def run(mut state: EditorWorldState, mut frame: FrameState, kind: UInt16, src: UInt8 = CMD_SRC_HUMAN) -> Bool:
    return editor_dispatch_command(state, frame, EditorCommand.make(kind, src), _test_alloc_pages, _test_free_pages).ok


def move_x(mut state: EditorWorldState, mut frame: FrameState, x: Float32, merge_key: UInt64 = 0) raises:
    var cmd = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_HUMAN)
    cmd.f0 = x
    cmd.flags = CMD_FLAG_HAS_X
    cmd.merge_key = merge_key
    assert_true(editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok)


def x_of(state: EditorWorldState) -> Float32:
    return ecs_get_telemetry(state.ecs.raw(), state.selected_entity_id).local_x
