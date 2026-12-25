"""Split viewport layouts: pane rects, splitter drags, focus, maximize and the saved text form."""

from std.math import ceil, floor
from std.memory import bitcast
from math.vec import Vec3f, clamp_f32
from vfs.archive import vfs_fnv1a_64_span

comptime VIEWPORT_MAX_PANES: Int = 4
comptime SPLIT_MIN: Float32 = 0.15
comptime SPLIT_MAX: Float32 = 0.85
# Splits are multiples of 2^-16, so `1 - split` is exact and a split saves as an integer.
comptime SPLIT_UNITS: Float32 = 65536.0
comptime _SPLIT_UNITS_MIN: Float32 = ceil(SPLIT_MIN * SPLIT_UNITS)
comptime _SPLIT_UNITS_MAX: Float32 = floor(SPLIT_MAX * SPLIT_UNITS)


enum ViewportSplitMode(TrivialRegisterPassable, Equatable):
    case single
    case vertical_2
    case horizontal_2
    case quad_4
    case three_left_main
    case three_top_main

    def code(self) -> UInt32:
        match self:
            case ViewportSplitMode.single: return 0
            case ViewportSplitMode.vertical_2: return 1
            case ViewportSplitMode.horizontal_2: return 2
            case ViewportSplitMode.quad_4: return 3
            case ViewportSplitMode.three_left_main: return 4
            case ViewportSplitMode.three_top_main: return 5

    @staticmethod
    def from_code(code: UInt32) -> Optional[Self]:
        match code:
            case 0: return ViewportSplitMode.single
            case 1: return ViewportSplitMode.vertical_2
            case 2: return ViewportSplitMode.horizontal_2
            case 3: return ViewportSplitMode.quad_4
            case 4: return ViewportSplitMode.three_left_main
            case 5: return ViewportSplitMode.three_top_main
            case _: return None


enum ViewportProjection(TrivialRegisterPassable, Equatable):
    case perspective
    case ortho_top
    case ortho_front
    case ortho_right
    case camera_entity

    def code(self) -> UInt32:
        match self:
            case ViewportProjection.perspective: return 0
            case ViewportProjection.ortho_top: return 1
            case ViewportProjection.ortho_front: return 2
            case ViewportProjection.ortho_right: return 3
            case ViewportProjection.camera_entity: return 4

    @staticmethod
    def from_code(code: UInt32) -> Optional[Self]:
        match code:
            case 0: return ViewportProjection.perspective
            case 1: return ViewportProjection.ortho_top
            case 2: return ViewportProjection.ortho_front
            case 3: return ViewportProjection.ortho_right
            case 4: return ViewportProjection.camera_entity
            case _: return None


enum ViewportShading(TrivialRegisterPassable, Equatable):
    case lit
    case wireframe

    def code(self) -> UInt32:
        return 1 if self == ViewportShading.wireframe else 0

    @staticmethod
    def from_code(code: UInt32) -> Optional[Self]:
        match code:
            case 0: return ViewportShading.lit
            case 1: return ViewportShading.wireframe
            case _: return None


enum SplitterHit(TrivialRegisterPassable, Equatable):
    case none
    case split_x
    case split_y
    case both


@fieldwise_init
struct ViewportCamera(TrivialRegisterPassable):
    """Orbit camera. Ortho panes use `target` and `ortho_height`; `entity` drives `camera_entity` panes."""
    var target: Vec3f
    var yaw: Float32
    var pitch: Float32
    var distance: Float32
    var ortho_height: Float32
    var entity: UInt64

    @staticmethod
    def default() -> Self:
        return Self(Vec3f(0.0, 0.0, 0.0), 0.0, 0.5, 10.0, 10.0, 0)


@fieldwise_init
struct ViewportPane(TrivialRegisterPassable):
    """A pane in normalized layout coordinates, origin at the top left. Hidden panes have a zero rect."""
    var x: Float32
    var y: Float32
    var w: Float32
    var h: Float32
    var projection: ViewportProjection
    var shading: ViewportShading
    var camera: ViewportCamera
    var active: Bool

    def visible(self) -> Bool:
        return self.w > 0.0


def _snap_split(value: Float32) -> Float32:
    return clamp_f32(floor(value * SPLIT_UNITS + 0.5), _SPLIT_UNITS_MIN, _SPLIT_UNITS_MAX) / SPLIT_UNITS


def _edge(normalized: Float32, total: Float32) -> Float32:
    """Pixel boundary shared by the panes on both sides of an edge."""
    return floor(normalized * total + 0.5)


