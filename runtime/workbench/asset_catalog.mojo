"""Session-local asset preferences keyed by prefab identity, never by display order."""

from std.utils import StaticTuple
from scene.scene_prefabs import PREFAB_GOLD_ORB
from workbench.state_fmt import bytes_eq, fmt_bytes, fmt_f32, fmt_i32, fmt_str, fmt_u64

comptime ASSET_CATALOG_COUNT: Int = Int(PREFAB_GOLD_ORB)
comptime ASSET_FAVORITES: UInt32 = 4
comptime ASSET_RECENT: UInt32 = 5


struct LabelText[cap: Int](Movable):
    """Inline text for one label or argument, truncated at `cap` bytes."""

    var bytes: Array[UInt8, Self.cap]
    var length: Int

    def __init__(out self):
        self.bytes = Array[UInt8, Self.cap](fill=0)
        self.length = 0

    def buffer(mut self) -> Pointer[UInt8, MutUntrackedOrigin]:
        return self.bytes.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()

    def ptr(self) -> Pointer[UInt8, ImmAnyOrigin]:
        return self.bytes.unsafe_ptr().as_unsafe_any_origin()

    def span(self) -> Span[UInt8, origin_of(self.bytes)]:
        return Span(self.bytes)[:self.length]

    def equals(self, literal: StringSpan) -> Bool:
        return bytes_eq(self.ptr(), self.length, literal)

    def text(mut self, value: StringSpan):
        fmt_str(self.buffer(), self.length, Self.cap, value)

    def text(mut self, value: Span[UInt8, _]):
        fmt_bytes(self.buffer(), self.length, Self.cap, value.unsafe_ptr().as_unsafe_any_origin(), len(value))

    def u64(mut self, value: UInt64):
        fmt_u64(self.buffer(), self.length, Self.cap, value)

    def i32(mut self, value: Int32):
        fmt_i32(self.buffer(), self.length, Self.cap, value)

    def f32(mut self, value: Float32, decimals: Int = 2):
        fmt_f32(self.buffer(), self.length, Self.cap, value, decimals)


def tuple_span[n: Int](ref bytes: StaticTuple[UInt8, n], length: Int, start: Int = 0) -> Span[UInt8, origin_of(bytes)]:
    """Borrow `length` bytes of an inline name or path."""
    return Span(unsafe_ptr=Pointer(to=bytes).unsafe_bitcast[UInt8]().unsafe_offset(start), length=length)


enum AssetFilter(TrivialRegisterPassable, Equatable):
    """Decoded `EditorWorldState.asset_filter`. The state keeps the integer."""

    case all
    case geometry
    case orbs
    case architecture
    case favorites
    case recent

    def to_u32(self) -> UInt32:
        match self:
            case AssetFilter.all: return 0
            case AssetFilter.geometry: return 1
            case AssetFilter.orbs: return 2
            case AssetFilter.architecture: return 3
            case AssetFilter.favorites: return ASSET_FAVORITES
            case AssetFilter.recent: return ASSET_RECENT

    @staticmethod
    def from_u32(raw: UInt32) -> Self:
        match raw:
            case 1: return AssetFilter.geometry
            case 2: return AssetFilter.orbs
            case 3: return AssetFilter.architecture
            case 4: return AssetFilter.favorites
            case 5: return AssetFilter.recent
            case _: return AssetFilter.all

    def accepts(self, category: Self, favorite: Bool) -> Bool:
        """Test one catalog card. Recent picks its own cards, so it accepts any."""
        match self:
            case AssetFilter.all: return True
            case AssetFilter.geometry: return category == AssetFilter.geometry
            case AssetFilter.orbs: return category == AssetFilter.orbs
            case AssetFilter.architecture: return category == AssetFilter.architecture
            case AssetFilter.favorites: return favorite
            case AssetFilter.recent: return True

    def on_shelf(self) -> Bool:
        """Favorites and Recent need the wide drawer."""
        return self == AssetFilter.favorites or self == AssetFilter.recent


