"""Editor metadata derived from `PlanarSchema`: widgets, ranges, units, labels and component groups."""

from std.math import ceil, exp, floor, isfinite, log
from std.reflection import reflect
from ecs.planar_meta import MAX_SCHEMA_LEAVES, PlanarSchema
from ecs.planar_typed import _short_comp_name_entry
from ecs.registry import (
    DTYPE_BOOL,
    DTYPE_F32,
    DTYPE_F64,
    DTYPE_I16,
    DTYPE_I32,
    DTYPE_I64,
    DTYPE_I8,
    DTYPE_OPAQUE_POD,
    DTYPE_U16,
    DTYPE_U32,
    DTYPE_U64,
    DTYPE_U8,
    FIELD_FLAG_UI_ANGLE,
    FIELD_FLAG_UI_COLOR,
    FIELD_FLAG_UI_READONLY,
    FIELD_FLAG_UI_VEC3_GROUP,
    CompNameEntry,
    FieldDesc,
)

comptime MAX_UI_COMPONENTS: Int = 128
comptime _UI_SLOTS: Int = 256  # Twice the capacity, so a probe always reaches an empty slot.

comptime UI_FIELD_READ_ONLY: UInt32 = 1 << 0
comptime UI_FIELD_LOG_SCALE: UInt32 = 1 << 1
comptime UI_FIELD_HIDDEN: UInt32 = 1 << 2
comptime UI_FIELD_RESETTABLE: UInt32 = 1 << 3

comptime _F32_MAX: Float32 = 3.4028234663852886e38
comptime _F32_MIN_NORMAL: Float32 = 1.1754943508222875e-38
comptime _PI: Float32 = 3.14159265358979


enum UiWidgetHint(TrivialRegisterPassable, Equatable):
    """How a host draws a field. `auto_dtype` leaves the choice to the host, from the field's dtype."""

    case auto_dtype
    case slider_f32
    case drag_f32
    case slider_i32
    case checkbox
    case color_rgb
    case color_rgba
    case angle_deg
    case unit_percent
    case enum_choice
    case vec3_xyz
    case read_only


enum UiGroupKind(TrivialRegisterPassable, Equatable):
    case transform
    case rendering
    case physics
    case animation
    case audio
    case gameplay
    case custom


enum UiMetaStatus(TrivialRegisterPassable, Equatable):
    case ok
    case invalid_range
    case invalid_hash
    case capacity


def ui_field_hash(name: StringSpan) -> UInt64:
    """`FieldDesc.name_hash` of a dotted leaf path, which the schema cuts at 24 bytes."""
    var h: UInt64 = 14695981039346656037
    var b = name.as_bytes()
    for i in range(min(len(b), 24)):
        h = (h ^ UInt64(b[i])) * 1099511628211
    return h


def ui_unit(text: StringSpan) -> UInt64:
    """Packs up to 8 ASCII bytes, first byte lowest."""
    var packed: UInt64 = 0
    var b = text.as_bytes()
    for i in range(min(len(b), 8)):
        packed |= UInt64(b[i]) << UInt64(i * 8)
    return packed


struct _LabelWriter:
    """Builds a `CompNameEntry` of at most 31 printable ASCII bytes."""

    var words: SIMD[DType.uint64, 4]
    var length: Int

    def __init__(out self):
        self.words = SIMD[DType.uint64, 4](0)
        self.length = 0

    def put(mut self, ch: UInt8):
        if self.length < 31:
            var printable = ch if ch >= 32 and ch < 127 else UInt8(63)
            self.words[self.length >> 3] |= UInt64(printable) << UInt64((self.length & 7) * 8)
            self.length += 1

    def entry(self) -> CompNameEntry:
        return CompNameEntry(
            self.words[0], self.words[1], self.words[2], self.words[3] | (UInt64(self.length) << 56)
        )


def ui_label(text: StringSpan) -> CompNameEntry:
    var w = _LabelWriter()
    var b = text.as_bytes()
    for i in range(len(b)):
        w.put(b[i])
    return w.entry()


@always_inline
def _is_upper(ch: UInt8) -> Bool:
    return ch >= 65 and ch <= 90


