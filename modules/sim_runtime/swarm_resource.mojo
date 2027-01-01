"""GPU particles and voxels for project systems, over the swarm table that the host binds as an ECS resource."""

from std.reflection import reflect
from std.sys import size_of
from abi.constants import RESOURCE_HOST_SWARM_HASH, SWARM_MODE_EXTERNAL_VOXEL
from abi.host import ParticleEmitter, SwarmTable, VoxelInstance32, _struct_at, host_emit_particles
from ecs import World
from scene.gpu_slots import scene_resource


@fieldwise_init
struct SwarmLink(TrivialRegisterPassable):
    """16 bytes under `RESOURCE_HOST_SWARM_HASH`. The address comes first, so code that reads a `UInt64` there gets it."""

    var table: UInt64  # Of the `SwarmTable`, 0 on a host without a GPU
    var voxel_slots: UInt32  # What this world configured. The pool of `--swarm` does not count
    var pad: UInt32


def _swarm_link(ref world: World) -> Optional[Pointer[SwarmLink, origin_of(world)]]:
    comptime assert size_of[SwarmLink]() == 16, "SwarmLink must be 16 bytes"
    comptime assert reflect[SwarmLink].field_offset[name="table"]() == 0, "SwarmLink.table must come first"
    return scene_resource[SwarmLink](world, RESOURCE_HOST_SWARM_HASH)


def sim_emit_particles(world: World, emitter: ParticleEmitter) -> Bool:
    """Queues a burst for the next frame. False without a GPU, or when the host refuses it or has no room for it."""
    var link = _swarm_link(world)
    return Bool(link) and host_emit_particles(link.value()[].table, emitter) == 0


def sim_configure_voxels(mut world: World, slots: Int) -> Bool:
    """Replaces the GPU swarm with `slots` hidden voxels, which go away with this world.

    It waits for the GPU, so call it when a level starts. False without a GPU, for a count below 1 or above
    `SwarmTable.max_entities`, and when the host has no memory. The last one leaves no voxels at all.
    """
    var link = _swarm_link(world)
    var table = _struct_at[SwarmTable](link.value()[].table if link else 0)
    guard table and 0 < slots <= Int(table.value().max_entities) else:
        return False
    var done = table.value().configure(table.value().ctx, UInt32(slots), SWARM_MODE_EXTERNAL_VOXEL) == 0
    link.value()[].voxel_slots = UInt32(slots) if done else UInt32(0)
    return done


def sim_write_voxels(world: World, first: Int, voxels: Span[VoxelInstance32, _]) -> Bool:
    """Copies `voxels` to the slots from `first` on. False, without a change, if this world did not configure all of them."""
    var link = _swarm_link(world)
    guard link and 0 <= first <= Int(link.value()[].voxel_slots) - len(voxels) else:
        return False
    var table = _struct_at[SwarmTable](link.value()[].table)
    guard table else:
        return False
    return table.value().write_voxels(
        table.value().ctx, UInt32(first), voxels.unsafe_ptr().as_imm().unsafe_bitcast[NoneType](), UInt32(len(voxels)),
    ) == 0


def sim_release_voxels(mut world: World):
    """Frees the voxels that this world configured, if any. The host calls it before it replaces a world.

    Never call it on shutdown: Linux and macOS destroy the renderer, which owns the table, before the core.
    """
    var link = _swarm_link(world)
    guard link and link.value()[].voxel_slots != 0 else:
        return
    var table = _struct_at[SwarmTable](link.value()[].table).value()
    _ = table.configure(table.ctx, 0, SWARM_MODE_EXTERNAL_VOXEL)
    link.value()[].voxel_slots = 0
