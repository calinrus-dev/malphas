"""Loads the baked font atlas for the Player and Workbench, and keeps its pages in the Player until the host copies them."""

from std.memory import OpaquePointer
from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from ui.ui import UiFontMetrics

comptime _HEADER_BYTES: UInt64 = 416
comptime _ADVANCES_AT: Int = 32
comptime _MIN_SIDE: UInt32 = 256
comptime _MAX_SIDE: UInt32 = 2048
comptime _MAX_FILE_BYTES: UInt64 = 32 * 1024 * 1024
comptime _FLAG_R8: UInt32 = 1


@always_inline
def _whole_pages(bytes: UInt64) -> UInt64:
    return (bytes + 4095) & ~UInt64(4095)


@fieldwise_init
struct FontAtlas(TrivialRegisterPassable):
    """RGBA8 pages of a font atlas, which the caller frees."""

    var pages: OpaquePointer[MutUntrackedOrigin]
    var bytes: UInt64
    var width: UInt32
    var height: UInt32


def load_font_atlas(
    io: HostIoTable, mut metrics: UiFontMetrics, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Optional[FontAtlas]:
    """Reads `ui_atlas.mui` of a package, or else of a checkout. Without a valid file `metrics` stays as it is."""
    var packaged = _load(io, StaticString("assets/ui_atlas.mui\0"), metrics, alloc_fn, free_fn)
    if packaged:
        return packaged
    return _load(io, StaticString("deps/stolas/assets/ui_atlas.mui\0"), metrics, alloc_fn, free_fn)


def _load(
    io: HostIoTable, path: StaticString, mut metrics: UiFontMetrics, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Optional[FontAtlas]:
    var size = io.file_size(path.unsafe_ptr())
    if size < _HEADER_BYTES or size > _MAX_FILE_BYTES:
        return None
    var capacity = _whole_pages(size)
    var file = alloc_fn(capacity, 64)
    if not file:
        return None
    var atlas = Optional[FontAtlas](None)
    var data = Span(unsafe_ptr=file.value().unsafe_bitcast[UInt8](), length=Int(capacity))
    var got = UInt64(0)
    if io.read_file(path.unsafe_ptr(), data, got) == 0:
        atlas = _expand(data[: Int(got)], metrics, alloc_fn)
    free_fn(file.value(), capacity)
    return atlas


def _expand(data: Span[UInt8, _], mut metrics: UiFontMetrics, alloc_fn: AllocPagesFn) -> Optional[FontAtlas]:
    """Checks an untrusted file and copies its texels to new pages, with a single channel repeated in all four."""
    if UInt64(len(data)) < _HEADER_BYTES:
        return None
    var magic = StaticString("MUIA0001").as_bytes()
    for i in range(8):
        if data[i] != magic[i]:
            return None
    var head = data.unsafe_ptr().unsafe_offset(8).unsafe_bitcast[UInt32]()
    var width = head[unsafe_offset=1]
    var height = head[unsafe_offset=2]
    if head[unsafe_offset=0] != 1 or min(width, height) < _MIN_SIDE or max(width, height) > _MAX_SIDE:
        return None
    var texels = UInt64(width) * UInt64(height)
    var is_r8 = head[unsafe_offset=4] & _FLAG_R8 != 0
    if UInt64(len(data)) - _HEADER_BYTES < (texels if is_r8 else texels * 4):
        return None
    var bytes = _whole_pages(texels * 4)
    var pages = alloc_fn(bytes, 64)
    if not pages:
        return None

    metrics.load_baked(data.unsafe_ptr().unsafe_offset(_ADVANCES_AT).unsafe_bitcast[Float32]().as_imm())
    var source = data.unsafe_ptr().unsafe_offset(Int(_HEADER_BYTES))
    var target = pages.value().unsafe_bitcast[UInt32]()
    if is_r8:
        for i in range(Int(texels)):
            target[unsafe_offset=i] = UInt32(source[unsafe_offset=i]) * 0x01010101
    else:
        var colors = source.unsafe_bitcast[UInt32]()
        for i in range(Int(texels)):
            target[unsafe_offset=i] = colors[unsafe_offset=i]
    return FontAtlas(pages.value(), bytes, width, height)


enum HudFontState(TrivialRegisterPassable, Equatable):
    case unread
    case offered  # The pages wait for the host, which copies them after the tick and clears `ui_atlas_dirty`.
    case ready
    case missing


struct HudFont(Movable):
    """The font atlas of the Player. The renderer keeps the texture, also when the core reloads."""

    var state: HudFontState
    var atlas: Optional[FontAtlas]

    def __init__(out self):
        self.state = HudFontState.unread
        self.atlas = None

    def prepare(mut self, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
        """Whether this frame can draw glyphs from the atlas. The first call reads the file and offers it to the host."""
        if self.state == HudFontState.unread:
            var io = frame.io_table()
            if io:
                var metrics = UiFontMetrics()
                self.atlas = load_font_atlas(io.value(), metrics, alloc_fn, free_fn)
            if not self.atlas:
                self.state = HudFontState.missing
                return False
            var atlas = self.atlas.value()
            frame.ui_atlas_rgba_ptr = UInt64(Int(atlas.pages))
            frame.ui_atlas_dirty = (atlas.height << 16) | atlas.width
            self.state = HudFontState.offered
            return True
        if self.state == HudFontState.offered and frame.ui_atlas_dirty == 0:
            self.release(frame, free_fn)
            self.state = HudFontState.ready
        return self.state == HudFontState.ready

    def release(mut self, mut frame: FrameState, free_fn: FreePagesFn):
        """Frees pages that are still on offer, and clears the fields of the frame that name them."""
        if self.atlas:
            free_fn(self.atlas.value().pages, self.atlas.value().bytes)
            self.atlas = None
            frame.ui_atlas_rgba_ptr = 0
            frame.ui_atlas_dirty = 0