def _title_from_type_name(full_name: StringSpan) -> CompNameEntry:
    """`game.PlayerHealth` becomes `Player Health`."""
    var name = _short_comp_name_entry(full_name)
    var w = _LabelWriter()
    for i in range(name.name_len()):
        var ch = name.name_byte(i)
        if i > 0 and _is_upper(ch):
            var prev = name.name_byte(i - 1)
            if (prev >= 97 and prev <= 122) or (prev >= 48 and prev <= 57):
                w.put(32)
        w.put(ch)
    return w.entry()


@fieldwise_init
struct FieldUiMeta(TrivialRegisterPassable):
    """
    Editor metadata of one schema leaf. The range, step and default are in the unit the component stores:
    `angle_deg` fields hold radians and `unit_percent` fields hold 0..1. `display_scale` converts them.
    """

    var field_name_hash: UInt64
    var min_val: Float32
    var max_val: Float32
    var step: Float32
    var default_val: Float32
    var flags: UInt32
    var widget: UiWidgetHint
    var unit: UInt64
    var label: CompNameEntry

    @staticmethod
    def ranged(
        name: StringSpan, label: StringSpan, widget: UiWidgetHint,
        min_val: Float32, max_val: Float32, step: Float32, default_val: Float32,
        unit: StringSpan = "", flags: UInt32 = 0,
    ) -> Self:
        return Self(
            ui_field_hash(name), min_val, max_val, step, default_val, flags, widget, ui_unit(unit), ui_label(label)
        )

    def is_valid(self) -> Bool:
        """Every edit relies on this: finite, ordered bounds that hold the default, and a positive log range."""
        return (
            isfinite(self.min_val) and isfinite(self.max_val) and isfinite(self.step)
            and self.step >= 0
            and self.min_val <= self.default_val and self.default_val <= self.max_val
            and (not self.has_flag(UI_FIELD_LOG_SCALE) or self.min_val >= _F32_MIN_NORMAL)
        )

    @always_inline
    def has_flag(self, flag: UInt32) -> Bool:
        return (self.flags & flag) != 0

    @always_inline
    def is_read_only(self) -> Bool:
        return self.has_flag(UI_FIELD_READ_ONLY) or self.widget == UiWidgetHint.read_only

    def display_scale(self) -> Float32:
        if self.widget == UiWidgetHint.angle_deg:
            return 180 / _PI
        return 100 if self.widget == UiWidgetHint.unit_percent else 1

    @always_inline
    def clamp_f32(self, value: Float32) -> Float32:
        """Clamps to the range. NaN and infinities give the default."""
        if not isfinite(value):
            return self.default_val
        return min(max(value, self.min_val), self.max_val)

    def clamp_i32(self, value: Int32) -> Int32:
        """Clamps to the integers inside the range. `Float32` rounds the Int32 maximum up to 2^31."""
        if not (isfinite(self.min_val) and isfinite(self.max_val)):
            return value
        var lo = min(max(ceil(Float64(self.min_val)), -2147483648.0), 2147483647.0)
        var hi = min(max(floor(Float64(self.max_val)), -2147483648.0), 2147483647.0)
        return Int32(min(max(Float64(value), lo), hi))

    def _snap(self, value: Float64) -> Float64:
        # The default anchors the grid: an unbounded minimum of -FLT_MAX would absorb every step.
        if self.step == 0:
            return value
        var anchor = Float64(self.default_val)
        var step = Float64(self.step)
        return anchor + floor((value - anchor) / step + 0.5) * step

    def snap_step(self, value: Float32) -> Float32:
        """Rounds to a whole number of steps from the default, then clamps."""
        return self.clamp_f32(Float32(self._snap(Float64(self.clamp_f32(value)))))

    def to_slider(self, value: Float32) -> Float32:
        """Position of a value on its slider, 0 to 1. A log scale spaces equal ratios equally."""
        var v = self.clamp_f32(value)
        if self.min_val == self.max_val:
            return 0
        if self.has_flag(UI_FIELD_LOG_SCALE):
            var lo = log(Float64(self.min_val))
            var hi = log(Float64(self.max_val))
            return Float32(min(max((log(Float64(v)) - lo) / (hi - lo), 0.0), 1.0))
        var base = Float64(self.min_val)
        return Float32((Float64(v) - base) / (Float64(self.max_val) - base))

    def from_slider(self, position: Float32) -> Float32:
        """Inverse of `to_slider`, without step snapping. Both ends are exact."""
        if not isfinite(position):
            return self.default_val
        if position <= 0:
            return self.min_val
        if position >= 1:
            return self.max_val
        if self.has_flag(UI_FIELD_LOG_SCALE):
            # Float64 avoids Float32 rounding past log(FLT_MAX) into +inf -> default_val.
            var lo = log(Float64(self.min_val))
            var hi = log(Float64(self.max_val))
            var val = exp(lo + Float64(position) * (hi - lo))
            return min(max(Float32(val), self.min_val), self.max_val)
        var base = Float64(self.min_val)
        return self.clamp_f32(Float32(base + Float64(position) * (Float64(self.max_val) - base)))

    def edit_f32(self, mut value: Float32, requested: Float32) -> Bool:
        """Stores the snapped request. Returns False and keeps `value` on a read-only field."""
        if self.is_read_only():
            return False
        value = self.snap_step(requested)
        return True

    def edit_i32(self, mut value: Int32, requested: Int32) -> Bool:
        """`edit_f32` for integers, exact over the whole Int32 range."""
        if self.is_read_only():
            return False
        var snapped = self._snap(Float64(self.clamp_i32(requested)))
        value = self.clamp_i32(Int32(min(max(snapped, -2147483648.0), 2147483647.0)))
        return True


