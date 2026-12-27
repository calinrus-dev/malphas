"""C entry points for the trusted project's independent systems module."""

from abi.host import HostTable, MALPHAS_ABI_VERSION
from ecs import World
from ecs.world import EcsWorld
from input import InputActionMap
from sim_runtime.project_layout import project_layout_hash
from game_systems import tick


@export("malphas_reload")
def malphas_reload(host: Optional[Pointer[HostTable, MutUntrackedOrigin]], prev_world_ptr: UInt64) abi("C") -> Int32:
    if not host or host.value()[].abi_version != MALPHAS_ABI_VERSION or prev_world_ptr == 0:
        return -1
    return 0


@export("malphas_system_tick")
def malphas_system_tick(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    if layout != project_layout_hash():
        return -1
    var ecs_ptr = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(world))
    var actions = Pointer[InputActionMap, ImmAnyOrigin](unsafe_from_address=Int(keys))
    var raw = EcsWorld.empty()
    swap(raw, ecs_ptr[])
    var owned = World.from_raw(raw^)
    tick(owned, actions[], Pointer(to=dt_bits).unsafe_bitcast[Float32]()[])
    ecs_ptr[] = owned^.into_raw()
    return 0
