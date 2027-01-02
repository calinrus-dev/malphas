"""Convex hulls and static triangle meshes of a world, built at the scale of the entities that bind them."""

from std.math import isfinite
from std.memory import Pointer
from std.sys import size_of
from abi.host import GlbImport, GlbMesh, HostRenderTable
from ecs import Entity, World
from ecs.archetype import entity_index, make_entity_id
from ecs.planar_meta import schema_hash_of
from ecs.slab import COL_PACKED_META, slab_col_u32, slab_has_col, slab_header, unpack_mesh_asset_id
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_get_planar_fast, ecs_register_resource, ecs_register_typed, ecs_set_typed
from ecs.world_storage import ecs_find_component_by_hash
from math.vec import Vec3f
from physics import (
    BODY_DYNAMIC, BODY_FLAG_ALIVE, SHAPE_HULL, SHAPE_MESH, BodyDesc, PhysicsHull, PhysicsMesh, PhysicsWorld,
    physics_hull_build, physics_mesh_build, physics_mesh_destroy,
)
from physics.hull import HULL_OK
from physics.mesh import MESH_OK
from scene.gpu_slots import scene_resource
from scene.scene_components import (
    COLLIDER_BOX, COLLIDER_CAPSULE, COLLIDER_HULL, COLLIDER_MESH, COLLIDER_SPHERE, COLLIDER_TRIMESH, Collider,
    LevelColliderRef,
)
from sim_runtime.physics_resource import sim_physics

comptime RESOURCE_LEVEL_COLLIDERS_HASH: UInt64 = 0x4D4C50484C434F4C  # "MLPHLCOL"
comptime LEVEL_REF_FROM_MESH: UInt32 = 1  # In LevelColliderRef.flags: the mesh that the entity shows chose the collider
comptime FIRST_GEOMETRIES: Int = 64
comptime SAME_SCALE: Float32 = 1e-5  # Relative. The axes below a parent that turns lose this much to rounding
comptime THIN: Float32 = 0.02  # Least thickness in meters of the box that stands in for a flat mesh


struct LevelShape:
    """A geometry at one scale. Bodies hold the address of its hull or mesh, so it never moves."""

    var next: Pointer[LevelShape, MutUntrackedOrigin]
    """The shapes of a geometry form a ring."""
    var scale: Vec3f
    var kind: UInt32
    """SHAPE_HULL or SHAPE_MESH."""
    var built: Bool
    """False if physics refuses the geometry at this scale. Kept, so that no tick tries again."""
    var mesh: PhysicsMesh
    var hull: PhysicsHull

    def address(self) -> UInt64:
        """As `body_level_address` returns it for a body of this shape."""
        return UInt64(Int(Pointer(to=self.hull))) if self.kind == SHAPE_HULL else UInt64(Int(Pointer(to=self.mesh)))

    def fits(self, kind: UInt32, scale: Vec3f) -> Bool:
        return (
            self.kind == kind
            and abs(self.scale.x - scale.x) <= SAME_SCALE * scale.x
            and abs(self.scale.y - scale.y) <= SAME_SCALE * scale.y
            and abs(self.scale.z - scale.z) <= SAME_SCALE * scale.z
        )