@fieldwise_init
struct _UnitSuffix(TrivialRegisterPassable):
    var unit: UInt64
    var length: Int


def _unit_suffix(fd: FieldDesc) -> _UnitSuffix:
    """Unit named by the end of the field name, as in `range_m`, `delay_s` or `fov_deg`."""
    if _ends_with(fd, "_m"): return _UnitSuffix(ui_unit("m"), 2)
    if _ends_with(fd, "_s"): return _UnitSuffix(ui_unit("s"), 2)
    if _ends_with(fd, "_kg"): return _UnitSuffix(ui_unit("kg"), 3)
    if _ends_with(fd, "_deg"): return _UnitSuffix(ui_unit("deg"), 4)
    if _ends_with(fd, "_percent"): return _UnitSuffix(ui_unit("%"), 8)
    return _UnitSuffix(0, 0)


def _ends_with(fd: FieldDesc, suffix: StringSpan) -> Bool:
    var b = suffix.as_bytes()
    var start = Int(fd.name_len) - len(b)
    if start <= 0:
        return False
    for i in range(len(b)):
        if fd.name_byte(start + i) != b[i]:
            return False
    return True


def _label_from_field(fd: FieldDesc, suffix_len: Int) -> CompNameEntry:
    """`muzzle.offset_x` becomes `Muzzle offset x`."""
    var w = _LabelWriter()
    for i in range(Int(fd.name_len) - suffix_len):
        var ch = fd.name_byte(i)
        if ch == 95 or ch == 46:
            ch = 32
        elif i == 0 and ch >= 97 and ch <= 122:
            ch -= 32
        w.put(ch)
    return w.entry()


def _same_parent(a: FieldDesc, b: FieldDesc) -> Bool:
    """True if two leaf paths match up to and including their last dot."""
    var a_end = _parent_len(a)
    if a_end != _parent_len(b):
        return False
    for i in range(a_end):
        if a.name_byte(i) != b.name_byte(i):
            return False
    return True


def _parent_len(fd: FieldDesc) -> Int:
    var end = Int(fd.name_len)
    while end > 0 and fd.name_byte(end - 1) != 46:
        end -= 1
    return end


def _color_channels(descs: Span[FieldDesc, _], index: Int) -> Int:
    """Length of the run of sibling color leaves, all with the dtype of `index`, that contains it."""
    var here = descs[index]
    var first = index
    while first > 0 and _is_color_sibling(descs[first - 1], here):
        first -= 1
    var end = index + 1
    while end < len(descs) and _is_color_sibling(descs[end], here):
        end += 1
    return end - first


def _is_color_sibling(fd: FieldDesc, here: FieldDesc) -> Bool:
    return (fd.flags & FIELD_FLAG_UI_COLOR) != 0 and fd.dtype_code == here.dtype_code and _same_parent(fd, here)


