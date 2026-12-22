from std.memory import OpaquePointer
from std.sys import size_of
from vfs.archive import (
    VfsAllocFn, VfsFreeFn, VFS_OK, VFS_ERR_ALLOC, VFS_ERR_STALE,
    VFS_ERR_OVERFLOW, vfs_round_page_4k, vfs_zero_bytes,
)

comptime ASSET_KIND_NONE: UInt8 = 0; comptime ASSET_KIND_MESH: UInt8 = 1; comptime ASSET_KIND_TEXTURE: UInt8 = 2
comptime ASSET_KIND_MATERIAL: UInt8 = 3; comptime ASSET_KIND_SHADER: UInt8 = 4; comptime ASSET_KIND_SCENE: UInt8 = 5
comptime ASSET_KIND_FONT: UInt8 = 6; comptime ASSET_KIND_AUDIO: UInt8 = 7; comptime ASSET_KIND_RAW: UInt8 = 8
comptime ASSET_FLAG_NONE: UInt8 = 0; comptime ASSET_FLAG_LOADED: UInt8 = 1; comptime ASSET_FLAG_DIRTY: UInt8 = 2
comptime ASSET_FLAG_PINNED: UInt8 = 4; comptime ASSET_FLAG_RELOADED: UInt8 = 8
comptime ASSET_HASH_EMPTY: UInt32 = 0; comptime ASSET_HASH_TOMBSTONE: UInt32 = 0xFFFFFFFF
comptime ASSET_MAX_CAPACITY: UInt32 = 1048576


enum AssetKind(TrivialRegisterPassable, Equatable):
    """Typed Mojo 1.3 asset kind enum mirroring `ASSET_KIND_*` UInt8 codes."""

    case none
    case mesh
    case texture
    case material
    case shader
    case scene
    case font
    case audio
    case raw

    @always_inline
    def to_u8(self) -> UInt8:
        match self:
            case AssetKind.none: return ASSET_KIND_NONE
            case AssetKind.mesh: return ASSET_KIND_MESH
            case AssetKind.texture: return ASSET_KIND_TEXTURE
            case AssetKind.material: return ASSET_KIND_MATERIAL
            case AssetKind.shader: return ASSET_KIND_SHADER
            case AssetKind.scene: return ASSET_KIND_SCENE
            case AssetKind.font: return ASSET_KIND_FONT
            case AssetKind.audio: return ASSET_KIND_AUDIO
            case AssetKind.raw: return ASSET_KIND_RAW

    @staticmethod
    @always_inline
    def from_u8(v: UInt8) -> Self:
        match v:
            case 1: return AssetKind.mesh
            case 2: return AssetKind.texture
            case 3: return AssetKind.material
            case 4: return AssetKind.shader
            case 5: return AssetKind.scene
            case 6: return AssetKind.font
            case 7: return AssetKind.audio
            case 8: return AssetKind.raw
            case _: return AssetKind.none


@fieldwise_init
struct AssetHandle(TrivialRegisterPassable, Equatable):
    """64-bit generational asset handle (index + generation + kind + flags)."""
    var index: UInt32
    var generation: UInt16
    var kind: UInt8
    var flags: UInt8

    @staticmethod
    @always_inline
    def invalid() -> Self: return Self(0, 0, 0, 0)
    @always_inline
    def is_valid(self) -> Bool: return self.index != 0 and self.generation != 0
    @always_inline
    def kind_enum(self) -> AssetKind: return AssetKind.from_u8(self.kind)
    @always_inline
    def to_u64(self) -> UInt64:
        return UInt64(self.index) | (UInt64(self.generation) << 32) | (UInt64(self.kind) << 48) | (UInt64(self.flags) << 56)
    @staticmethod
    @always_inline
    def from_u64(v: UInt64) -> Self:
        return Self(UInt32(v & 0xFFFFFFFF), UInt16((v >> 32) & 0xFFFF), UInt8((v >> 48) & 0xFF), UInt8((v >> 56) & 0xFF))
    @always_inline
    def equals(self, other: Self) -> Bool:
        return self.index == other.index and self.generation == other.generation and self.kind == other.kind
    @always_inline
    def __eq__(self, other: Self) -> Bool:
        return self.equals(other)


comptime INVALID_ASSET_HANDLE = AssetHandle(0, 0, 0, 0)


