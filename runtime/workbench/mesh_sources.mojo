"""A bounded copy of host-resolved geometry. No borrowed pack pointers survive a frame."""

from std.utils import StaticTuple
from abi.host import GpuTelemetry, MESH_POOL_BUILTIN
from ecs.archetype import entity_index, make_entity_id
from ecs.slab import (
    COL_PACKED_META, COL_SCALE_Y, DIRTY_CH_XFORM, DIRTY_CH_RENDER, DIRTY_CH_EDITOR,
    slab_col_f32, slab_col_u32, slab_header, slab_has_col, slab_mark_row_epoch, unpack_mesh_asset_id,
)
from ecs.world import EcsWorld, ecs_frame, ecs_get_telemetry, ecs_is_alive, ecs_parent_frame
from scene.scene_components import PRIM_CUBE, PRIM_SPHERE, PRIM_TORUS, PRIM_PLANE
from scene.scene_refs import ecs_get_authored_mesh


struct MeshSources(Copyable, Movable):
    var published: Bool
    var builtin_pool: Bool
    var slots: StaticTuple[Int32, 6]
    var bottoms: StaticTuple[Float32, 6]

    def __init__(out self):
        self.published = False
        self.builtin_pool = False
        self.slots = StaticTuple[Int32, 6](fill=-1)
        self.bottoms = StaticTuple[Float32, 6](fill=0)

    def begin_pack(mut self):
        self.published = True
        self.builtin_pool = False
        self.slots = StaticTuple[Int32, 6](fill=-1)

    def sync_builtin_pool(mut self, telemetry_ptr: UInt64) -> Bool:
        """Bind only the geometry installed by vk_mesh.c. Preserve explicit pack catalogs."""
        var builtin = False
        if telemetry_ptr != 0:
            var gpu = Pointer[GpuTelemetry, ImmAnyOrigin](unsafe_from_address=Int(telemetry_ptr))
            builtin = gpu[].reserved0 == MESH_POOL_BUILTIN and gpu[].mesh_count >= 3
        if builtin == self.builtin_pool:
            return False
        if not builtin:
            self = MeshSources()
            return True
        self.begin_pack()
        _ = self.bind(PRIM_CUBE, 0, 3, -0.5)
        _ = self.bind(PRIM_SPHERE, 1, 3, -0.5)
        _ = self.bind(PRIM_TORUS, 2, 3, -0.48)  # Outer radius in the XY plane.
        self.builtin_pool = True
        return True

    def bind(mut self, kind: UInt32, slot: UInt32, mesh_count: UInt32, bottom_y: Float32) -> Bool:
        if not self.published or kind < PRIM_CUBE or kind > PRIM_PLANE:
            return False
        if slot >= mesh_count or slot > 4095 or not (abs(bottom_y) < 1e10):
            return False
        for i in range(6):
            if self.slots[i] == Int32(slot) and Int(kind) - 1 != i:
                return False
        self.slots[Int(kind) - 1] = Int32(slot)
        self.bottoms[Int(kind) - 1] = bottom_y
        return True

    def available(self, kind: UInt32) -> Bool:
        if kind < PRIM_CUBE or kind > PRIM_PLANE:
            return False
        if not self.published:
            return kind <= PRIM_TORUS
        return self.slots[Int(kind) - 1] >= 0

    def count(self) -> Int:
        var n = 0
        for k in range(1, 7):
            if self.available(UInt32(k)):
                n += 1
        return n

    def tool_kind(self, kind: UInt32) -> StaticString:
        if kind == PRIM_CUBE: return "cube" if self.published else "first"
        if kind == PRIM_SPHERE: return "sphere" if self.published else "second"
        if kind == PRIM_TORUS: return "torus" if self.published else "third"
        if kind == PRIM_PLANE: return "plane"
        return "capsule" if kind == 4 else "cylinder"

    @always_inline
    def title(self, kind: UInt32) -> String:
        if not self.published:
            if kind == PRIM_CUBE: return String("First mesh")
            if kind == PRIM_SPHERE: return String("Second mesh")
            return String("Third mesh")
        if kind == PRIM_CUBE: return String("Cube")
        if kind == PRIM_SPHERE: return String("Sphere")
        if kind == PRIM_TORUS: return String("Torus")
        if kind == PRIM_PLANE: return String("Plane")
        return String("Capsule") if kind == 4 else String("Cylinder")


def object_mesh(world: EcsWorld, eid: UInt64) -> Int:
    if not ecs_is_alive(world, eid):
        return -1
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_PACKED_META):
        return -1
    return Int(unpack_mesh_asset_id(slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]))


def change_mesh(mut world: EcsWorld, eid: UInt64, slot: Int) -> Bool:
    if slot < 0 or slot > 4095 or object_mesh(world, eid) < 0:
        return False
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)
    var row = Int(rec.row_in_slab)
    meta[unsafe_offset=row] = (meta[unsafe_offset=row] & 0xF000FFFF) | (UInt32(slot) << 16)
    slab_mark_row_epoch(rec.slab_ptr, row, world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
    return True


def floor_target(src: MeshSources, world: EcsWorld, eid: UInt64, mut y: Float32) -> Bool:
    if not src.published:
        return False
    var mesh = object_mesh(world, eid)
    if mesh < 0:
        return False
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    if not slab_has_col(slab_header(rec.slab_ptr)[], COL_SCALE_Y):
        return False
    var up = ecs_parent_frame(world, eid).y
    var f = ecs_frame(world, eid)
    # Only its local Y changes, so that has to be vertical.
    if up.x != 0 or up.z != 0 or not (f.x.length() > 0 and f.y.length() > 0 and f.z.length() > 0):
        return False
    for i in range(6):
        if src.slots[i] == Int32(mesh):
            var t = ecs_get_telemetry(world, eid)
            var bottom = src.bottoms[i] * f.y.y
            if f.y.x != 0 or f.y.z != 0:
                bottom = (abs(f.x.y) + abs(f.y.y) + abs(f.z.y)) * Float32(-0.5)  # Tilted: the box around the mesh.
            y = t.local_y - t.world_y - bottom
            return abs(y) < 1e20
    return False


def rebind_scene_meshes(mut world: EcsWorld, src: MeshSources) -> Int:
    """Remap every live AuthoredMeshRef entity's raw mesh slot to the active catalog order."""
    guard src.published else:
        return 0
    var remapped = 0
    var ents = world.entities()
    for idx in range(1, Int(world.max_entities)):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive():
            continue
        var eid = make_entity_id(UInt32(idx), world.generation_of(idx))
        var kind = ecs_get_authored_mesh(world, eid)
        if kind >= PRIM_CUBE and kind <= PRIM_PLANE and src.available(kind):
            var want = Int(src.slots[Int(kind) - 1])
            if object_mesh(world, eid) != want and change_mesh(world, eid, want):
                remapped += 1
    return remapped