struct SplitViewportLayout(Copyable, Movable):
    """
    Up to four panes over two shared splitters. Methods keep the pane rects and active flags up to date.

    `maximized` only overrides the rects, so the mode, splits and cameras behind it survive.
    """
    var mode: ViewportSplitMode
    var split_x: Float32
    var split_y: Float32
    var active: Int
    var maximized: Bool
    var panes: Array[ViewportPane, VIEWPORT_MAX_PANES]

    def __init__(out self, mode: ViewportSplitMode = ViewportSplitMode.single):
        self.mode = mode
        self.split_x = 0.5
        self.split_y = 0.5
        self.active = 0
        self.maximized = False
        self.panes = Array[ViewportPane, VIEWPORT_MAX_PANES](fill=ViewportPane(
            0.0, 0.0, 0.0, 0.0, ViewportProjection.perspective, ViewportShading.lit, ViewportCamera.default(), False
        ))
        self.panes[1].projection = ViewportProjection.ortho_top
        self.panes[2].projection = ViewportProjection.ortho_front
        self.panes[3].projection = ViewportProjection.ortho_right
        self._refresh()

    def pane_count(self) -> Int:
        """Panes of the split mode, including those a maximized pane covers."""
        match self.mode:
            case ViewportSplitMode.single: return 1
            case ViewportSplitMode.vertical_2: return 2
            case ViewportSplitMode.horizontal_2: return 2
            case ViewportSplitMode.quad_4: return 4
            case _: return 3

    def _place(mut self, i: Int, x: Float32, y: Float32, w: Float32, h: Float32):
        self.panes[i].x = x
        self.panes[i].y = y
        self.panes[i].w = w
        self.panes[i].h = h

    def _refresh(mut self):
        for i in range(VIEWPORT_MAX_PANES):
            self._place(i, 0.0, 0.0, 0.0, 0.0)
            self.panes[i].active = i == self.active
        if self.maximized:
            self._place(self.active, 0.0, 0.0, 1.0, 1.0)
            return
        var sx = self.split_x
        var sy = self.split_y
        var rx = 1.0 - sx
        var ry = 1.0 - sy
        match self.mode:
            case ViewportSplitMode.single:
                self._place(0, 0.0, 0.0, 1.0, 1.0)
            case ViewportSplitMode.vertical_2:
                self._place(0, 0.0, 0.0, sx, 1.0)
                self._place(1, sx, 0.0, rx, 1.0)
            case ViewportSplitMode.horizontal_2:
                self._place(0, 0.0, 0.0, 1.0, sy)
                self._place(1, 0.0, sy, 1.0, ry)
            case ViewportSplitMode.quad_4:
                self._place(0, 0.0, 0.0, sx, sy)
                self._place(1, sx, 0.0, rx, sy)
                self._place(2, 0.0, sy, sx, ry)
                self._place(3, sx, sy, rx, ry)
            case ViewportSplitMode.three_left_main:
                self._place(0, 0.0, 0.0, sx, 1.0)
                self._place(1, sx, 0.0, rx, sy)
                self._place(2, sx, sy, rx, ry)
            case ViewportSplitMode.three_top_main:
                self._place(0, 0.0, 0.0, 1.0, sy)
                self._place(1, 0.0, sy, sx, ry)
                self._place(2, sx, sy, rx, ry)

    def set_mode(mut self, mode: ViewportSplitMode):
        """Changes the split, leaves maximize and focuses the first pane if the active one is gone."""
        self.mode = mode
        self.maximized = False
        if self.active >= self.pane_count():
            self.active = 0
        self._refresh()

    def drag_split_x(mut self, px: Float32, total_w: Float32):
        """Moves the vertical splitter to a pixel column. A minimized window has no width to drag in."""
        if total_w > 0.0:
            self.split_x = _snap_split(px / total_w)
            self._refresh()

    def drag_split_y(mut self, py: Float32, total_h: Float32):
        """Moves the horizontal splitter to a pixel row."""
        if total_h > 0.0:
            self.split_y = _snap_split(py / total_h)
            self._refresh()

    def pane_at_pixel(self, px: Float32, py: Float32, total_w: Float32, total_h: Float32) -> Optional[Int]:
        """The visible pane that owns a pixel. Panes include their left and top edges only."""
        for i in range(VIEWPORT_MAX_PANES):
            var p = self.panes[i]
            if (
                px >= _edge(p.x, total_w) and px < _edge(p.x + p.w, total_w)
                and py >= _edge(p.y, total_h) and py < _edge(p.y + p.h, total_h)
            ):
                return i
        return None

    def splitter_at_pixel(
        self, px: Float32, py: Float32, total_w: Float32, total_h: Float32, tolerance: Float32
    ) -> SplitterHit:
        """The splitter within `tolerance` pixels, on the part of its line that the mode draws."""
        if self.maximized or px < 0.0 or py < 0.0 or px >= total_w or py >= total_h:
            return SplitterHit.none
        var x = _edge(self.split_x, total_w)
        var y = _edge(self.split_y, total_h)
        var near_x = abs(px - x) <= tolerance
        var near_y = abs(py - y) <= tolerance
        match self.mode:
            case ViewportSplitMode.single: return SplitterHit.none
            case ViewportSplitMode.vertical_2: near_y = False
            case ViewportSplitMode.horizontal_2: near_x = False
            case ViewportSplitMode.quad_4: pass
            case ViewportSplitMode.three_left_main: near_y = near_y and px >= x - tolerance
            case ViewportSplitMode.three_top_main: near_x = near_x and py >= y - tolerance
        if near_x and near_y:
            return SplitterHit.both
        if near_x:
            return SplitterHit.split_x
        return SplitterHit.split_y if near_y else SplitterHit.none

    def focus_pane(mut self, index: Int) -> Bool:
        guard index >= 0 and index < self.pane_count() else:
            return False
        self.active = index
        self._refresh()
        return True

    def cycle_focus(mut self, backwards: Bool = False):
        """Focuses the next pane, wrapping around. While maximized, the next pane takes over the view."""
        var n = self.pane_count()
        self.active = (self.active + (n - 1 if backwards else 1)) % n
        self._refresh()

    def toggle_maximize(mut self):
        """Fills the layout with the active pane, or restores the split."""
        self.maximized = not self.maximized
        self._refresh()

    def serialize[o: MutOrigin](self, out_buf: Span[UInt8, o]) -> Bool:
        """
        Writes exactly `VIEWPORT_LAYOUT_BYTES` of ASCII. False if the buffer is shorter.

        Floats are stored as their bits in hex. The last line is the FNV-1a hash of everything before it.
        """
        if len(out_buf) < VIEWPORT_LAYOUT_BYTES:
            return False
        var pos = 0
        _put(out_buf, pos, _HEADER)
        _put_hex(out_buf, pos, UInt64(self.mode.code()), 1)
        _put_hex(out_buf, pos, UInt64(self.split_x * SPLIT_UNITS), 4)
        _put_hex(out_buf, pos, UInt64(self.split_y * SPLIT_UNITS), 4)
        _put_hex(out_buf, pos, UInt64(self.active), 1)
        _put_hex(out_buf, pos, UInt64(1 if self.maximized else 0), 1)
        for i in range(VIEWPORT_MAX_PANES):
            var p = self.panes[i]
            _put(out_buf, pos, _PANE)
            _put_hex(out_buf, pos, UInt64(p.projection.code()), 1)
            _put_hex(out_buf, pos, UInt64(p.shading.code()), 1)
            _put_f32(out_buf, pos, p.camera.target.x)
            _put_f32(out_buf, pos, p.camera.target.y)
            _put_f32(out_buf, pos, p.camera.target.z)
            _put_f32(out_buf, pos, p.camera.yaw)
            _put_f32(out_buf, pos, p.camera.pitch)
            _put_f32(out_buf, pos, p.camera.distance)
            _put_f32(out_buf, pos, p.camera.ortho_height)
            _put_hex(out_buf, pos, p.camera.entity, 16)
        var hash = vfs_fnv1a_64_span(out_buf[0:pos])
        _put(out_buf, pos, _HASH)
        _put_hex(out_buf, pos, hash, 16)
        _put(out_buf, pos, "\n")
        return True

    @staticmethod
    def parse[o: ImmOrigin](text: Span[UInt8, o]) -> Optional[Self]:
        """Reads the output of `serialize`. None if it is damaged, truncated or holds a value out of range."""
        if len(text) != VIEWPORT_LAYOUT_BYTES:
            return None
        var r = _Reader(0, True)
        r.expect(text, _HEADER)
        var mode = ViewportSplitMode.from_code(UInt32(r.hex(text, 1)))
        var units_x = Float32(r.hex(text, 4))
        var units_y = Float32(r.hex(text, 4))
        var active = Int(r.hex(text, 1))
        var maximized = r.hex(text, 1)
        if not r.ok or not mode or maximized > 1:
            return None
        if min(units_x, units_y) < _SPLIT_UNITS_MIN or max(units_x, units_y) > _SPLIT_UNITS_MAX:
            return None
        var layout = Self(mode.value())
        if active >= layout.pane_count():
            return None
        layout.split_x = units_x / SPLIT_UNITS
        layout.split_y = units_y / SPLIT_UNITS
        layout.active = active
        layout.maximized = maximized == 1
        for i in range(VIEWPORT_MAX_PANES):
            r.expect(text, _PANE)
            var projection = ViewportProjection.from_code(UInt32(r.hex(text, 1)))
            var shading = ViewportShading.from_code(UInt32(r.hex(text, 1)))
            var target_x = r.f32(text)
            var target_y = r.f32(text)
            var target_z = r.f32(text)
            var yaw = r.f32(text)
            var pitch = r.f32(text)
            var distance = r.f32(text)
            var ortho_height = r.f32(text)
            var entity = r.hex(text, 16)
            if not r.ok or not projection or not shading:
                return None
            layout.panes[i].projection = projection.value()
            layout.panes[i].shading = shading.value()
            layout.panes[i].camera = ViewportCamera(
                Vec3f(target_x, target_y, target_z), yaw, pitch, distance, ortho_height, entity
            )
        var hash = vfs_fnv1a_64_span(text[0:r.pos])
        r.expect(text, _HASH)
        if r.hex(text, 16) != hash:
            return None
        r.expect(text, "\n")
        if not r.ok:
            return None
        layout._refresh()
        return layout^


