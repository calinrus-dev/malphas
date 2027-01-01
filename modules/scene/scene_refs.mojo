"""Stable references to authored meshes and mesh files, and generation-safe system role bindings."""

from std.sys import size_of
from std.utils import StaticTuple
from ecs import World
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.planar_meta import PersistedComponent, PlanarSchema, UiReadOnlyTag
from ecs.planar_typed import ecs_get_planar_fast, ecs_get_typed, ecs_register_typed, ecs_set_typed
from ecs.registry import MAX_COMPONENTS, STORAGE_TABLE_PLANAR_SOA
from ecs.slab import COMP_DISABLED, COMP_PREFAB, COMP_RENDER, slab_header
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_mutate import ecs_is_alive
from ecs.world_storage import ecs_find_component_by_hash
from scene.scene_state import scene_root

comptime ROLE_SPIN: UInt64 = 0x9E3779B97F4A7C15
comptime ROLE_MOVE: UInt64 = 0xD1B54A32D192ED03
comptime MAX_SCENE_ROLE_SLOTS: Int = 8
comptime MESH_ASSET_PATH_BYTES: Int = 64


@__annotation(UiReadOnlyTag(1))
@fieldwise_init
struct AuthoredMeshRef(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """Semantic authored mesh kind (1=Cube..6=Plane) independent of catalog slot ordering."""
    comptime COMPONENT_NAME: StaticString = "malphas.AuthoredMeshRef"

    var kind: UInt32
    var pad0: UInt32

    @staticmethod
    @always_inline
    def of(kind: UInt32) -> Self:
        return Self(kind, 0)


@__annotation(UiReadOnlyTag(1))
@fieldwise_init
struct MeshAssetRef(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """The object of a .glb that an entity shows. Loading the scene finds its mesh and material again, which have other
    slots in each session."""
    comptime COMPONENT_NAME: StaticString = "malphas.MeshAssetRef"

    var path: StaticTuple[UInt8, MESH_ASSET_PATH_BYTES]
    """From the folder of the scene, padded with zeros. Empty for a file that no project holds."""
    var object: UInt32
    """Index among the objects of the file. Loading the scene updates it when `node` has another place."""
    var material: UInt32
    """The material slot that the file gave. Another one in COL_PACKED_META is a later choice of the user. When a
    load does not find the object, it sets this to 0 if the user chose a slot, which can be 1, and to 1 if COL_PACKED_META
    just has the default slot 1."""
    var node: UInt64
    """Key of the object from `glb_object_keys`. Zero if its node has no name or an older scene stored it."""

    @staticmethod
    def empty() -> Self:
        return Self(StaticTuple[UInt8, MESH_ASSET_PATH_BYTES](fill=0), 0, 0, 0)

    def file(ref self) -> Span[UInt8, origin_of(self)]:
        """The path without its padding."""
        var bytes = Span(unsafe_ptr=Pointer(to=self.path).unsafe_bitcast[UInt8](), length=MESH_ASSET_PATH_BYTES)
        var length = 0
        while length < len(bytes) and bytes[length] != 0:
            length += 1
        return bytes[:length]


@__annotation(UiReadOnlyTag(1))
@fieldwise_init
struct SceneRoleBindings(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """8-slot generation-safe role->entity table attached to the scene root (128B Planar SoA)."""
    comptime COMPONENT_NAME: StaticString = "malphas.SceneRoleBindings"

    var r0: UInt64
    var t0: UInt64
    var r1: UInt64
    var t1: UInt64
    var r2: UInt64
    var t2: UInt64
    var r3: UInt64
    var t3: UInt64
    var r4: UInt64
    var t4: UInt64
    var r5: UInt64
    var t5: UInt64
    var r6: UInt64
    var t6: UInt64
    var r7: UInt64
    var t7: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

    def get_role(self, slot: Int) -> UInt64:
        if slot == 0: return self.r0
        if slot == 1: return self.r1
        if slot == 2: return self.r2
        if slot == 3: return self.r3
        if slot == 4: return self.r4
        if slot == 5: return self.r5
        if slot == 6: return self.r6
        return self.r7

    def get_target(self, slot: Int) -> UInt64:
        if slot == 0: return self.t0
        if slot == 1: return self.t1
        if slot == 2: return self.t2
        if slot == 3: return self.t3
        if slot == 4: return self.t4
        if slot == 5: return self.t5
        if slot == 6: return self.t6
        return self.t7

    def set_slot(mut self, slot: Int, role: UInt64, target: UInt64):
        if slot == 0: self.r0 = role; self.t0 = target
        elif slot == 1: self.r1 = role; self.t1 = target
        elif slot == 2: self.r2 = role; self.t2 = target
        elif slot == 3: self.r3 = role; self.t3 = target
        elif slot == 4: self.r4 = role; self.t4 = target
        elif slot == 5: self.r5 = role; self.t5 = target
        elif slot == 6: self.r6 = role; self.t6 = target
        elif slot == 7: self.r7 = role; self.t7 = target

    def find_slot(self, role: UInt64) -> Int:
        guard role != 0 else:
            return -1
        for i in range(MAX_SCENE_ROLE_SLOTS):
            if self.get_role(i) == role:
                return i
        return -1

    def bind(mut self, role: UInt64, target: UInt64) -> Bool:
        guard role != 0 else:
            return False
        var existing = self.find_slot(role)
        if existing >= 0:
            self.set_slot(existing, role, target)
            return True
        for i in range(MAX_SCENE_ROLE_SLOTS):
            if self.get_role(i) == 0:
                self.set_slot(i, role, target)
                return True
        return False

    def unbind(mut self, role: UInt64) -> Bool:
        var slot = self.find_slot(role)
        guard slot >= 0 else:
            return False
        self.set_slot(slot, 0, 0)
        return True


def ecs_role_hash_bytes(ptr: Pointer[UInt8, ImmAnyOrigin], length: Int) -> UInt64:
    """Deterministic FNV-1a 64-bit hash for role names ('spin' -> ROLE_SPIN, 'move' -> ROLE_MOVE)."""
    if length == 4 and ptr[] == 115 and ptr[unsafe_offset=1] == 112 and ptr[unsafe_offset=2] == 105 and ptr[unsafe_offset=3] == 110:
        return ROLE_SPIN
    if length == 4 and ptr[] == 109 and ptr[unsafe_offset=1] == 111 and ptr[unsafe_offset=2] == 118 and ptr[unsafe_offset=3] == 101:
        return ROLE_MOVE
    var h: UInt64 = 14695981039346656037
    for i in range(length):
        h ^= UInt64(ptr[unsafe_offset=i])
        h *= 1099511628211
    return h if h != 0 else UInt64(1)


def _typed_component[T: Copyable & Deinitable](world: World, eid: UInt64, mut out_val: T) -> Bool:
    """Reads the component of `eid` whose schema is `T`. Typed components take ids from 64 up."""
    ref raw = world.raw()
    var descs = raw.comp_descs()
    for cid in range(64, min(Int(raw.comp_count), MAX_COMPONENTS)):
        ref desc = descs[unsafe_offset=cid]
        if desc.name_hash != PlanarSchema[T].SCHEMA_HASH:
            continue
        if desc.storage_kind != STORAGE_TABLE_PLANAR_SOA or Int(desc.size_bytes) != size_of[T]():
            return ecs_get_typed[T](raw, eid, cid, out_val)
        var found = ecs_get_planar_fast[T](raw, eid, cid)
        if not found:
            return False
        out_val = found.value().copy()
        return True
    return False


def ecs_ensure_authored_mesh_cid(mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Int:
    var cid = ecs_find_component_by_hash(world.raw(), PlanarSchema[AuthoredMeshRef].SCHEMA_HASH)
    if cid >= 0:
        return cid
    return ecs_register_typed[AuthoredMeshRef](world.raw_mut(), alloc_fn, free_fn)


def ecs_ensure_role_bindings_cid(mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Int:
    var cid = ecs_find_component_by_hash(world.raw(), PlanarSchema[SceneRoleBindings].SCHEMA_HASH)
    if cid >= 0:
        return cid
    return ecs_register_typed[SceneRoleBindings](world.raw_mut(), alloc_fn, free_fn)


def ecs_set_authored_mesh(
    mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, eid: UInt64, kind: UInt32
) -> Bool:
    guard ecs_is_alive(world.raw(), eid) and kind > 0 else:
        return False
    var cid = ecs_ensure_authored_mesh_cid(world, alloc_fn, free_fn)
    guard cid >= 0 else:
        return False
    return ecs_set_typed[AuthoredMeshRef](world.raw_mut(), alloc_fn, free_fn, eid, cid, AuthoredMeshRef.of(kind))


def ecs_get_authored_mesh(world: World, eid: UInt64) -> UInt32:
    var ref_val = AuthoredMeshRef.of(0)
    return ref_val.kind if _typed_component(world, eid, ref_val) else 0


def ecs_ensure_mesh_asset_cid(mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Int:
    var cid = ecs_find_component_by_hash(world.raw(), PlanarSchema[MeshAssetRef].SCHEMA_HASH)
    if cid >= 0:
        return cid
    return ecs_register_typed[MeshAssetRef](world.raw_mut(), alloc_fn, free_fn)


def ecs_get_mesh_asset(world: World, eid: UInt64) -> Optional[MeshAssetRef]:
    var asset = MeshAssetRef.empty()
    return asset if _typed_component(world, eid, asset) else None


def _scene_root(world: World) -> UInt64:
    var root = scene_root(world)
    ref raw = world.raw()
    if ecs_is_alive(raw, root):
        return root
    if raw.max_entities > 1 and raw.entities_ptr != 0:
        var rec = raw.entities()[unsafe_offset=1]
        if rec.is_alive():
            return make_entity_id(UInt32(1), raw.generation_of(1))
    return INVALID_ENTITY


def ecs_bind_role(
    mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, role: UInt64, target: UInt64
) -> Bool:
    """Explicitly binds a system role on the scene root to a live generation-tagged entity handle."""
    var root = _scene_root(world)
    guard role != 0 and root != INVALID_ENTITY and ecs_is_alive(world.raw(), target) else:
        return False
    var cid = ecs_ensure_role_bindings_cid(world, alloc_fn, free_fn)
    guard cid >= 0 else:
        return False
    var tbl = SceneRoleBindings.empty()
    _ = ecs_get_typed[SceneRoleBindings](world.raw(), root, cid, tbl)
    guard tbl.bind(role, target) else:
        return False
    return ecs_set_typed[SceneRoleBindings](world.raw_mut(), alloc_fn, free_fn, root, cid, tbl)


def ecs_unbind_role(mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, role: UInt64) -> Bool:
    """Frees the entry of a role, as if the scene had never bound it. False if it has none."""
    var tbl = ecs_role_bindings(world)
    guard tbl.unbind(role) else:
        return False
    var cid = ecs_ensure_role_bindings_cid(world, alloc_fn, free_fn)
    return ecs_set_typed[SceneRoleBindings](world.raw_mut(), alloc_fn, free_fn, _scene_root(world), cid, tbl)


def ecs_role_bindings(world: World) -> SceneRoleBindings:
    """Returns the role table of the scene root, empty if it has none."""
    var tbl = SceneRoleBindings.empty()
    _ = _typed_component(world, _scene_root(world), tbl)
    return tbl


def ecs_has_role_binding(world: World, role: UInt64) -> Bool:
    """Returns True if the scene root records an entry for `role` (even if its target was deleted)."""
    return ecs_role_bindings(world).find_slot(role) >= 0


def ecs_role_target(world: World, role: UInt64) -> UInt64:
    """The live entity that the scene binds to `role`, also a hidden one, or INVALID_ENTITY."""
    var tbl = ecs_role_bindings(world)
    var slot = tbl.find_slot(role)
    guard slot >= 0 else:
        return INVALID_ENTITY
    var target = tbl.get_target(slot)
    return target if ecs_is_alive(world.raw(), target) else INVALID_ENTITY


def ecs_resolve_role(world: World, role: UInt64) -> UInt64:
    """Resolves a scene role to its live generation-exact entity, or INVALID_ENTITY if absent/stale/not drawn."""
    var target = ecs_role_target(world, role)
    guard target != INVALID_ENTITY else:
        return INVALID_ENTITY
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(target))]
    guard rec.slab_ptr != 0 else:
        return INVALID_ENTITY
    var mask = slab_header(rec.slab_ptr)[].comp_mask
    if (mask & (COMP_DISABLED | COMP_PREFAB)) != 0 or (mask & COMP_RENDER) == 0:
        return INVALID_ENTITY
    return target


def verify_scene_ref_layouts():
    comptime assert size_of[AuthoredMeshRef]() == 8
    comptime assert size_of[MeshAssetRef]() == 80
    comptime assert size_of[SceneRoleBindings]() == 128