@fieldwise_init
struct LevelGeometry(ImplicitlyCopyable, Movable):
    """Points without a scale, followed in memory by three indices per triangle."""

    var points: Pointer[Vec3f, MutUntrackedOrigin]
    var bytes: UInt64  # 0 once `_retire` has emptied it, until the next one registered takes its place
    var point_count: UInt32
    var triangle_count: UInt32
    var source: Optional[Pointer[Float32, ImmUntrackedOrigin]]
    """The positions of the imported mesh that this copies."""
    var shapes: Optional[Pointer[LevelShape, MutUntrackedOrigin]]
    """The one found last. Bodies ask in the same order in every tick, so the next one is seldom far from it."""
    var owner: UInt64
    """The entity of a voxel chunk, or 0. The id in its `LevelColliderRef` can come from another session."""

    def indices(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self.points.unsafe_offset(Int(self.point_count)).unsafe_bitcast[UInt32]()


@fieldwise_init
struct LevelColliderBank(Copyable, Movable):
    """The ECS resource with the geometries of a world. The id of one is its place in `table`, from 1."""

    var table: Optional[Pointer[LevelGeometry, MutUntrackedOrigin]]
    var capacity: UInt32
    var count: UInt32
    var host: Optional[HostRenderTable]
    """Keeps the triangles of the imported meshes."""

    @staticmethod
    def empty() -> Self:
        return Self(None, 0, 0, None)


def _bank_of(mut ecs: World) -> Optional[Pointer[LevelColliderBank, origin_of(ecs)]]:
    return scene_resource[LevelColliderBank](ecs, RESOURCE_LEVEL_COLLIDERS_HASH)


def _ensure_bank(mut ecs: World) -> Optional[Pointer[LevelColliderBank, origin_of(ecs)]]:
    if not _bank_of(ecs):
        _ = ecs_register_resource(ecs.raw_mut(), RESOURCE_LEVEL_COLLIDERS_HASH, size_of[LevelColliderBank](), 8)
        var made = _bank_of(ecs)
        if made:
            made.value()[] = LevelColliderBank.empty()
    return _bank_of(ecs)


def _alloc_of(ecs: World) -> AllocPagesFn:
    var addr = ecs.raw().alloc_fn_addr
    return Pointer(to=addr).unsafe_bitcast[AllocPagesFn]()[]


def _free_of(ecs: World) -> FreePagesFn:
    var addr = ecs.raw().free_fn_addr
    return Pointer(to=addr).unsafe_bitcast[FreePagesFn]()[]


def _free_shape(shape: Pointer[LevelShape, MutUntrackedOrigin], free_fn: FreePagesFn):
    physics_mesh_destroy(shape[].mesh, free_fn)
    free_fn(shape.unsafe_bitcast[NoneType](), UInt64(size_of[LevelShape]()))


def _build_shape(
    kind: UInt32, scale: Vec3f, points: Pointer[Vec3f, ImmAnyOrigin], point_count: Int,
    indices: Pointer[UInt32, ImmAnyOrigin], triangle_count: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Optional[Pointer[LevelShape, MutUntrackedOrigin]]:
    """Builds a geometry at a scale. None without memory."""
    var scaled = alloc_fn(UInt64(point_count * size_of[Vec3f]()), 64)
    if not scaled:
        return None
    var cloud = scaled.value().unsafe_bitcast[Vec3f]()
    var pages = alloc_fn(UInt64(size_of[LevelShape]()), 64)
    if pages:
        for i in range(point_count):
            var p = points[unsafe_offset=i]
            cloud[unsafe_offset=i] = Vec3f(p.x * scale.x, p.y * scale.y, p.z * scale.z)
        ref shape = pages.value().unsafe_bitcast[LevelShape]()[]
        shape.next = pages.value().unsafe_bitcast[LevelShape]()
        shape.scale = scale
        shape.kind = kind
        shape.mesh = PhysicsMesh.empty()
        if kind == SHAPE_HULL:
            shape.built = physics_hull_build(shape.hull, cloud.as_imm(), point_count) == HULL_OK
        else:
            shape.built = physics_mesh_build(
                shape.mesh, alloc_fn, free_fn, cloud.as_imm(), point_count, indices, triangle_count
            ) == MESH_OK
    free_fn(scaled.value(), UInt64(point_count * size_of[Vec3f]()))
    return pages.value().unsafe_bitcast[LevelShape]() if pages else None


def _reserve(mut bank: LevelColliderBank, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Makes room for one more geometry."""
    if bank.count < bank.capacity:
        return True
    var room = max(2 * Int(bank.capacity), FIRST_GEOMETRIES)
    var pages = alloc_fn(UInt64(room * size_of[LevelGeometry]()), 64)
    if not pages:
        return False
    var table = pages.value().unsafe_bitcast[LevelGeometry]()
    if bank.table:
        for i in range(Int(bank.count)):
            table[unsafe_offset=i] = bank.table.value()[unsafe_offset=i]
        free_fn(bank.table.value().unsafe_bitcast[NoneType](), UInt64(Int(bank.capacity) * size_of[LevelGeometry]()))
    bank.table = table
    bank.capacity = UInt32(room)
    return True


def _register(
    mut ecs: World, kind: UInt32, scale: Vec3f, points: Pointer[Vec3f, ImmAnyOrigin], point_count: Int,
    indices: Pointer[UInt32, ImmAnyOrigin], triangle_count: Int,
) -> UInt32:
    """Copies a geometry that physics accepts at `scale`. Returns its id, or 0."""
    guard ecs.raw().alloc_fn_addr != 0 and ecs.raw().free_fn_addr != 0 else:
        return 0
    var alloc_fn = _alloc_of(ecs)
    var free_fn = _free_of(ecs)
    var found = _ensure_bank(ecs)
    if not found or not _reserve(found.value()[], alloc_fn, free_fn):
        return 0
    var built = _build_shape(kind, scale, points, point_count, indices, triangle_count, alloc_fn, free_fn)
    if not built:
        return 0
    # All the points of a hull too: from its corners, rounded and in another order, the next scale would get other bits.
    var bytes = UInt64(point_count * size_of[Vec3f]() + 3 * triangle_count * size_of[UInt32]())
    var pages = alloc_fn(bytes, 64) if built.value()[].built else None
    if not pages:
        _free_shape(built.value(), free_fn)
        return 0
    var kept = LevelGeometry(
        pages.value().unsafe_bitcast[Vec3f](), bytes, UInt32(point_count), UInt32(triangle_count), None, built, 0,
    )
    for i in range(point_count):
        kept.points[unsafe_offset=i] = points[unsafe_offset=i]
    for i in range(3 * triangle_count):
        kept.indices()[unsafe_offset=i] = indices[unsafe_offset=i]
    ref bank = found.value()[]
    var place = 0
    while place < Int(bank.count) and bank.table.value()[unsafe_offset=place].bytes != 0: place += 1
    ref slot = bank.table.value()[unsafe_offset=place]
    if place == Int(bank.count):
        bank.count += 1
    elif slot.shapes:  # Bodies still have the shapes of the geometry that was here.
        built.value()[].next = slot.shapes.value()[].next
        slot.shapes.value()[].next = built.value()
    slot = kept
    return UInt32(place + 1)


def sim_register_level_hull(
    mut ecs: World, cloud: Pointer[Vec3f, ImmAnyOrigin], count: Int, scale: Vec3f = Vec3f(1.0, 1.0, 1.0)
) -> UInt32:
    """Registers the convex hull of a cloud of points and returns its 1-based id, or 0 if the cloud has no volume.

    `scale` is that of the first entity to bind it. An entity of another scale gets a hull of its own size.
    """
    return _register(ecs, SHAPE_HULL, scale, cloud, count, cloud.unsafe_bitcast[UInt32](), 0)


def sim_register_level_mesh(
    mut ecs: World, vertices: Pointer[Vec3f, ImmAnyOrigin], vertex_count: Int,
    indices: Pointer[UInt32, ImmAnyOrigin], triangle_count: Int, scale: Vec3f = Vec3f(1.0, 1.0, 1.0),
) -> UInt32:
    """Registers a triangle mesh and returns its 1-based id, or 0 if none of its triangles has an area.

    `scale` is as in `sim_register_level_hull`. A dynamic body takes the convex hull of the mesh.
    """
    return _register(ecs, SHAPE_MESH, scale, vertices, vertex_count, indices, triangle_count)


def sim_level_shape(
    mut ecs: World, shape_id: UInt32, kind: UInt32, scale: Vec3f
) -> Optional[Pointer[LevelShape, MutUntrackedOrigin]]:
    """The hull or the triangle mesh of a registered geometry at a scale, built for the first body that asks for it."""
    var found = _bank_of(ecs)
    if (
        not found
        or shape_id == 0
        or shape_id > found.value()[].count
        or not isfinite(scale.x + scale.y + scale.z)
        or scale.x <= 0.0
        or scale.y <= 0.0
        or scale.z <= 0.0
    ):
        return None
    ref geometry = found.value()[].table.value()[unsafe_offset=Int(shape_id - 1)]
    if geometry.bytes == 0 or (kind == SHAPE_MESH and geometry.triangle_count == 0):
        return None
    var shape = geometry.shapes
    while shape and not shape.value()[].fits(kind, scale):
        var next = shape.value()[].next
        shape = Optional(next) if next != geometry.shapes.value() else None
    if not shape:
        shape = _build_shape(
            kind, scale, geometry.points.as_imm(), Int(geometry.point_count), geometry.indices().as_imm(),
            Int(geometry.triangle_count), _alloc_of(ecs), _free_of(ecs),
        )
        if not shape:
            return None
        if geometry.shapes:
            shape.value()[].next = geometry.shapes.value()[].next
            geometry.shapes.value()[].next = shape.value()
    geometry.shapes = shape
    return shape if shape.value()[].built else None


def body_level_address(physics: PhysicsWorld, b: Int) -> UInt64:
    """Address of the hull or the triangle mesh of a body, or 0 if it has another shape."""
    var kind = physics.u32_col(physics.off_shape)[unsafe_offset=b]
    return physics.u64_col(physics.off_hull)[unsafe_offset=b] if kind == SHAPE_HULL or kind == SHAPE_MESH else UInt64(0)


def sim_level_scale(ecs: World, address: UInt64) -> Vec3f:
    """The scale of the shape at an address as `body_level_address` returns it, or zero if this world did not build it."""
    var found = scene_resource[LevelColliderBank](ecs, RESOURCE_LEVEL_COLLIDERS_HASH)
    for i in range(Int(found.value()[].count) if found else 0):
        var first = found.value()[].table.value()[unsafe_offset=i].shapes
        var shape = first
        while shape:
            if shape.value()[].address() == address: return shape.value()[].scale
            var next = shape.value()[].next
            shape = Optional(next) if next != first.value() else None
    return Vec3f(0.0, 0.0, 0.0)


def _in_use(physics: PhysicsWorld, address: UInt64) -> Bool:
    """Whether a body has the shape at an address."""
    for b in range(physics.high_water):
        var alive = (physics.u32_col(physics.off_flags)[unsafe_offset=b] & BODY_FLAG_ALIVE) != 0
        if alive and body_level_address(physics, b) == address:
            return True
    return False


def sim_drop_level_shape(mut ecs: World, physics: PhysicsWorld, address: UInt64):
    """Frees a shape that no body has any more, because its entity changed its scale or its voxels."""
    if _in_use(physics, address):
        return
    var free_fn = _free_of(ecs)
    ref bank = _bank_of(ecs).value()[]
    for i in range(Int(bank.count)):
        ref geometry = bank.table.value()[unsafe_offset=i]
        var before = geometry.shapes
        while before:
            var shape = before.value()[].next
            if shape[].address() == address:
                before.value()[].next = shape[].next
                geometry.shapes = before if before.value() != shape else None
                _free_shape(shape, free_fn)
                return
            before = Optional(shape) if shape != geometry.shapes.value() else None


def sim_set_level_collider(
    mut ecs: World,
    entity: UInt64,
    shape: UInt32,
    shape_id: UInt32,
    friction: Float32 = 0.7,
    restitution: Float32 = 0.2,
    mass: Float32 = 1.0,
    flags: UInt32 = 0,
) -> Bool:
    """Gives an entity the registered hull or mesh `shape_id`, at its scale and the size of the `Collider` it has."""
    ref raw = ecs.raw_mut()
    if raw.alloc_fn_addr == 0 or raw.free_fn_addr == 0 or shape_id == 0:
        return False
    var alloc_fn = _alloc_of(ecs)
    var free_fn = _free_of(ecs)
    var col_cid = ecs_find_component_by_hash(raw, schema_hash_of[Collider]())
    if col_cid < 0:
        col_cid = ecs_register_typed[Collider](raw, alloc_fn, free_fn)
    var ref_cid = ecs_find_component_by_hash(raw, schema_hash_of[LevelColliderRef]())
    if ref_cid < 0:
        ref_cid = ecs_register_typed[LevelColliderRef](raw, alloc_fn, free_fn)
    if col_cid < 0 or ref_cid < 0:
        return False
    var own = ecs_get_planar_fast[Collider](raw, entity, col_cid).or_else(Collider.of_mesh())
    var ok_col = ecs_set_typed(
        raw, alloc_fn, free_fn, entity, col_cid,
        Collider(shape, own.size_x, own.size_y, own.size_z, friction, restitution, mass),
    )
    var ok_ref = ecs_set_typed(raw, alloc_fn, free_fn, entity, ref_cid, LevelColliderRef(shape_id, flags))
    return ok_col and ok_ref


def sim_bind_mesh_host(mut ecs: World, host: HostRenderTable):
    """Lets bodies take the shape of the imported meshes of `host`."""
    var bank = _ensure_bank(ecs)
    if bank:
        bank.value()[].host = host


def _geometry_of(mut ecs: World, mesh: GlbMesh, kind: UInt32, scale: Vec3f) -> UInt32:
    """The id of the geometry of an imported mesh. The entities that show it share one."""
    ref bank = _bank_of(ecs).value()[]
    for i in range(Int(bank.count)):
        ref known = bank.table.value()[unsafe_offset=i]
        if known.source and known.source.value() == mesh.positions and (known.triangle_count == 0) == (kind == SHAPE_HULL):
            return UInt32(i + 1)
    var points = mesh.positions.unsafe_bitcast[Vec3f]()
    var made: UInt32
    if kind == SHAPE_HULL:
        made = sim_register_level_hull(ecs, points, Int(mesh.vertex_count), scale)
    else:
        made = sim_register_level_mesh(ecs, points, Int(mesh.vertex_count), mesh.indices, Int(mesh.index_count) // 3, scale)
    if made != 0:
        _bank_of(ecs).value()[].table.value()[unsafe_offset=Int(made - 1)].source = mesh.positions
    return made


def sim_take_mesh_collider(mut ecs: World, desc: BodyDesc) -> Bool:
    """Gives the entity of `desc` the triangles of the imported mesh it shows as a collider, or their convex hull if it
    moves or its `Collider` asks for one. Not if that is a simple shape, or if the project bound another geometry."""
    var entity = desc.user_entity_id
    var ref_cid = ecs_find_component_by_hash(ecs.raw(), schema_hash_of[LevelColliderRef]())
    var bound = ecs_get_planar_fast[LevelColliderRef](ecs.raw(), entity, ref_cid)
    var col_cid = ecs_find_component_by_hash(ecs.raw(), schema_hash_of[Collider]())
    var look = ecs_get_planar_fast[Collider](ecs.raw(), entity, col_cid).or_else(
        Collider(COLLIDER_MESH, 1, 1, 1, desc.friction, desc.restitution, 1)
    )
    var scale = desc.half_extents * 2.0
    var rec = ecs.raw().entities()[unsafe_offset=Int(entity_index(entity))]
    var bank = _bank_of(ecs)
    if (
        not bank or not bank.value()[].host
        or (bound and bound.value().shape_id != 0 and (bound.value().flags & LEVEL_REF_FROM_MESH) == 0)
        or look.shape == COLLIDER_BOX or look.shape == COLLIDER_SPHERE or look.shape == COLLIDER_CAPSULE
        or not (min(scale.x, min(scale.y, scale.z)) > 0.0)
        or not slab_has_col(slab_header(rec.slab_ptr)[], COL_PACKED_META)
    ):
        return False
    var slot = unpack_mesh_asset_id(slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)])
    var file = bank.value()[].host.value().glb_of(slot)
    var found = file.value().mesh_of(slot) if file else None
    if not found:
        return False
    var mesh = found.value()
    var hull = desc.motion_type == BODY_DYNAMIC or look.shape == COLLIDER_HULL
    var id = _geometry_of(ecs, mesh, SHAPE_HULL if hull else SHAPE_MESH, scale)
    if id != 0:  # One that stops moving takes its triangles, unless a hull was asked for.
        return sim_set_level_collider(
            ecs, entity, COLLIDER_HULL if look.shape == COLLIDER_HULL else COLLIDER_TRIMESH, id,
            look.friction, look.restitution, look.mass, LEVEL_REF_FROM_MESH,
        )
    # A flat mesh has no hull. The host centers its meshes, so the box around this one is centered too.
    var reach = Vec3f(0.0, 0.0, 0.0)
    for i in range(Int(mesh.vertex_count)):
        var p = mesh.positions.unsafe_bitcast[Vec3f]()[unsafe_offset=i]
        reach = Vec3f(max(reach.x, abs(p.x)), max(reach.y, abs(p.y)), max(reach.z, abs(p.z)))
    look.shape = COLLIDER_BOX
    look.size_x *= max(2 * reach.x, THIN / scale.x)
    look.size_y *= max(2 * reach.y, THIN / scale.y)
    look.size_z *= max(2 * reach.z, THIN / scale.z)
    return ecs_set_typed(ecs.raw_mut(), _alloc_of(ecs), _free_of(ecs), entity, col_cid, look)


def _retire(mut geometry: LevelGeometry, free_fn: FreePagesFn):
    """Frees the points of a geometry. Its shapes wait for their last body to go."""
    free_fn(geometry.points.unsafe_bitcast[NoneType](), geometry.bytes)
    geometry.bytes = 0; geometry.source = None; geometry.owner = 0
    var shape = geometry.shapes
    while shape:  # No entity has the scale 0, so no body takes these shapes again.
        shape.value()[].scale = Vec3f(0.0, 0.0, 0.0)
        var next = shape.value()[].next
        shape = Optional(next) if next != geometry.shapes.value() else None


def _free_idle_shapes(mut geometry: LevelGeometry, physics: PhysicsWorld, free_fn: FreePagesFn):
    """Frees the shapes of a retired geometry that no body has. No later step would find them."""
    var first = geometry.shapes
    var at = first
    geometry.shapes = None
    while at:
        var shape = at.value()
        var next = shape[].next
        at = Optional(next) if next != first.value() else None
        if not _in_use(physics, shape[].address()):
            _free_shape(shape, free_fn)
            continue
        shape[].next = shape
        if geometry.shapes:
            shape[].next = geometry.shapes.value()[].next
            geometry.shapes.value()[].next = shape
        geometry.shapes = shape


def sim_own_geometry(mut ecs: World, entity: UInt64, id: UInt32):
    """Makes the geometry `id` the only one that `entity` owns, or leaves it none if `id` is 0. Those of dead owners go too."""
    var found = _bank_of(ecs)
    if not found or not found.value()[].table: return
    var table = found.value()[].table.value(); var count = Int(found.value()[].count)
    var free_fn = _free_of(ecs)
    var physics = sim_physics(ecs)
    for i in range(count):
        ref geometry = table[unsafe_offset=i]
        if i + 1 == Int(id):
            geometry.owner = entity
        elif geometry.owner != 0 and (geometry.owner == entity or not ecs.is_alive(Entity.from_raw(geometry.owner))):
            _retire(geometry, free_fn)
            if physics: _free_idle_shapes(geometry, physics.value()[], free_fn)


def sim_drop_geometry(mut ecs: World, id: UInt32):
    """Frees the geometry `id`, which no entity has bound."""
    ref geometry = _bank_of(ecs).value()[].table.value()[unsafe_offset=Int(id - 1)]
    var free_fn = _free_of(ecs)
    var physics = sim_physics(ecs)
    _retire(geometry, free_fn)
    if physics: _free_idle_shapes(geometry, physics.value()[], free_fn)


def sim_drop_mesh_geometries(mut ecs: World, file: GlbImport):
    """Forgets the geometries that the meshes of a file gave, before the host frees those. The next tick builds the bodies
    of their entities again, and frees each shape with its last body."""
    var bank = _bank_of(ecs)
    if not bank or not bank.value()[].table: return
    var table = bank.value()[].table.value(); var count = Int(bank.value()[].count)
    var alloc_fn = _alloc_of(ecs); var free_fn = _free_of(ecs)
    for i in range(count):
        ref geometry = table[unsafe_offset=i]
        for k in range(Int(file.mesh_count)):
            var mesh = file.mesh_of(file.first_mesh_id + UInt32(k)).value()
            if geometry.source and geometry.source.value() == mesh.positions: _retire(geometry, free_fn)
    var cid = ecs_find_component_by_hash(ecs.raw(), schema_hash_of[LevelColliderRef]())
    for idx in range(1, Int(ecs.raw().next_entity_index)):
        var entity = make_entity_id(UInt32(idx), ecs.raw().generation_of(idx))
        var bound = ecs_get_planar_fast[LevelColliderRef](ecs.raw(), entity, cid).or_else(LevelColliderRef(0, 0))
        var id = Int(bound.shape_id) if (bound.flags & LEVEL_REF_FROM_MESH) != 0 else 0
        if id != 0 and id <= count and table[unsafe_offset=id - 1].bytes == 0:
            _ = ecs_set_typed(ecs.raw_mut(), alloc_fn, free_fn, entity, cid, LevelColliderRef(0, LEVEL_REF_FROM_MESH))


def sim_level_colliders_destroy(mut ecs: World, free_fn: FreePagesFn):
    """Frees every registered geometry and its shapes."""
    var found = _bank_of(ecs)
    if not found:
        return
    ref bank = found.value()[]
    for i in range(Int(bank.count)):
        var geometry = bank.table.value()[unsafe_offset=i]
        while geometry.shapes:
            var last = geometry.shapes.value()
            var shape = last[].next
            last[].next = shape[].next
            if shape == last:
                geometry.shapes = None
            _free_shape(shape, free_fn)
        if geometry.bytes != 0:
            free_fn(geometry.points.unsafe_bitcast[NoneType](), geometry.bytes)
    if bank.table:
        free_fn(bank.table.value().unsafe_bitcast[NoneType](), UInt64(Int(bank.capacity) * size_of[LevelGeometry]()))
    bank = LevelColliderBank.empty()