comptime _HEADER: StaticString = "viewports"
comptime _PANE: StaticString = "\npane"
comptime _HASH: StaticString = "\nfnv"
# Every field is a space and a fixed number of hex digits.
comptime _HEADER_BYTES: Int = 9 + 2 + 5 + 5 + 2 + 2
comptime _PANE_BYTES: Int = 5 + 2 + 2 + 7 * 9 + 17
comptime VIEWPORT_LAYOUT_BYTES: Int = _HEADER_BYTES + VIEWPORT_MAX_PANES * _PANE_BYTES + 4 + 17 + 1


def _put[o: MutOrigin](buf: Span[UInt8, o], mut pos: Int, text: StaticString):
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        buf[pos] = bytes[i]
        pos += 1


def _put_hex[o: MutOrigin](buf: Span[UInt8, o], mut pos: Int, value: UInt64, digits: Int):
    buf[pos] = 0x20
    for i in range(digits):
        var digit = UInt8((value >> UInt64(4 * (digits - 1 - i))) & 0xF)
        buf[pos + 1 + i] = digit + (UInt8(0x30) if digit < 10 else UInt8(0x57))
    pos += digits + 1


def _put_f32[o: MutOrigin](buf: Span[UInt8, o], mut pos: Int, value: Float32):
    _put_hex(buf, pos, UInt64(bitcast[DType.uint32, 1](value)), 8)


