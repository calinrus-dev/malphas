"""Stable-address convex hull and static triangle mesh storage for level colliders."""

from std.memory import OpaquePointer, Pointer
from std.sys import size_of
from abi.host import AllocPagesFn, FreePagesFn
from ecs import World
from ecs.planar_meta import schema_hash_of
from ecs.world import EcsWorld, ecs_register_resource, ecs_register_typed, ecs_set_typed
from ecs.world_storage import ecs_find_component_by_hash
from math.vec import Vec3f
from physics import (
    PhysicsHull, PhysicsMesh, physics_hull_build, physics_mesh_build, physics_mesh_destroy,
)
from physics.hull import HULL_OK
from physics.mesh import MESH_OK
from scene.gpu_slots import scene_resource
from scene.scene_components import Collider, LevelColliderRef

comptime MAX_LEVEL_HULLS: Int = 32
comptime MAX_LEVEL_MESHES: Int = 32
comptime RESOURCE_LEVEL_COLLIDERS_HASH: UInt64 = 0x4D4C50484C434F4C  # "MLPHLCOL"


@fieldwise_init
struct LevelColliderBank(Copyable, Movable):
    """Fixed-capacity stable-address bank of level PhysicsHull and PhysicsMesh assets."""

    var hulls: Optional[OpaquePointer[MutUntrackedOrigin]]
    var hulls_bytes: UInt64
    var hull_count: UInt32
    var meshes: Optional[OpaquePointer[MutUntrackedOrigin]]
    var meshes_bytes: UInt64
    var mesh_count: UInt32

    @staticmethod
    def empty() -> Self:
        return Self(None, 0, 0, None, 0, 0)


def _ensure_bank(mut ecs: EcsWorld) -> Optional[Pointer[LevelColliderBank, origin_of(ecs)]]:
    var existing = scene_resource[LevelColliderBank](ecs, RESOURCE_LEVEL_COLLIDERS_HASH)
    if existing:
        return existing
    var rid = ecs_register_resource(ecs, RESOURCE_LEVEL_COLLIDERS_HASH, size_of[LevelColliderBank](), 8)
    if rid < 0:
        return None
    var ptr = scene_resource[LevelColliderBank](ecs, RESOURCE_LEVEL_COLLIDERS_HASH)
    if ptr:
        ptr.value()[] = LevelColliderBank.empty()
    return ptr


def _alloc_of(ecs: EcsWorld) -> AllocPagesFn:
    var addr = ecs.alloc_fn_addr
    return Pointer(to=addr).unsafe_bitcast[AllocPagesFn]()[]


def _free_of(ecs: EcsWorld) -> FreePagesFn:
    var addr = ecs.free_fn_addr
    return Pointer(to=addr).unsafe_bitcast[FreePagesFn]()[]


def sim_register_level_hull(
    mut ecs: EcsWorld, cloud: Pointer[Vec3f, ImmAnyOrigin], count: Int
) -> UInt32:
    """Builds a PhysicsHull in stable memory and returns its 1-based shape id, or 0 on error."""
    if ecs.alloc_fn_addr == 0 or count < 4:
        return 0
    var bank_opt = _ensure_bank(ecs)
    if not bank_opt:
        return 0
    ref bank = bank_opt.value()[]
    if Int(bank.hull_count) >= MAX_LEVEL_HULLS:
        return 0
    if not bank.hulls:
        var bytes = UInt64(MAX_LEVEL_HULLS * size_of[PhysicsHull]())
        var mem = _alloc_of(ecs)(bytes, 64)
        if not mem:
            return 0
        bank.hulls = mem
        bank.hulls_bytes = bytes
    var slot = Int(bank.hull_count)
    var dst = bank.hulls.value().unsafe_bitcast[PhysicsHull]().unsafe_offset(slot)
    if physics_hull_build(dst[], cloud, count) != HULL_OK:
        return 0
    bank.hull_count += 1
    return bank.hull_count


def sim_register_level_hull(
    mut world: World, cloud: Pointer[Vec3f, ImmAnyOrigin], count: Int
) -> UInt32:
    return sim_register_level_hull(world.raw_mut(), cloud, count)


def sim_register_level_mesh(
    mut ecs: EcsWorld,
    vertices: Pointer[Vec3f, ImmAnyOrigin],
    vertex_count: Int,
    indices: Pointer[UInt32, ImmAnyOrigin],
    triangle_count: Int,
) -> UInt32:
    """Builds a static PhysicsMesh in stable memory and returns its 1-based shape id, or 0 on error."""
    if ecs.alloc_fn_addr == 0 or ecs.free_fn_addr == 0 or vertex_count < 3 or triangle_count < 1:
        return 0
    var bank_opt = _ensure_bank(ecs)
    if not bank_opt:
        return 0
    ref bank = bank_opt.value()[]
    if Int(bank.mesh_count) >= MAX_LEVEL_MESHES:
        return 0
    if not bank.meshes:
        var bytes = UInt64(MAX_LEVEL_MESHES * size_of[PhysicsMesh]())
        var mem = _alloc_of(ecs)(bytes, 64)
        if not mem:
            return 0
        bank.meshes = mem
        bank.meshes_bytes = bytes
    var slot = Int(bank.mesh_count)
    var dst = bank.meshes.value().unsafe_bitcast[PhysicsMesh]().unsafe_offset(slot)
    if physics_mesh_build(dst[], _alloc_of(ecs), _free_of(ecs), vertices, vertex_count, indices, triangle_count) != MESH_OK:
        return 0
    bank.mesh_count += 1
    return bank.mesh_count