@fieldwise_init
struct AssetSlot(TrivialRegisterPassable):
    """64-byte cache-line-aligned generational asset metadata & hot-reload slot."""
    var path_hash: UInt64
    var data_ptr: UInt64
    var data_size: UInt64
    var mtime_ns: UInt64
    var reload_version: UInt32
    var refcount: UInt32
    var generation: UInt16
    var kind: UInt8
    var flags: UInt8
    var alive: UInt8
    var pad0: UInt8
    var pad1: UInt16
    var next_free: Int32
    var user_tag: UInt32
    var reserved: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self: return Self(0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, -1, 0, 0)


@fieldwise_init
struct AssetRegistry(TrivialRegisterPassable):
    var slots_ptr: UInt64
    var hash_keys_ptr: UInt64
    var hash_vals_ptr: UInt64
    var alloc_bytes: UInt64
    var capacity: UInt32
    var hash_mask: UInt32
    var live_count: UInt32
    var tombstone_count: UInt32
    var free_head: Int32
    var reserved0: UInt32
    var total_reloads: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self: return Self(0, 0, 0, 0, 0, 0, 0, 0, -1, 0, 0)

    @always_inline
    def _slots(self) -> Pointer[AssetSlot, MutUntrackedOrigin]:
        return Pointer[AssetSlot, MutUntrackedOrigin](unsafe_from_address=Int(self.slots_ptr))

    @always_inline
    def _keys(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(self.hash_keys_ptr))

    @always_inline
    def _vals(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(self.hash_vals_ptr))


@always_inline
def _next_pow2(v: UInt32) -> UInt32:
    var p: UInt32 = 8
    while p < v and p < (UInt32(1) << 30):
        p <<= 1
    return p

@always_inline
def _hash_mix(h: UInt64) -> UInt64:
    var x = (h ^ (h >> 33)) * 0xFF51AFD7ED558CCD
    return x ^ (x >> 33)


def _reg_rehash(mut reg: AssetRegistry):
    var cap_h = Int(reg.hash_mask) + 1
    var keys = reg._keys()
    var vals = reg._vals()
    var slots = reg._slots()
    for i in range(cap_h):
        keys[unsafe_offset=i] = 0; vals[unsafe_offset=i] = ASSET_HASH_EMPTY
    reg.tombstone_count = 0
    for idx in range(1, Int(reg.capacity)):
        var s = slots[unsafe_offset=idx]
        if s.alive == 0 or s.path_hash == 0:
            continue
        var pos = Int(_hash_mix(s.path_hash) & UInt64(reg.hash_mask))
        for _ in range(cap_h):
            if vals[unsafe_offset=pos] == ASSET_HASH_EMPTY:
                keys[unsafe_offset=pos] = s.path_hash; vals[unsafe_offset=pos] = UInt32(idx)
                break
            pos = (pos + 1) & Int(reg.hash_mask)


def asset_reg_init(mut reg: AssetRegistry, alloc_fn: VfsAllocFn, max_assets: UInt32) -> Int32:
    reg = AssetRegistry.empty()
    if max_assets == 0 or max_assets > ASSET_MAX_CAPACITY:
        return VFS_ERR_OVERFLOW
    var total_slots = max_assets + 1
    var hash_cap = _next_pow2(total_slots * 2)
    var slots_bytes = UInt64(total_slots) * UInt64(size_of[AssetSlot]())
    var keys_bytes = UInt64(hash_cap) * 8
    var alloc_bytes = vfs_round_page_4k(slots_bytes + keys_bytes + UInt64(hash_cap) * 4)
    var mem = alloc_fn(alloc_bytes, 64)
    if not mem:
        return VFS_ERR_ALLOC
    var base = UInt64(Int(mem.value()))
    vfs_zero_bytes(base, alloc_bytes)
    var slots = Pointer[AssetSlot, MutUntrackedOrigin](unsafe_from_address=Int(base))
    for i in range(1, Int(total_slots)):
        var nf: Int32 = Int32(i + 1) if i + 1 < Int(total_slots) else -1
        slots[unsafe_offset=i] = AssetSlot(0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, nf, 0, 0)
    reg = AssetRegistry(base, base + slots_bytes, base + slots_bytes + keys_bytes, alloc_bytes, total_slots, hash_cap - 1, 0, 0, 1, 0, 0)
    return VFS_OK


