"""C entry points for the trusted project's independent systems module."""

from std.sys import size_of
from abi.host import HostTable, MALPHAS_ABI_VERSION
from ecs.world import EcsWorld
from input import InputActionMap
from game_systems import tick


@export("malphas_reload")
def malphas_reload(host: Optional[Pointer[HostTable, MutUntrackedOrigin]], prev_world_ptr: UInt64) abi("C") -> Int32:
    if not host or host.value()[].abi_version != MALPHAS_ABI_VERSION or prev_world_ptr == 0:
        return -1
    return 0


@export("malphas_system_tick")
def malphas_system_tick(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    if layout != (UInt64(size_of[EcsWorld]()) << 32 | UInt64(size_of[InputActionMap]())):
        return -1
    var ecs = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(world))
    var actions = Pointer[InputActionMap, ImmutAnyOrigin](unsafe_from_address=Int(keys))
    tick(ecs[], actions[], Pointer(to=dt_bits).unsafe_bitcast[Float32]()[])
    return 0
