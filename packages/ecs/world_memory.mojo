"""Page allocation and raw byte copies for ECS world storage."""

from ecs.types import AllocPagesFn, FreePagesFn


def _alloc_raw(alloc_fn: AllocPagesFn, size_bytes: UInt64) -> UInt64:
    var p = alloc_fn(size_bytes, 64)
    if not p:
        return 0
    return UInt64(Int(p.value()))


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
def _zero_u64_aligned(addr: UInt64, size_bytes: UInt64):
    """Freestanding 256-bit SIMD zero-fill for PAL allocations."""
    var p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    var n_u64 = Int(size_bytes >> 3)
    var z = SIMD[DType.uint64, 4](0)
    var i = 0
    while i + 4 <= n_u64:
        p.unsafe_store(i, z)
        i += 4
    while i < n_u64:
        p[unsafe_offset=i] = 0
        i += 1


@always_inline
def _copy_raw_bytes(dst_addr: UInt64, src_addr: UInt64, n: Int):
    var i = 0
    while i + 8 <= n:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = (
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(src_addr) + i)[]
        )
        i += 8
    while i + 4 <= n:
        Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = (
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(src_addr) + i)[]
        )
        i += 4
    while i < n:
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = (
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(src_addr) + i)[]
        )
        i += 1


@always_inline
def _zero_raw_bytes(dst_addr: UInt64, n: Int):
    var i = 0
    while i + 8 <= n:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = 0
        i += 8
    while i + 4 <= n:
        Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = 0
        i += 4
    while i < n:
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr) + i)[] = 0
        i += 1