def asset_reg_destroy(mut reg: AssetRegistry, free_fn: VfsFreeFn):
    if reg.slots_ptr != 0 and reg.alloc_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(reg.slots_ptr)), reg.alloc_bytes)
    reg = AssetRegistry.empty()


def asset_is_valid(reg: AssetRegistry, h: AssetHandle) -> Bool:
    if reg.slots_ptr == 0 or not h.is_valid() or h.index >= reg.capacity:
        return False
    var s = reg._slots()[unsafe_offset=Int(h.index)]
    return s.alive != 0 and s.generation == h.generation and s.kind == h.kind


def asset_find_by_hash(reg: AssetRegistry, path_hash: UInt64) -> AssetHandle:
    if reg.slots_ptr == 0 or path_hash == 0:
        return INVALID_ASSET_HANDLE
    var cap_h = Int(reg.hash_mask) + 1
    var keys = reg._keys()
    var vals = reg._vals()
    var slots = reg._slots()
    var pos = Int(_hash_mix(path_hash) & UInt64(reg.hash_mask))
    for _ in range(cap_h):
        var v = vals[unsafe_offset=pos]
        if v == ASSET_HASH_EMPTY:
            return INVALID_ASSET_HANDLE
        if v != ASSET_HASH_TOMBSTONE and keys[unsafe_offset=pos] == path_hash:
            var s = slots[unsafe_offset=Int(v)]
            if s.alive != 0:
                return AssetHandle(v, s.generation, s.kind, s.flags)
        pos = (pos + 1) & Int(reg.hash_mask)
    return INVALID_ASSET_HANDLE


def asset_register(
    mut reg: AssetRegistry, path_hash: UInt64, kind: UInt8,
    data_ptr: UInt64, data_size: UInt64, mtime_ns: UInt64,
) -> AssetHandle:
    if reg.slots_ptr == 0 or kind == ASSET_KIND_NONE:
        return INVALID_ASSET_HANDLE
    if path_hash != 0:
        var existing = asset_find_by_hash(reg, path_hash)
        if existing.is_valid():
            if existing.kind != kind:
                return INVALID_ASSET_HANDLE
            reg._slots()[unsafe_offset=Int(existing.index)].refcount += 1
            return existing
    if reg.free_head <= 0:
        return INVALID_ASSET_HANDLE
    var cap_h = Int(reg.hash_mask) + 1
    if Int(reg.live_count + reg.tombstone_count) * 2 >= cap_h:
        _reg_rehash(reg)
    var slot_idx = reg.free_head
    var slots = reg._slots()
    var old_slot = slots[unsafe_offset=Int(slot_idx)]
    reg.free_head = old_slot.next_free
    var gen = old_slot.generation if old_slot.generation != 0 else UInt16(1)
    var fl: UInt8 = ASSET_FLAG_LOADED if data_ptr != 0 else ASSET_FLAG_NONE
    slots[unsafe_offset=Int(slot_idx)] = AssetSlot(path_hash, data_ptr, data_size, mtime_ns, 1, 1, gen, kind, fl, 1, 0, 0, -1, 0, 0)
    reg.live_count += 1
    if path_hash != 0:
        var keys = reg._keys()
        var vals = reg._vals()
        var pos = Int(_hash_mix(path_hash) & UInt64(reg.hash_mask))
        var first_tomb: Int = -1
        for _ in range(cap_h):
            var v = vals[unsafe_offset=pos]
            if v == ASSET_HASH_EMPTY:
                var dst = first_tomb if first_tomb >= 0 else pos
                if first_tomb >= 0:
                    reg.tombstone_count -= 1
                keys[unsafe_offset=dst] = path_hash; vals[unsafe_offset=dst] = UInt32(slot_idx)
                break
            if v == ASSET_HASH_TOMBSTONE and first_tomb < 0:
                first_tomb = pos
            pos = (pos + 1) & Int(reg.hash_mask)
    return AssetHandle(UInt32(slot_idx), gen, kind, fl)


def asset_register_kind(
    mut reg: AssetRegistry, path_hash: UInt64, kind: AssetKind,
    data_ptr: UInt64, data_size: UInt64, mtime_ns: UInt64,
) -> AssetHandle:
    return asset_register(reg, path_hash, kind.to_u8(), data_ptr, data_size, mtime_ns)