def sim_register_level_mesh(
    mut world: World,
    vertices: Pointer[Vec3f, ImmAnyOrigin],
    vertex_count: Int,
    indices: Pointer[UInt32, ImmAnyOrigin],
    triangle_count: Int,
) -> UInt32:
    return sim_register_level_mesh(world.raw_mut(), vertices, vertex_count, indices, triangle_count)


def sim_level_hull_ptr(
    ecs: EcsWorld, shape_id: UInt32
) -> Optional[Pointer[PhysicsHull, ImmUntrackedOrigin]]:
    """Returns the stable address of registered hull `shape_id` (1-based), or None."""
    if shape_id == 0:
        return None
    var bank_opt = scene_resource[LevelColliderBank](ecs, RESOURCE_LEVEL_COLLIDERS_HASH)
    if not bank_opt:
        return None
    ref bank = bank_opt.value()[]
    if not bank.hulls or shape_id > bank.hull_count:
        return None
    return bank.hulls.value().unsafe_bitcast[PhysicsHull]().unsafe_offset(Int(shape_id - 1)).as_imm()


def sim_level_mesh_ptr(
    ecs: EcsWorld, shape_id: UInt32
) -> Optional[Pointer[PhysicsMesh, ImmUntrackedOrigin]]:
    """Returns the stable address of registered static mesh `shape_id` (1-based), or None."""
    if shape_id == 0:
        return None
    var bank_opt = scene_resource[LevelColliderBank](ecs, RESOURCE_LEVEL_COLLIDERS_HASH)
    if not bank_opt:
        return None
    ref bank = bank_opt.value()[]
    if not bank.meshes or shape_id > bank.mesh_count:
        return None
    return bank.meshes.value().unsafe_bitcast[PhysicsMesh]().unsafe_offset(Int(shape_id - 1)).as_imm()


def sim_set_level_collider(
    mut ecs: EcsWorld,
    entity: UInt64,
    shape: UInt32,
    shape_id: UInt32,
    friction: Float32 = 0.7,
    restitution: Float32 = 0.2,
    mass: Float32 = 1.0,
) -> Bool:
    """Attaches a Collider and LevelColliderRef selecting registered hull/mesh `shape_id`."""
    if ecs.alloc_fn_addr == 0 or ecs.free_fn_addr == 0 or shape_id == 0:
        return False
    var alloc_fn = _alloc_of(ecs)
    var free_fn = _free_of(ecs)
    var col_cid = ecs_find_component_by_hash(ecs, schema_hash_of[Collider]())
    if col_cid < 0:
        col_cid = ecs_register_typed[Collider](ecs, alloc_fn, free_fn)
    var ref_cid = ecs_find_component_by_hash(ecs, schema_hash_of[LevelColliderRef]())
    if ref_cid < 0:
        ref_cid = ecs_register_typed[LevelColliderRef](ecs, alloc_fn, free_fn)
    if col_cid < 0 or ref_cid < 0:
        return False
    var ok_col = ecs_set_typed(ecs, alloc_fn, free_fn, entity, col_cid, Collider(shape, 1, 1, 1, friction, restitution, mass))
    var ok_ref = ecs_set_typed(ecs, alloc_fn, free_fn, entity, ref_cid, LevelColliderRef(shape_id, 0))
    return ok_col and ok_ref


def sim_set_level_collider(
    mut world: World,
    entity: UInt64,
    shape: UInt32,
    shape_id: UInt32,
    friction: Float32 = 0.7,
    restitution: Float32 = 0.2,
    mass: Float32 = 1.0,
) -> Bool:
    return sim_set_level_collider(world.raw_mut(), entity, shape, shape_id, friction, restitution, mass)


def sim_level_colliders_destroy(mut ecs: EcsWorld, free_fn: FreePagesFn):
    """Frees every registered PhysicsMesh and the stable hull/mesh storage blocks."""
    var bank_opt = scene_resource[LevelColliderBank](ecs, RESOURCE_LEVEL_COLLIDERS_HASH)
    if not bank_opt:
        return
    ref bank = bank_opt.value()[]
    if bank.meshes:
        var meshes = bank.meshes.value().unsafe_bitcast[PhysicsMesh]()
        for i in range(Int(bank.mesh_count)):
            physics_mesh_destroy(meshes[unsafe_offset=i], free_fn)
        free_fn(bank.meshes.value(), bank.meshes_bytes)
    if bank.hulls:
        free_fn(bank.hulls.value(), bank.hulls_bytes)
    bank = LevelColliderBank.empty()