def _derive_field(descs: Span[FieldDesc, _], index: Int) -> FieldUiMeta:
    var fd = descs[index]
    var dtype = fd.dtype_code
    var suffix = _unit_suffix(fd)
    var flags = UI_FIELD_READ_ONLY if (fd.flags & FIELD_FLAG_UI_READONLY) != 0 else UInt32(0)
    # The schema has no range for a float, so it stays unbounded and draggable: a guessed slider range would
    # clamp valid component values on the first edit.
    var m = FieldUiMeta(
        fd.name_hash, -_F32_MAX, _F32_MAX, 0.01, 0, flags, UiWidgetHint.drag_f32,
        suffix.unit, _label_from_field(fd, suffix.length),
    )

    if dtype == DTYPE_BOOL:
        m.widget = UiWidgetHint.checkbox
        m.min_val = 0; m.max_val = 1; m.step = 1
        return m
    if dtype == DTYPE_OPAQUE_POD:
        m.widget = UiWidgetHint.read_only
        m.flags |= UI_FIELD_READ_ONLY
        return m
    if dtype != DTYPE_F32:
        m.step = 1
        m.widget = UiWidgetHint.auto_dtype
        if dtype == DTYPE_F64:
            m.step = 0.01
        elif dtype == DTYPE_I8:
            m.min_val = -128; m.max_val = 127; m.widget = UiWidgetHint.slider_i32
        elif dtype == DTYPE_U8:
            m.min_val = 0; m.max_val = 255; m.widget = UiWidgetHint.slider_i32
        elif dtype == DTYPE_I16:
            m.min_val = -32768; m.max_val = 32767; m.widget = UiWidgetHint.slider_i32
        elif dtype == DTYPE_U16:
            m.min_val = 0; m.max_val = 65535; m.widget = UiWidgetHint.slider_i32
        elif dtype == DTYPE_I32:
            m.min_val = -2147483648.0; m.max_val = 2147483648.0
        elif dtype == DTYPE_U32:
            m.min_val = 0; m.max_val = 4294967296.0
        elif dtype == DTYPE_I64:
            m.min_val = -9223372036854775808.0; m.max_val = 9223372036854775808.0
        elif dtype == DTYPE_U64:
            m.min_val = 0; m.max_val = 18446744073709551616.0

    if (fd.flags & FIELD_FLAG_UI_COLOR) != 0 and (dtype == DTYPE_F32 or dtype == DTYPE_U8 or dtype == DTYPE_U32):
        if dtype == DTYPE_U32:
            m.widget = UiWidgetHint.color_rgba  # One packed RGBA8 word.
            return m
        var channels = _color_channels(descs, index)
        if dtype == DTYPE_F32:
            m.min_val = 0; m.max_val = 1; m.step = 0.005
            m.widget = UiWidgetHint.slider_f32
        if channels == 3:
            m.widget = UiWidgetHint.color_rgb
        elif channels == 4:
            m.widget = UiWidgetHint.color_rgba
    elif dtype == DTYPE_F32:
        if (fd.flags & FIELD_FLAG_UI_ANGLE) != 0:
            m.widget = UiWidgetHint.angle_deg
            m.min_val = -2 * _PI; m.max_val = 2 * _PI; m.step = _PI / 360
            m.unit = ui_unit("deg")
        elif (fd.flags & FIELD_FLAG_UI_VEC3_GROUP) != 0:
            m.widget = UiWidgetHint.vec3_xyz
        elif suffix.unit == ui_unit("%"):
            m.widget = UiWidgetHint.slider_f32
            m.min_val = 0; m.max_val = 100; m.step = 1
        elif suffix.unit == ui_unit("deg"):
            m.step = 0.5
    return m


