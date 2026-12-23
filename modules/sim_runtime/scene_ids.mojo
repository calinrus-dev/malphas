"""Component ids of a scene file."""

from std.benchmark import keep
from ecs.registry import MAX_COMPONENTS, CompMask256
from ecs.snapshot_ids import ecs_snapshot_renumber
from ecs.world import EcsWorld
from ecs.world_storage import ecs_find_component_by_hash
from vfs.vfs import MsceneSchemaEntry, MsceneView, mscene_read_schema


def match_scene_components(world: EcsWorld, view: MsceneView) -> Bool:
    """Gives each component of a loaded file the id it has in `world`, found by its schema hash.

    A component that `world` does not know keeps its id, or takes a free one if `world` uses that id. Call it
    before the snapshot loads. Returns False if the file is damaged or holds too many components.
    """
    var ids = Array[UInt8, MAX_COMPONENTS](fill=0)
    var id_of = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ids.unsafe_ptr()))
    var used = CompMask256.zero()
    for cid in range(MAX_COMPONENTS):
        id_of[unsafe_offset=cid] = UInt8(cid)
        if world.comp_descs()[unsafe_offset=cid].name_hash != 0:
            used = used.with_bit(cid)
    for i in range(view.header.schema_count):
        var entry = MsceneSchemaEntry.empty()
        _ = mscene_read_schema(view, i, entry)
        var saved = Int(entry.comp_id)
        if saved < 64 or saved >= MAX_COMPONENTS:
            continue
        var cid = ecs_find_component_by_hash(world, entry.schema_hash)
        if cid < 0:
            cid = saved
            while cid < MAX_COMPONENTS and used.has(cid):
                cid += 1
            if cid == MAX_COMPONENTS:
                return False
            used = used.with_bit(cid)
        id_of[unsafe_offset=saved] = UInt8(cid)
    var ok = ecs_snapshot_renumber(
        view.payload_ptr, view.payload_size, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ids.unsafe_ptr()))
    )
    keep(ids)
    return ok
