"""Session-local asset preferences keyed by prefab identity, never by display order."""

from std.utils import StaticTuple
from ecs.world import PREFAB_GOLD_ORB

comptime ASSET_CATALOG_COUNT: Int = Int(PREFAB_GOLD_ORB)
comptime ASSET_FAVORITES: UInt32 = 4
comptime ASSET_RECENT: UInt32 = 5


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

    def set_name(mut self, prefab: UInt32, name: StringSlice) -> Bool:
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
