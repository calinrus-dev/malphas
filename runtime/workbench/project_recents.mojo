"""Workbench preferences for this working directory, outside scene and undo state."""
from std.memory import OpaquePointer

from std.utils import StaticTuple
from abi.host import HostIoTable
from workbench.project import ProjectSpec
from workbench.state_fmt import bytes_eq, fmt_bytes, fmt_str


@fieldwise_init
struct RecentFolder(TrivialRegisterPassable):
    var path: StaticTuple[UInt8, 240]
    var length: Int

    @staticmethod
    def empty() -> Self:
        return Self(StaticTuple[UInt8, 240](fill=0), 0)

    def matches(self, p: Pointer[UInt8, ImmAnyOrigin], n: Int) -> Bool:
        if self.length != n: return False
        for i in range(n):
            if self.path[i] != p[unsafe_offset=i]: return False
        return True


@fieldwise_init
struct RecentProjects(TrivialRegisterPassable):
    var folders: StaticTuple[RecentFolder, 4]
    var count: Int
    var loaded: Bool

    @staticmethod
    def empty() -> Self:
        return Self(StaticTuple[RecentFolder, 4](fill=RecentFolder.empty()), 0, False)

    def _parse(mut self, data: Pointer[UInt8, ImmAnyOrigin], size: Int) -> Bool:
        var i = len(StaticString("malphas-recent/1\n").as_bytes())
        if size <= i or not bytes_eq(data, i, "malphas-recent/1\n"): return False
        while i < size:
            if self.count == 4: return False
            var start = i
            while i < size and data[unsafe_offset=i] != 10:
                var c = data[unsafe_offset=i]
                if c < 32 or c == 127 or i - start >= 240: return False
                self.folders[self.count].path[i - start] = c
                i += 1
            if i == size or i == start: return False
            self.folders[self.count].length = i - start
            self.count += 1
            i += 1
        return True

    def _promote(mut self, project: ProjectSpec):
        var n = Int(project.length)
        var p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=project.root)))
        var index = 0
        while index < self.count and not self.folders[index].matches(p, n):
            index += 1
        if index == self.count: self.count = min(4, self.count + 1)
        for i in range(min(index, 3), 0, -1):
            self.folders[i] = self.folders[i - 1]
        self.folders[0].length = n
        for i in range(n): self.folders[0].path[i] = project.root[i]

    def sync(mut self, io_addr: UInt64, opened: Optional[ProjectSpec] = None) -> Bool:
        """Load once for display. Recheck the file before every update, preserving session order on I/O errors."""
        if not opened and self.loaded: return True
        if io_addr == 0: return False
        var io = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(io_addr))[]
        var path = Array[UInt8, 24](fill=0)
        var n = 0
        fmt_str(Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(path.unsafe_ptr())), n, 23, ".malphas-recent")
        var name = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path.unsafe_ptr()))
        var buf = Array[UInt8, 1024](fill=0)
        var addr = Int(buf.unsafe_ptr())
        var size = UInt64(0)
        var rc = io.read_file_fn(name, OpaquePointer[MutUntrackedOrigin](unsafe_from_address=addr), 1024,
                                 Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=size))))
        var disk = Self.empty()
        var valid = rc == 0 and size <= 1024 and disk._parse(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=addr), Int(size))
        if not self.loaded and valid:
            self.folders = disk.folders
            self.count = disk.count
        self.loaded = True
        if not opened: return valid
        self._promote(opened.value())
        # A failed open cannot distinguish an absent file from an unreadable one.
        # Probe the host first, since older versions ignore the create-only flag.
        var create = rc == -1 and size == 0
        var data = OpaquePointer[ImmAnyOrigin](unsafe_from_address=addr)
        if create:
            if io.write_file_fn(name.unsafe_offset(n), data, 0, 1) != 1: return False
        elif not valid:
            return False
        var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=addr)
        var written = 0
        fmt_str(dst, written, 1024, "malphas-recent/1\n")
        for i in range(self.count):
            var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=self.folders[i].path)))
            fmt_bytes(dst, written, 1024, src, self.folders[i].length)
            fmt_str(dst, written, 1024, "\n")
        var ok = io.write_file_fn(name, data, UInt64(written), UInt32(create)) == 0
        _ = buf.unsafe_ptr()
        _ = path.unsafe_ptr()
        return ok