struct ComponentUiMeta(Copyable, Movable):
    """Editor section of one component: its title, group and up to 32 fields in schema leaf order."""

    var schema_hash: UInt64
    var group: UiGroupKind
    var title: CompNameEntry
    var field_count: Int
    var fields: Array[FieldUiMeta, MAX_SCHEMA_LEAVES]

    def __init__(out self, schema_hash: UInt64, title: CompNameEntry, group: UiGroupKind = UiGroupKind.custom):
        self.schema_hash = schema_hash
        self.group = group
        self.title = title
        self.field_count = 0
        self.fields = Array[FieldUiMeta, MAX_SCHEMA_LEAVES](
            fill=FieldUiMeta(0, 0, 0, 0, 0, 0, UiWidgetHint.auto_dtype, 0, CompNameEntry.empty())
        )

    @staticmethod
    def from_planar_schema[T: AnyType](group: UiGroupKind = UiGroupKind.custom) -> Self:
        """
        Derives every field from its dtype, UI flags and unit suffix. Field `i` is schema leaf `i`; leaves past
        the 32nd have no entry. No field is resettable, because a schema does not know the default values.
        """
        var descs = Array[FieldDesc, MAX_SCHEMA_LEAVES](fill=FieldDesc.empty())
        var n = PlanarSchema[T].emit_field_descs(descs.unsafe_ptr(), MAX_SCHEMA_LEAVES, 0)
        var meta = Self(PlanarSchema[T].SCHEMA_HASH, _title_from_type_name(reflect[T].name()), group)
        var emitted = Span(descs)[:n]
        for i in range(n):
            meta.fields[i] = _derive_field(emitted, i)
        meta.field_count = n
        return meta^

    def find_field(self, name_hash: UInt64) -> Int:
        """Index of the first field with this hash, or -1. Paths equal in their first 24 bytes share a hash."""
        for i in range(self.field_count):
            if self.fields[i].field_name_hash == name_hash:
                return i
        return -1

    def set_field(mut self, field: FieldUiMeta) -> UiMetaStatus:
        """Replaces the field with the same hash in place, or appends a new one."""
        if not field.is_valid():
            return UiMetaStatus.invalid_range
        var index = self.find_field(field.field_name_hash)
        if index < 0:
            if self.field_count == MAX_SCHEMA_LEAVES:
                return UiMetaStatus.capacity
            index = self.field_count
            self.field_count += 1
        self.fields[index] = field
        return UiMetaStatus.ok


@always_inline
def _ui_home_slot(schema_hash: UInt64) -> Int:
    # Schema hashes always have bit 0 set, so the slot comes from the high bits of a Fibonacci product.
    return Int((schema_hash * 0x9E3779B97F4A7C15) >> 56)


struct UiMetaRegistry(Movable):
    """
    Up to 128 component sections keyed by schema hash, stored inline in registration order. The struct is about
    300 KiB, so keep it in long-lived storage and not in a per-frame stack frame.
    """

    var count: Int
    var slots: Array[UInt8, _UI_SLOTS]  # 0 is empty, otherwise component index + 1.
    var components: Array[ComponentUiMeta, MAX_UI_COMPONENTS]

    def __init__(out self):
        self.count = 0
        self.slots = Array[UInt8, _UI_SLOTS](fill=0)
        self.components = Array[ComponentUiMeta, MAX_UI_COMPONENTS](fill=ComponentUiMeta(0, CompNameEntry.empty()))

    def _probe(self, schema_hash: UInt64) -> Int:
        """Slot that holds the hash, or the empty slot where it belongs."""
        var slot = _ui_home_slot(schema_hash)
        while self.slots[slot] != 0 and self.components[Int(self.slots[slot]) - 1].schema_hash != schema_hash:
            slot = (slot + 1) & (_UI_SLOTS - 1)
        return slot

    def register_component_meta(mut self, meta: ComponentUiMeta) -> UiMetaStatus:
        """Adds a section, or replaces the one with the same schema hash and keeps its index."""
        if meta.schema_hash == 0:
            return UiMetaStatus.invalid_hash
        var slot = self._probe(meta.schema_hash)
        if self.slots[slot] == 0:
            if self.count == MAX_UI_COMPONENTS:
                return UiMetaStatus.capacity
            self.count += 1
            self.slots[slot] = UInt8(self.count)
        self.components[Int(self.slots[slot]) - 1] = meta.copy()
        return UiMetaStatus.ok

    def find_component_index(self, schema_hash: UInt64) -> Int:
        """Registration index of a schema hash, or -1."""
        return Int(self.slots[self._probe(schema_hash)]) - 1

    def find_component_meta(
        self, schema_hash: UInt64
    ) -> Optional[Pointer[ComponentUiMeta, origin_of(self.components)]]:
        var index = self.find_component_index(schema_hash)
        if index < 0:
            return None
        return Pointer(to=self.components[index])

    def derive_from_planar_schema[T: AnyType](mut self, group: UiGroupKind = UiGroupKind.custom) -> UiMetaStatus:
        """Registers the derived section of `T`. A section already registered for `T` is kept."""
        if self.find_component_index(PlanarSchema[T].SCHEMA_HASH) >= 0:
            return UiMetaStatus.ok
        return self.register_component_meta(ComponentUiMeta.from_planar_schema[T](group))