def asset_acquire(mut reg: AssetRegistry, h: AssetHandle) -> Int32:
    if not asset_is_valid(reg, h):
        return VFS_ERR_STALE
    var slots = reg._slots()
    slots[unsafe_offset=Int(h.index)].refcount += 1
    return Int32(slots[unsafe_offset=Int(h.index)].refcount)


def asset_release(mut reg: AssetRegistry, h: AssetHandle, mut out_evicted_data_ptr: UInt64) -> Int32:
    out_evicted_data_ptr = 0
    if not asset_is_valid(reg, h):
        return VFS_ERR_STALE
    var slots = reg._slots()
    var s = slots[unsafe_offset=Int(h.index)]
    if s.refcount > 1:
        s.refcount -= 1; slots[unsafe_offset=Int(h.index)] = s
        return Int32(s.refcount)
    out_evicted_data_ptr = s.data_ptr
    if s.path_hash != 0:
        var cap_h = Int(reg.hash_mask) + 1
        var keys = reg._keys()
        var vals = reg._vals()
        var pos = Int(_hash_mix(s.path_hash) & UInt64(reg.hash_mask))
        for _ in range(cap_h):
            var v = vals[unsafe_offset=pos]
            if v == ASSET_HASH_EMPTY:
                break
            if v == h.index and keys[unsafe_offset=pos] == s.path_hash:
                vals[unsafe_offset=pos] = ASSET_HASH_TOMBSTONE; reg.tombstone_count += 1
                break
            pos = (pos + 1) & Int(reg.hash_mask)
    var next_gen = s.generation + 1
    if next_gen == 0:
        next_gen = 1
    slots[unsafe_offset=Int(h.index)] = AssetSlot(0, 0, 0, 0, 0, 0, next_gen, 0, 0, 0, 0, 0, reg.free_head, 0, 0)
    reg.free_head = Int32(h.index); reg.live_count -= 1
    return 0


def asset_get_slot(reg: AssetRegistry, h: AssetHandle, mut out_slot: AssetSlot) -> Int32:
    out_slot = AssetSlot.empty()
    if not asset_is_valid(reg, h): return VFS_ERR_STALE
    out_slot = reg._slots()[unsafe_offset=Int(h.index)]
    return VFS_OK

def asset_set_payload(mut reg: AssetRegistry, h: AssetHandle, data_ptr: UInt64, data_size: UInt64, user_tag: UInt32) -> Int32:
    if not asset_is_valid(reg, h): return VFS_ERR_STALE
    var slots = reg._slots()
    var s = slots[unsafe_offset=Int(h.index)]
    s.data_ptr = data_ptr; s.data_size = data_size; s.user_tag = user_tag
    if data_ptr != 0: s.flags |= ASSET_FLAG_LOADED
    slots[unsafe_offset=Int(h.index)] = s
    return VFS_OK

def asset_mark_reloaded(mut reg: AssetRegistry, h: AssetHandle, new_data_ptr: UInt64, new_data_size: UInt64, new_mtime_ns: UInt64) -> Int32:
    if not asset_is_valid(reg, h): return VFS_ERR_STALE
    var slots = reg._slots()
    var s = slots[unsafe_offset=Int(h.index)]
    s.data_ptr = new_data_ptr; s.data_size = new_data_size; s.mtime_ns = new_mtime_ns; s.reload_version += 1
    s.flags |= ASSET_FLAG_RELOADED | (ASSET_FLAG_LOADED if new_data_ptr != 0 else ASSET_FLAG_NONE)
    slots[unsafe_offset=Int(h.index)] = s; reg.total_reloads += 1
    return Int32(s.reload_version)

def asset_needs_reload(reg: AssetRegistry, h: AssetHandle, observed_mtime_ns: UInt64) -> Bool:
    if not asset_is_valid(reg, h): return False
    return observed_mtime_ns > reg._slots()[unsafe_offset=Int(h.index)].mtime_ns

def asset_clear_reloaded_flag(mut reg: AssetRegistry, h: AssetHandle) -> Int32:
    if not asset_is_valid(reg, h): return VFS_ERR_STALE
    reg._slots()[unsafe_offset=Int(h.index)].flags &= ~ASSET_FLAG_RELOADED
    return VFS_OK


def verify_vfs_handle_layouts():
    comptime assert size_of[AssetHandle]() == 8, "AssetHandle must be 8 bytes"
    comptime assert size_of[AssetSlot]() == 64, "AssetSlot must be 64 bytes"