@fieldwise_init
struct _Reader(TrivialRegisterPassable):
    """Cursor over text already known to be `VIEWPORT_LAYOUT_BYTES` long. `ok` stays False after a mismatch."""
    var pos: Int
    var ok: Bool

    def expect[o: ImmOrigin](mut self, text: Span[UInt8, o], literal: StaticString):
        var bytes = literal.as_bytes()
        for i in range(len(bytes)):
            self.ok = self.ok and text[self.pos + i] == bytes[i]
        self.pos += len(bytes)

    def hex[o: ImmOrigin](mut self, text: Span[UInt8, o], digits: Int) -> UInt64:
        self.expect(text, " ")
        var value: UInt64 = 0
        for i in range(digits):
            var c = text[self.pos + i]
            if c >= 0x30 and c <= 0x39:
                value = (value << 4) | UInt64(c - 0x30)
            elif c >= 0x61 and c <= 0x66:
                value = (value << 4) | UInt64(c - 0x57)
            else:
                self.ok = False
        self.pos += digits
        return value

    def f32[o: ImmOrigin](mut self, text: Span[UInt8, o]) -> Float32:
        """A finite float; infinities and NaN clear `ok`."""
        var bits = UInt32(self.hex(text, 8))
        if (bits & 0x7F800000) == 0x7F800000:
            self.ok = False
        return bitcast[DType.float32, 1](bits)
