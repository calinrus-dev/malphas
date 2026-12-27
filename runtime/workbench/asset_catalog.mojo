"""Session-local asset preferences keyed by prefab identity, never by display order."""

from std.utils import StaticTuple
from scene.scene_prefabs import PREFAB_GOLD_ORB
from ui.input import ui_is_text_code
from ui.utf8 import utf8_decode
from workbench.state_fmt import text_span

comptime ASSET_CATALOG_COUNT: Int = Int(PREFAB_GOLD_ORB)
comptime ASSET_FAVORITES: UInt32 = 4
comptime ASSET_RECENT: UInt32 = 5


def _has_glyphs(name: Span[UInt8, _]) -> Bool:
    """Whether a name in UTF-8 only has printable ASCII and Latin-1, which the fonts of the interface cover."""
    var i = 0
    while i < len(name):
        var ch = utf8_decode(name.unsafe_ptr().as_imm(), len(name), i)
        if not ui_is_text_code(UInt32(ch.code)):
            return False
        i += ch.size
    return True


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

    def invalidate_names(mut self):
        self.lengths = StaticTuple[UInt8, ASSET_CATALOG_COUNT](fill=0)

    def name(self, prefab: UInt32) -> Span[UInt8, origin_of(self.names)]:
        """The name that a pack gave to a catalog prefab. Empty for the ones that keep their own."""
        var slot = Int(prefab) - 1
        return text_span(self.names)[slot * 48 : slot * 48 + Int(self.lengths[slot])]

    def set_name(mut self, prefab: UInt32, name: StringSpan) -> Bool:
        """Accept only a resolved, spawnable prefab ID. Copy the name before the pack unloads."""
        var b = name.as_bytes()
        if prefab == 0 or prefab > UInt32(ASSET_CATALOG_COUNT) or len(b) == 0 or len(b) > 48 or not _has_glyphs(b):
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

    def name(self, index: Int) -> Span[UInt8, origin_of(self.names)]:
        return text_span(self.names)[index * 48 : index * 48 + Int(self.lengths[index])]

    def bind(mut self, handle: UInt32, name: StringSpan) -> Bool:
        var bytes = name.as_bytes()
        if not self.published or self.count == MATERIAL_CHOICES or handle == 0 or handle > 65535:
            return False
        if self.find(handle) >= 0 or len(bytes) < 1 or len(bytes) > 48 or not _has_glyphs(bytes):
            return False
        for i in range(len(bytes)):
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