struct AssetShelf(Copyable, Movable):
    var favorites: UInt64
    var recent: StaticTuple[UInt32, 8]
    var names: StaticTuple[UInt8, ASSET_CATALOG_COUNT * 48]
    var lengths: StaticTuple[UInt8, ASSET_CATALOG_COUNT]

    def __init__(out self):
        self.favorites = 0
        self.recent = StaticTuple[UInt32, 8](fill=0)
        self.names = StaticTuple[UInt8, ASSET_CATALOG_COUNT * 48](fill=0)
        self.lengths = StaticTuple[UInt8, ASSET_CATALOG_COUNT](fill=0)

    def toggle(mut self, prefab: UInt32):
        if prefab > 0 and prefab <= UInt32(ASSET_CATALOG_COUNT):
            self.favorites ^= UInt64(1) << UInt64(prefab)

    def favorite(self, prefab: UInt32) -> Bool:
        return prefab > 0 and prefab <= UInt32(ASSET_CATALOG_COUNT) and (self.favorites & (UInt64(1) << UInt64(prefab))) != 0

    def spawned(mut self, prefab: UInt32):
        if prefab == 0 or prefab > UInt32(ASSET_CATALOG_COUNT):
            return
        var carry = prefab
        for i in range(8):
            var old = self.recent[i]
            self.recent[i] = carry
            if old == 0 or old == prefab:
                break
            carry = old

    def name(self, prefab: UInt32) -> Span[UInt8, origin_of(self.names)]:
        """Return the pack name of a catalog prefab, or an empty span."""
        var slot = Int(prefab) - 1
        return tuple_span(self.names, Int(self.lengths[slot]), slot * 48)

    def invalidate_names(mut self):
        self.lengths = StaticTuple[UInt8, ASSET_CATALOG_COUNT](fill=0)

    def set_name(mut self, prefab: UInt32, name: StringSpan) -> Bool:
        """Accept only a resolved, spawnable prefab ID. Copy the name before the pack unloads."""
        var b = name.as_bytes()
        if prefab == 0 or prefab > UInt32(ASSET_CATALOG_COUNT) or len(b) == 0 or len(b) > 48:
            return False
        for i in range(len(b)):
            if b[i] < 32 or b[i] > 126:
                return False
        var slot = Int(prefab) - 1
        for i in range(len(b)):
            self.names[slot * 48 + i] = b[i]
        self.lengths[slot] = UInt8(len(b))
        return True


comptime MATERIAL_CHOICES: Int = 32


struct MaterialShelf(Copyable, Movable):
    """The host supplies a compact menu of nonzero packed material handles."""
    var published: Bool
    var count: Int
    var handles: StaticTuple[UInt32, MATERIAL_CHOICES]
    var lengths: StaticTuple[UInt8, MATERIAL_CHOICES]
    var names: StaticTuple[UInt8, MATERIAL_CHOICES * 48]

    def __init__(out self):
        self.published = False
        self.count = 0
        self.handles = StaticTuple[UInt32, MATERIAL_CHOICES](fill=0)
        self.lengths = StaticTuple[UInt8, MATERIAL_CHOICES](fill=0)
        self.names = StaticTuple[UInt8, MATERIAL_CHOICES * 48](fill=0)

    def begin_pack(mut self):
        self.published = True
        self.count = 0

    def find(self, handle: UInt32) -> Int:
        for i in range(self.count):
            if self.handles[i] == handle:
                return i
        return -1

    def bind(mut self, handle: UInt32, name: StringSpan) -> Bool:
        var bytes = name.as_bytes()
        if not self.published or self.count == MATERIAL_CHOICES or handle == 0 or handle > 65535:
            return False
        if self.find(handle) >= 0 or len(bytes) < 1 or len(bytes) > 48:
            return False
        for i in range(len(bytes)):
            if bytes[i] < 32 or bytes[i] > 126:
                return False
            self.names[self.count * 48 + i] = bytes[i]
        self.handles[self.count] = handle
        self.lengths[self.count] = UInt8(len(bytes))
        self.count += 1
        return True

    def resolve(self, current: UInt32, requested: UInt32) -> UInt32:
        if requested > 65535:
            return 0
        if not self.published:
            return requested if requested > 0 else (current % 10 + 1)
        if requested > 0:
            return requested if self.find(requested) >= 0 else 0
        if self.count == 0:
            return 0
        return self.handles[(self.find(current) + 1) % self.count]
