"""Compile-time AccessSpec aliasing checker and typed query masks."""

from std.reflection import reflect
from ecs.registry import CompMask256
from ecs.slab import COMP_DISABLED, COMP_PREFAB
from ecs.archetype import QueryCache
from ecs.world_core import EcsWorld, ecs_make_query_cache_256
from ecs.world_storage import ecs_find_component_by_hash
from ecs.planar_meta import _BuiltinMarker, schema_hash_of

comptime ACCESS_READ: UInt8 = 1
comptime ACCESS_MUT: UInt8 = 2
comptime ACCESS_WITH: UInt8 = 3
comptime ACCESS_WITHOUT: UInt8 = 4
comptime ACCESS_CHANGED: UInt8 = 5
comptime ACCESS_OPT_READ: UInt8 = 6


# Built-in core planar component marker types (IDs 0..7) for typed AccessSpec declarations
struct CoreTransform:
    pass


struct CoreVelocity:
    pass


struct CoreWorld:
    pass


struct CoreRender:
    pass


struct CoreHierarchy:
    pass


struct CorePrefab(_BuiltinMarker):
    comptime BUILTIN_HASH: UInt64 = 0x1006


struct CoreDisabled(_BuiltinMarker):
    comptime BUILTIN_HASH: UInt64 = 0x1007


struct CoreData:
    pass


@always_inline
def _builtin_cid_of[T: AnyType]() -> Int:
    comptime nm = reflect[T].name()
    comptime if nm == reflect[CoreTransform].name():
        return 0
    elif nm == reflect[CoreVelocity].name():
        return 1
    elif nm == reflect[CoreWorld].name():
        return 2
    elif nm == reflect[CoreRender].name():
        return 3
    elif nm == reflect[CoreHierarchy].name():
        return 4
    elif nm == reflect[CorePrefab].name():
        return 5
    elif nm == reflect[CoreDisabled].name():
        return 6
    elif nm == reflect[CoreData].name():
        return 7
    else:
        return -1


@always_inline
def _access_target_hash[T: AnyType]() -> UInt64:
    comptime bcid = _builtin_cid_of[T]()
    comptime if bcid >= 0:
        return UInt64(0x1001 + bcid)
    else:
        return schema_hash_of[T]()


trait AccessMarker:
    """Compile-time component access declaration trait (Read/Mut/With/Without/Changed/Opt)."""
    comptime Target: AnyType
    comptime ACCESS_KIND: UInt8
    comptime BUILTIN_CID: Int
    comptime TARGET_HASH: UInt64


struct Read[T: AnyType](AccessMarker):
    """Declares shared read-only access to component T."""
    comptime Target = Self.T
    comptime ACCESS_KIND: UInt8 = ACCESS_READ
    comptime BUILTIN_CID: Int = _builtin_cid_of[Self.T]()
    comptime TARGET_HASH: UInt64 = _access_target_hash[Self.T]()


struct Mut[T: AnyType](AccessMarker):
    """Declares exclusive mutable access to component T."""
    comptime Target = Self.T
    comptime ACCESS_KIND: UInt8 = ACCESS_MUT
    comptime BUILTIN_CID: Int = _builtin_cid_of[Self.T]()
    comptime TARGET_HASH: UInt64 = _access_target_hash[Self.T]()


struct With[T: AnyType](AccessMarker):
    """Declares structural presence filter on component T (zero data borrow)."""
    comptime Target = Self.T
    comptime ACCESS_KIND: UInt8 = ACCESS_WITH
    comptime BUILTIN_CID: Int = _builtin_cid_of[Self.T]()
    comptime TARGET_HASH: UInt64 = _access_target_hash[Self.T]()


struct Without[T: AnyType](AccessMarker):
    """Declares structural exclusion filter on component T (zero data borrow)."""
    comptime Target = Self.T
    comptime ACCESS_KIND: UInt8 = ACCESS_WITHOUT
    comptime BUILTIN_CID: Int = _builtin_cid_of[Self.T]()
    comptime TARGET_HASH: UInt64 = _access_target_hash[Self.T]()


