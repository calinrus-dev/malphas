"""Workbench preferences for this working directory, outside scene and undo state."""
from std.utils import StaticTuple
from abi.host import HostIoTable
from workbench.project import ProjectSpec
from workbench.state_fmt import LabelText, bytes_eq, text_ptr, text_span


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
        var p = text_ptr(project.root)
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
        var table = HostIoTable.at(io_addr)
        if not table: return False
        ref io = table.value()
        var path = StaticString(".malphas-recent\0").unsafe_ptr()
        var list = LabelText[1024]()
        var size = UInt64(0)
        var rc = io.read_file(path, Span(list.bytes), size)
        var disk = Self.empty()
        var valid = rc == 0 and size <= 1024 and disk._parse(list.ptr(), Int(size))
        if not self.loaded and valid:
            self.folders = disk.folders
            self.count = disk.count
        self.loaded = True
        if not opened: return valid
        self._promote(opened.value())
        # A failed open cannot distinguish an absent file from an unreadable one.
        # Probe the host first, since older versions ignore the create-only flag.
        var create = rc == -1 and size == 0
        if create:
            if not io.can_create_only(): return False
        elif not valid:
            return False
        list.text("malphas-recent/1\n")
        for i in range(self.count):
            var folder = self.folders[i]
            list.text(text_span(folder.path, folder.length))
            list.text("\n")
        return io.write_file(path, list.span(), create) == 0
