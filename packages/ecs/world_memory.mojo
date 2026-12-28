"""Page allocation and raw byte copies for ECS world storage."""

from std.memory import OpaquePointer
from ecs.types import AllocPagesFn, FreePagesFn


def _alloc_raw(alloc_fn: AllocPagesFn, size_bytes: UInt64, align_bytes: UInt32 = 64) -> UInt64:
    var p = alloc_fn(size_bytes, align_bytes)
    if not p:
        return 0
    return UInt64(Int(p.value()))


def _no_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    """The allocator of a world that has no host yet."""
    return None


def _no_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C"):
    pass


@always_inline
def free_pages(free_fn: FreePagesFn, addr: UInt64, size_bytes: UInt64):
    """Gives an allocation back to the host. Address 0 holds none."""
    if addr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(addr)), size_bytes)


@always_inline
def free_link(slab_addr: UInt64) -> Pointer[UInt64, MutUntrackedOrigin]:
    """The words a free slab keeps in its own memory: the next free slab and, if the host must free it, its size."""
    return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(slab_addr))


@always_inline
def entity_buffer(addr: UInt64) -> Pointer[UInt64, MutUntrackedOrigin]:
    """Entity handles in memory that the caller owns. Address 0 stands for no buffer, which nobody may read or write."""
    if addr == 0:
        return Pointer[UInt64, MutUntrackedOrigin].unsafe_dangling()
    return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(addr))


@always_inline
def _fn_alloc_to_u64(alloc_fn: AllocPagesFn) -> UInt64:
    var f = alloc_fn
    return Pointer(to=f).unsafe_bitcast[UInt64]()[]


@always_inline
def _fn_free_to_u64(free_fn: FreePagesFn) -> UInt64:
    var f = free_fn
    return Pointer(to=f).unsafe_bitcast[UInt64]()[]


@always_inline
def _round_page_4k(n: UInt64) -> UInt64:
    return (n + 4095) & ~UInt64(4095)


@always_inline
def copy_leaf[size: Int, do: MutOrigin, so: ImmOrigin](dst: Pointer[UInt8, do], src: Pointer[UInt8, so]):
    """Copies one value of `size` bytes, with a single load and store when a scalar has that size."""
    comptime if size == 8:
        dst.unsafe_bitcast[UInt64]()[] = src.unsafe_bitcast[UInt64]()[]
    elif size == 4:
        dst.unsafe_bitcast[UInt32]()[] = src.unsafe_bitcast[UInt32]()[]
    elif size == 2:
        dst.unsafe_bitcast[UInt16]()[] = src.unsafe_bitcast[UInt16]()[]
    else:
        for b in range(size):
            dst[unsafe_offset=b] = src[unsafe_offset=b]


@always_inline
def copy_bytes(dst: Pointer[UInt8, MutUntrackedOrigin], src: Pointer[UInt8, MutUntrackedOrigin], n: Int):
    var i = 0
    while i + 8 <= n:
        copy_leaf[8](dst.unsafe_offset(i), src.unsafe_offset(i))
        i += 8
    while i + 4 <= n:
        copy_leaf[4](dst.unsafe_offset(i), src.unsafe_offset(i))
        i += 4
    while i < n:
        copy_leaf[1](dst.unsafe_offset(i), src.unsafe_offset(i))
        i += 1


@always_inline
def zero_bytes(dst: Pointer[UInt8, MutUntrackedOrigin], n: Int):
    var i = 0
    while i + 8 <= n:
        dst.unsafe_offset(i).unsafe_bitcast[UInt64]()[] = 0
        i += 8
    while i + 4 <= n:
        dst.unsafe_offset(i).unsafe_bitcast[UInt32]()[] = 0
        i += 4
    while i < n:
        dst[unsafe_offset=i] = 0
        i += 1


@always_inline
def _raw_bytes(addr: UInt64) -> Pointer[UInt8, MutUntrackedOrigin]:
    return Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(addr))


@always_inline
def _copy_raw_bytes(dst_addr: UInt64, src_addr: UInt64, n: Int):
    copy_bytes(_raw_bytes(dst_addr), _raw_bytes(src_addr), n)


@always_inline
def _zero_raw_bytes(dst_addr: UInt64, n: Int):
    zero_bytes(_raw_bytes(dst_addr), n)