struct Changed[T: AnyType](AccessMarker):
    """Declares change-detection filter on component T (matches only slabs/tiles modified since last read)."""
    comptime Target = Self.T
    comptime ACCESS_KIND: UInt8 = ACCESS_CHANGED
    comptime BUILTIN_CID: Int = _builtin_cid_of[Self.T]()
    comptime TARGET_HASH: UInt64 = _access_target_hash[Self.T]()


struct Opt[T: AnyType](AccessMarker):
    """Declares optional shared read-only access to component T (does not restrict archetype match)."""
    comptime Target = Self.T
    comptime ACCESS_KIND: UInt8 = ACCESS_OPT_READ
    comptime BUILTIN_CID: Int = _builtin_cid_of[Self.T]()
    comptime TARGET_HASH: UInt64 = _access_target_hash[Self.T]()


def access_is_disjoint[*Ts: AccessMarker]() -> Bool:
    """
    Compile-time aliasing check over an AccessSpec parameter pack:
    returns False if any component appears twice as Mut[T], as both Mut[T] and Read[T]/Opt[T],
    or as contradictory With/Changed/Read/Mut + Without[T].
    """
    comptime n = len(Ts)
    comptime for i in range(n):
        comptime ki = Ts[i].ACCESS_KIND
        comptime hi = Ts[i].TARGET_HASH
        comptime if ki == ACCESS_MUT:
            comptime for j in range(n):
                comptime if i != j:
                    comptime kj = Ts[j].ACCESS_KIND
                    comptime if (
                        (kj == ACCESS_MUT or kj == ACCESS_READ or kj == ACCESS_OPT_READ)
                        and Ts[j].TARGET_HASH == hi
                    ):
                        return False
        comptime if ki == ACCESS_WITHOUT:
            comptime for j in range(n):
                comptime if i != j:
                    comptime kj = Ts[j].ACCESS_KIND
                    comptime if (
                        (kj == ACCESS_READ or kj == ACCESS_MUT or kj == ACCESS_WITH or kj == ACCESS_CHANGED)
                        and Ts[j].TARGET_HASH == hi
                    ):
                        return False
    return True


def assert_disjoint_access[*Ts: AccessMarker]():
    """Compile-time aliasing assertion: fails compilation on Mut/Mut, Mut/Read, or With/Without conflict."""
    comptime assert access_is_disjoint[*Ts](), (
        "AccessSpec aliasing violation: duplicate Mut[T], simultaneous Mut[T]+Read[T], or With[T]+Without[T]!"
    )


def _resolve_marker_cid[M: AccessMarker](world: EcsWorld) -> Int:
    comptime if M.BUILTIN_CID >= 0:
        return M.BUILTIN_CID
    else:
        return ecs_find_component_by_hash(world, M.TARGET_HASH)


def ecs_make_query_typed[*Ts: AccessMarker](
    world: EcsWorld,
    slot: Int,
) -> QueryCache:
    """
    Builds a 256-bit cached QueryCache directly from typed Read/Mut/With/Without/Changed/Opt markers.
    Enforces assert_disjoint_access[*Ts]() at comptime; excludes COMP_DISABLED | COMP_PREFAB unless requested.
    """
    assert_disjoint_access[*Ts]()
    var inc = CompMask256.zero()
    var exc = CompMask256.from_lo(COMP_DISABLED | COMP_PREFAB)
    comptime n = len(Ts)
    comptime for i in range(n):
        comptime k = Ts[i].ACCESS_KIND
        comptime if k == ACCESS_READ or k == ACCESS_MUT or k == ACCESS_WITH or k == ACCESS_WITHOUT or k == ACCESS_CHANGED:
            var cid = _resolve_marker_cid[Ts[i]](world)
            if cid >= 0:
                comptime if k == ACCESS_WITHOUT:
                    exc = exc.with_bit(cid)
                else:
                    inc = inc.with_bit(cid)
                    if cid == 5 or cid == 6:
                        exc = exc.without_bit(cid)
            else:
                comptime if k != ACCESS_WITHOUT:
                    # Unregistered required component: force an unsatisfiable (inc & exc) match.
                    inc.w0 |= 1
                    exc.w0 |= 1
    return ecs_make_query_cache_256(world, slot, inc, exc)
