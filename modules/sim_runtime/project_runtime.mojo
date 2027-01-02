"""Shared freestanding simulation & project lifecycle for Workbench Play and standalone Player."""

from std.math import atan2, isfinite
from std.sys import size_of
from abi.host import AllocPagesFn, FreePagesFn, GpuTelemetry, HostIoTable, HostRenderTable, RESOURCE_HOST_SWARM_HASH
from audio import (
    AUDIO_MAT_METAL, AUDIO_MAT_STONE, MalphasAudioWorld, audio_play_foley, audio_reset_playback, audio_trigger_modal_impact,
)
from ecs import Entity, World
from ecs.archetype import DEFAULT_MAX_ENTITIES, INVALID_ENTITY, entity_index, make_entity_id
from ecs.slab import (
    COL_LOCAL_X, COL_PACKED_META, COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z,
    COL_VEL_X, COL_VEL_Y, COL_VEL_Z, COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z, COL_YAW,
    COMP_DISABLED, COMP_PREFAB, COMP_RENDER, COMP_VELOCITY,
    slab_col_f32, slab_col_u32, slab_has_col, slab_header, unpack_material_id,
)
from ecs.planar_meta import schema_hash_of
from ecs.row_site import f32_column
from ecs.world_core import ecs_clear_callbacks
from ecs.world_memory import free_pages
from ecs.world_migrate import ecs_claim_names, ecs_copy_registrations, ecs_migrate_components
from ecs.world_mutate import ecs_mark_position_synced
from ecs.world_rotation import _parent_of
from ecs.world_storage import ecs_find_component_by_hash, ecs_restore_resources
from ecs.world import (
    LocalRotation, WorldBasis, ecs_basis_component, ecs_frame, ecs_get_planar_fast, ecs_get_planar_leaf_ptr,
    ecs_get_telemetry, ecs_has_component, ecs_is_alive, ecs_mark_all_sim_dirty, ecs_parent_frame, ecs_propagate_waves,
    ecs_register_resource, ecs_set_local_pos, ecs_set_rotation, ecs_turn_children, ecs_world_snapshot_load,
    ecs_world_snapshot_save,
)
from input import InputActionMap
from math.vec import Vec3f
from math.xform import Quat
from physics import (
    DispatchJobsFn, BODY_FLAG_ALIVE, BODY_FLAG_DIRTY_OUT, BODY_FLAG_DYNAMIC,
    BODY_DYNAMIC, BODY_STATIC, INVALID_BODY, SHAPE_BOX, SHAPE_CAPSULE, SHAPE_HULL, SHAPE_MESH, SHAPE_SPHERE, BodyDesc,
    PhysicsWorld, body_handle_make, physics_contact_began, physics_despawn_body, physics_set_angular_velocity,
    physics_set_orientation, physics_set_position, physics_spawn_body, physics_spawn_hull, physics_spawn_mesh,
    physics_step, physics_world_destroy, physics_world_init,
)
from physics.hull_bodies import body_hull
from physics.snapshot import physics_world_grow
from physics.world import body_handle_index, body_quat, load_vec3
from scene.acoustic_material import AcousticMaterial
from scene.scene_components import (
    COLLIDER_BOX, COLLIDER_CAPSULE, COLLIDER_HULL, COLLIDER_MESH, COLLIDER_NONE, COLLIDER_SPHERE, COLLIDER_TRIMESH,
    PRIM_CAPSULE, PRIM_SPHERE, Collider, CollisionLayers, LevelColliderRef, rhi_register_scene_components,
)
from scene.scene_refs import AuthoredMeshRef, MeshAssetRef
from scene.scene_runtime import scene_rebind_world_hooks, scene_world_init
from scene.scene_state import CAM_DIST_MAX, scene_state_get, scene_state_set
from sim_runtime.clip_resource import sim_bind_clip_resource
from sim_runtime.contact_resource import BodyContact, sim_clear_contacts, sim_layer_body, sim_push_contact
from sim_runtime.crossed_cue_resource import sim_bind_crossed_cues
from sim_runtime.cue_resource import sim_bind_cue_resource, sim_cues
from sim_runtime.joint_resource import sim_joints_destroy, sim_sync_joints
from sim_runtime.level_colliders import (
    LevelShape, body_level_address, sim_bind_mesh_host, sim_drop_level_shape, sim_level_colliders_destroy, sim_level_shape,
    sim_level_scale, sim_take_mesh_collider,
)
from sim_runtime.mesh_assets import sim_load_mesh_assets
from sim_runtime.motion_resource import sim_bind_motion_resource, sim_drain_motions, sim_motions
from sim_runtime.project_layout import project_layout_hash
from sim_runtime.project_manifest import ProjectIo
from sim_runtime.scene_ids import LogText, match_scene_components, migrate_scene, scene_note, sim_unbind_project_components
from sim_runtime.swarm_resource import SwarmLink, _swarm_link, sim_release_voxels
from vfs.vfs import (
    MSCENE_MAX_SCHEMAS, MSCENE_MAX_TABLE_BYTES, MSCENE_STATE_HEADER_BYTES, MsceneCamera, MsceneView, VFS_ERR_ALLOC, VFS_ERR_CORRUPT,
    VFS_ERR_MAGIC, VFS_ERR_NULL, VFS_ERR_OVERFLOW, VFS_OK, mscene_load_io, mscene_required_size,
)

comptime SystemsTick = def(UInt64, UInt64, UInt32, UInt64) thin abi("C") -> Int32
comptime SIM_MAX_SNAP_BYTES: UInt64 = 64 * 1024 * 1024  # Of a scene, a step of history or Play. 1,024 per entity
comptime SIM_MAX_STATE_BYTES: UInt64 = 64 * 1024 * 1024  # State in a saved game: of the project, then of the engine
comptime SIM_MAX_PROJECT_STATE_BYTES: UInt64 = 1024 * 1024  # The share of the project
comptime SNAP_EXACT_GROWTH: UInt64 = UInt64(DEFAULT_MAX_ENTITIES * 16)  # Handles and generations that a file can leave out


def _sim_parent(world: World, eid: UInt64) -> UInt64:
    return _parent_of(world.raw(), eid)


@fieldwise_init
struct _BodyIds(TrivialRegisterPassable):
    """Components that shape and turn a body, or -1."""
    var basis: Int
    var turn: Int
    var collider: Int
    var mesh: Int
    var level_ref: Int
    var asset: Int
    var layers: Int

    @staticmethod
    def of(world: World) -> Self:
        ref raw = world.raw()
        return Self(
            ecs_basis_component(raw),
            ecs_find_component_by_hash(raw, schema_hash_of[LocalRotation]()),
            ecs_find_component_by_hash(raw, schema_hash_of[Collider]()),
            ecs_find_component_by_hash(raw, schema_hash_of[AuthoredMeshRef]()),
            ecs_find_component_by_hash(raw, schema_hash_of[LevelColliderRef]()),
            ecs_find_component_by_hash(raw, schema_hash_of[MeshAssetRef]()),
            ecs_find_component_by_hash(raw, schema_hash_of[CollisionLayers]()),
        )


def _sim_level_shape(
    mut world: World, desc: BodyDesc, ids: _BodyIds
) -> Optional[Pointer[LevelShape, MutUntrackedOrigin]]:
    """The registered hull or triangle mesh that the entity of a body binds. A dynamic body cannot be a mesh."""
    var own = ecs_get_planar_fast[Collider](world.raw(), desc.user_entity_id, ids.collider)
    var bound = ecs_get_planar_fast[LevelColliderRef](world.raw(), desc.user_entity_id, ids.level_ref)
    if not own or not bound or (own.value().shape != COLLIDER_HULL and own.value().shape != COLLIDER_TRIMESH):
        return None
    var hull = own.value().shape == COLLIDER_HULL or desc.motion_type == BODY_DYNAMIC
    return sim_level_shape(world, bound.value().shape_id, SHAPE_HULL if hull else SHAPE_MESH, desc.half_extents * 2.0)


def _sim_carried(world: World, eid: UInt64) -> Bool:
    """Whether an entity hangs from one that moves."""
    var parent = _sim_parent(world, eid)
    while parent != INVALID_ENTITY:
        if (slab_header(world.raw().entities()[unsafe_offset=Int(entity_index(parent))].slab_ptr)[].comp_mask & COMP_VELOCITY) != 0:
            return True
        parent = _sim_parent(world, parent)
    return False


def _sim_shape(shape: UInt32, half: Vec3f, mesh: UInt32) -> Tuple[UInt32, Vec3f]:
    """The `COLLIDER_*` shape inside a box of half extents `half`, as `BodyDesc` stores it."""
    var radius = max(half.x, half.z)
    var kind = shape
    if kind == COLLIDER_MESH:
        # The sphere mesh stands in for capsules too. Flattened or stretched sideways, a box is closer to it.
        var ball = mesh == PRIM_SPHERE or mesh == PRIM_CAPSULE
        kind = COLLIDER_CAPSULE if ball and min(half.x, half.z) > 0.95 * radius and half.y > 0.95 * radius else COLLIDER_BOX
    if kind == COLLIDER_CAPSULE and half.y > 1.05 * radius:
        return (SHAPE_CAPSULE, Vec3f(radius, half.y - radius, radius))
    if kind == COLLIDER_CAPSULE or kind == COLLIDER_SPHERE:
        radius = max(radius, half.y)
        return (SHAPE_SPHERE, Vec3f(radius, radius, radius))
    return (SHAPE_BOX, half)


def _sim_body_desc(
    world: World, idx: Int, ids: _BodyIds, hidden: Bool = False, use_frame: Bool = False
) -> Optional[BodyDesc]:
    """The body of an entity slot: dynamic with a velocity, static with a mesh or a collider, or none. With `hidden`, a
    disabled entity gives the body that it has once it is shown. `use_frame` uses `ecs_frame` for unpropagated places."""
    ref raw = world.raw()
    var rec = raw.entities()[unsafe_offset=idx]
    if not rec.is_alive() or rec.slab_ptr == 0:
        return None
    var s = rec.slab_ptr
    var r = Int(rec.row_in_slab)
    var hdr = slab_header(s)[]
    var without = COMP_PREFAB if hidden else COMP_DISABLED | COMP_PREFAB
    if (hdr.comp_mask & without) != 0 or not slab_has_col(hdr, COL_LOCAL_X):
        return None
    var eid = make_entity_id(UInt32(idx), raw.generation_of(idx))
    var own = ecs_get_planar_fast[Collider](raw, eid, ids.collider)
    if (hdr.comp_mask & (COMP_RENDER | COMP_VELOCITY)) == 0 and not own:
        return None
    if own and own.value().shape == COLLIDER_NONE:
        return None
    var at = COL_WORLD_X if slab_has_col(hdr, COL_WORLD_X) else COL_LOCAL_X
    var pos = ecs_frame(raw, eid).at if use_frame else Vec3f(
        slab_col_f32(s, at)[unsafe_offset=r], slab_col_f32(s, at + 1)[unsafe_offset=r], slab_col_f32(s, at + 2)[unsafe_offset=r]
    )
    var size = Vec3f(1.0, 1.0, 1.0)
    if slab_has_col(hdr, COL_SCALE_X):
        size = Vec3f(
            slab_col_f32(s, COL_SCALE_X)[unsafe_offset=r],
            slab_col_f32(s, COL_SCALE_Y)[unsafe_offset=r],
            slab_col_f32(s, COL_SCALE_Z)[unsafe_offset=r],
        )
    var moves = (hdr.comp_mask & COMP_VELOCITY) != 0
    if not moves and ids.basis >= 0:
        var axes = ecs_get_planar_fast[WorldBasis](raw, eid, ids.basis)
        if axes:  # The size that its parents give it.
            var b = axes.value()
            size = Vec3f(Vec3f(b.xx, b.xy, b.xz).length(), Vec3f(b.yx, b.yy, b.yz).length(), Vec3f(b.zx, b.zy, b.zz).length())
    var half = Vec3f(abs(size.x), abs(size.y), abs(size.z)) * 0.5
    var look = Collider(COLLIDER_MESH, 1, 1, 1, 0.55, 0.35, 1.0) if moves else Collider(COLLIDER_MESH, 1, 1, 1, 0.7, 0.2, 0.0)
    if own:
        look = own.value()
        half = Vec3f(half.x * look.size_x, half.y * look.size_y, half.z * look.size_z)
    var bare = not own and not ecs_has_component(raw, eid, ids.asset)  # Neither a collider nor a mesh to take one from
    if bare:
        half = Vec3f(max(half.x, Float32(0.15)), max(half.y, Float32(0.15)), max(half.z, Float32(0.15)))
    var mesh = ecs_get_planar_fast[AuthoredMeshRef](raw, eid, ids.mesh)
    var shape = _sim_shape(look.shape, half, mesh.value().kind if mesh else UInt32(0))
    var d = BodyDesc(
        # The world clamps these too. A file may hold any value, and one that changes there would never match its body.
        BODY_DYNAMIC if moves else BODY_STATIC, shape[0], pos, Vec3f(0.0, 0.0, 0.0), shape[1],
        max(look.mass, Float32(0.001)) if moves else Float32(0.0),
        min(max(look.restitution, Float32(0.0)), Float32(1.0)), max(look.friction, Float32(0.0)), Float32(0.05) if moves else Float32(0.0), Float32(0.08) if moves else Float32(0.0), eid,
    )
    if moves:
        if slab_has_col(hdr, COL_VEL_X):
            d.vel = Vec3f(
                slab_col_f32(s, COL_VEL_X)[unsafe_offset=r],
                slab_col_f32(s, COL_VEL_Y)[unsafe_offset=r],
                slab_col_f32(s, COL_VEL_Z)[unsafe_offset=r],
            )
        return d
    # A part of something that moves would push it from the inside.
    if (pos.y <= -0.2 and bare) or _sim_carried(world, eid):
        return None
    return d


def sim_has_body(world: World, entity: UInt64, hidden: Bool = False) -> Bool:
    """Whether an entity has a body in Play. A `Joint` without a target holds on to its parent only if that has one.
    With `hidden`, a disabled entity counts as if it was shown. A new copy still has the world position of its template."""
    return Bool(_sim_body_desc(world, Int(entity_index(entity)), _BodyIds.of(world), hidden, use_frame=True))


@always_inline
def _same(a: Vec3f, b: Vec3f) -> Bool:
    return a.x == b.x and a.y == b.y and a.z == b.z


def _same_build(physics: PhysicsWorld, b: Int, want: BodyDesc, level: UInt64) -> Bool:
    """Whether a body still has the shape and the material that its entity asks for. `level` is as in
    `body_level_address`."""
    return (
        body_level_address(physics, b) == level
        and (
            level != 0
            or (
                physics.u32_col(physics.off_shape)[unsafe_offset=b] == want.shape_kind
                and _same(want.half_extents, load_vec3(physics, physics.off_hx, physics.off_hy, physics.off_hz, b))
            )
        )
        and physics.f32_col(physics.off_friction)[unsafe_offset=b] == want.friction
        and physics.f32_col(physics.off_restitution)[unsafe_offset=b] == want.restitution
        and (want.motion_type != BODY_DYNAMIC or physics.f32_col(physics.off_inv_mass)[unsafe_offset=b] == Float32(1.0) / want.mass)
    )


def _sim_turn(world: World, idx: Int, ids: _BodyIds) -> Quat:
    """Rotation of an entity in the world."""
    ref raw = world.raw()
    var rec = raw.entities()[unsafe_offset=idx]
    var eid = make_entity_id(UInt32(idx), raw.generation_of(idx))
    var own = ecs_get_planar_fast[LocalRotation](raw, eid, ids.turn)
    if own and _sim_parent(world, eid) == INVALID_ENTITY:
        return Quat(own.value().x, own.value().y, own.value().z, own.value().w)
    var axes = ecs_get_planar_fast[WorldBasis](raw, eid, ids.basis)
    if axes:
        var b = axes.value()
        return Quat.from_axes(Vec3f(b.xx, b.xy, b.xz), Vec3f(b.yx, b.yy, b.yz))
    if not slab_has_col(slab_header(rec.slab_ptr)[], COL_YAW):
        return Quat.identity()
    var yaw = slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)]
    if yaw == 0.0:  # Most of a level: no sine and cosine per static body and tick.
        return Quat.identity()
    return Quat.from_axis_angle(Vec3f(0.0, 1.0, 0.0), yaw)


def _spawn_desc(
    mut physics: PhysicsWorld, desc: BodyDesc, turn: Quat, level: Optional[Pointer[LevelShape, MutUntrackedOrigin]]
) -> UInt64:
    """Spawns a body from `desc`, with the shape of a registered hull or triangle mesh if it has one."""
    if not level:
        var body = physics_spawn_body(physics, desc)
        if body != INVALID_BODY:
            physics_set_orientation(physics, body, turn)
        return body
    ref shape = level.value()[]
    if shape.kind == SHAPE_MESH:
        return physics_spawn_mesh(
            physics, shape.mesh, desc.pos, turn, desc.restitution, desc.friction, BODY_STATIC, desc.user_entity_id
        )
    var body = physics_spawn_hull(
        physics, shape.hull, desc.pos, turn, desc.mass, desc.restitution, desc.friction, desc.motion_type, desc.user_entity_id
    )
    if body != INVALID_BODY and desc.motion_type == BODY_DYNAMIC:
        var i = body_handle_index(body)
        physics.f32_col(physics.off_vx)[unsafe_offset=i] = desc.vel.x
        physics.f32_col(physics.off_vy)[unsafe_offset=i] = desc.vel.y
        physics.f32_col(physics.off_vz)[unsafe_offset=i] = desc.vel.z
    return body


def _sim_new_body(mut physics: PhysicsWorld, mut world: World, idx: Int, ids: _BodyIds, mut desc: BodyDesc) -> UInt64:
    """Spawns the body of an entity slot. An entity that shows an object of a .glb takes the collider of its mesh first."""
    if ecs_has_component(world.raw(), desc.user_entity_id, ids.asset) and sim_take_mesh_collider(world, desc):
        var vel = desc.vel
        desc = _sim_body_desc(world, idx, ids).value()
        desc.vel = vel
    var body = _spawn_desc(physics, desc, _sim_turn(world, idx, ids), _sim_level_shape(world, desc, ids))
    sim_layer_body(physics, world, ids.layers, body, desc.user_entity_id)
    return body


def _sim_spawn_body(mut physics: PhysicsWorld, mut world: World, idx: Int, mut ids: _BodyIds):
    """Adds the body of an entity slot, if it has one. A dynamic one can then turn about any axis, with its parts."""
    var desc = _sim_body_desc(world, idx, ids)
    if not desc:
        return
    var alloc_fn = Pointer(to=world.raw().alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
    var free_fn = Pointer(to=world.raw().free_fn_addr).unsafe_bitcast[FreePagesFn]()[]
    if physics.body_count == physics.capacity and world.raw().free_fn_addr != 0:
        # Slot 0 holds no entity, so `max_entities` leaves room for the ground.
        _ = physics_world_grow(physics, alloc_fn, free_fn, min(2 * physics.capacity, Int(world.raw().max_entities)))
    var eid = desc.value().user_entity_id
    var body = _sim_new_body(physics, world, idx, ids, desc.value())
    if body == INVALID_BODY:
        return
    if desc.value().motion_type != BODY_DYNAMIC or world.raw().free_fn_addr == 0:
        return
    # One that hangs from another body goes on showing its yaw.
    if _sim_carried(world, eid):
        return
    var turned = ecs_has_component(world.raw(), eid, ids.turn)  # Then it keeps its bits, as a loaded game has to
    if ecs_turn_children(world.raw_mut(), alloc_fn, free_fn, eid, COMP_VELOCITY) and not turned:
        var up = ecs_parent_frame(world.raw(), eid).turn
        var b = body_handle_index(body)
        var q = body_quat(physics, b)
        if physics.u32_col(physics.off_shape)[unsafe_offset=b] == SHAPE_HULL:
            q = q.mul(body_hull(physics, b)[].turn.conjugate())
        _ = ecs_set_rotation(world.raw_mut(), alloc_fn, free_fn, eid, up.conjugate().mul(q))
    if ids.basis < 0 or ids.turn < 0:  # The first body that turns registers these.
        ids = _BodyIds.of(world)


def sim_build_physics(
    mut physics: PhysicsWorld, mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    host: Optional[HostRenderTable] = None,
) -> Bool:
    """Populates the authoritative SoA PhysicsWorld from live renderable/velocity ECS entities. Imported meshes collide
    as they look if `host` can give their triangles."""
    if host:
        sim_bind_mesh_host(world, host.value())
    sim_joints_destroy(world, free_fn)
    var pending = sim_motions(world)
    if pending:
        pending.value()[].count = 0  # They were for the old bodies.
    physics_world_destroy(physics, free_fn)
    if physics_world_init(physics, alloc_fn, max(world.entity_count() + 64, 256)) != 0:
        return False
    _ = physics_spawn_body(physics, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.25, 0.7))
    var ids = _BodyIds.of(world)
    for idx in range(1, Int(world.raw().next_entity_index)):
        _sim_spawn_body(physics, world, idx, ids)
    _ = sim_sync_joints(world, physics)
    return True


def _sim_sync_bodies[o: MutOrigin, //](mut ecs: World, mut physics: PhysicsWorld, has_body: Span[UInt8, o]):
    """Applies what the project did to its entities since the last step: removed, new, resized and moved ones.

    A child with a velocity keeps the pose of its body, which its parent also moves. `has_body`
    holds one bit per entity slot, and a slot beyond it gets no new body.
    """
    var ids = _BodyIds.of(ecs)
    var slots = min(Int(ecs.raw().next_entity_index), len(has_body) * 8)
    for i in range((slots + 7) // 8):
        has_body[i] = 0
    var flags = physics.u32_col(physics.off_flags)
    var gen = physics.u32_col(physics.off_gen)
    var entities = physics.u64_col(physics.off_entity)
    for b in range(physics.high_water):
        var eid = entities[unsafe_offset=b]
        if (flags[unsafe_offset=b] & BODY_FLAG_ALIVE) == 0 or eid == 0:
            continue
        var body = body_handle_make(UInt32(b), gen[unsafe_offset=b])
        var idx = Int(entity_index(eid))
        var want = _sim_body_desc(ecs, idx, ids)
        var dynamic = (flags[unsafe_offset=b] & BODY_FLAG_DYNAMIC) != 0
        var same = Bool(want) and want.value().user_entity_id == eid and (want.value().motion_type == BODY_DYNAMIC) == dynamic
        var level = _sim_level_shape(ecs, want.value(), ids) if same else None
        var address = level.value()[].address() if level else UInt64(0)
        if not same or not _same_build(physics, b, want.value(), address):
            var old = body_level_address(physics, b)
            var vel = load_vec3(physics, physics.off_vx, physics.off_vy, physics.off_vz, b)
            var spin = load_vec3(physics, physics.off_wx, physics.off_wy, physics.off_wz, b)
            _ = physics_despawn_body(physics, body)
            if same and dynamic:  # A resize keeps the motion of the body.
                var desc = want.value()
                desc.vel = vel
                var resized = _sim_new_body(physics, ecs, idx, ids, desc)
                if resized != INVALID_BODY:
                    physics_set_angular_velocity(physics, resized, spin)
                if idx < slots:
                    has_body[idx >> 3] |= UInt8(1) << UInt8(idx & 7)
            if old != 0 and old != address and (same or sim_level_scale(ecs, old).x == 0.0):  # 0 once it is retired
                sim_drop_level_shape(ecs, physics, old)
            continue
        if idx < slots:
            has_body[idx >> 3] |= UInt8(1) << UInt8(idx & 7)
        sim_layer_body(physics, ecs, ids.layers, body, eid)
        var turn = _sim_turn(ecs, idx, ids)
        var target_pos = want.value().pos
        var target_turn = turn
        if physics.u32_col(physics.off_shape)[unsafe_offset=b] == SHAPE_HULL:
            ref hull = body_hull(physics, b)[]
            var qn = turn.normalized()
            target_pos = want.value().pos + qn.rotate_vec3(hull.center)
            target_turn = qn.mul(hull.turn)
        if dynamic and _sim_parent(ecs, eid) != INVALID_ENTITY:
            # The parent moved the entity and not the body, so a body that sleeps needs its pose written again.
            var drift = target_pos - load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, b)
            if drift.dot(drift) > 1e-8:
                flags[unsafe_offset=b] |= BODY_FLAG_DIRTY_OUT
            continue
        if not _same(target_pos, load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, b)):
            physics_set_position(physics, body, target_pos)
        if not dynamic or ecs_get_planar_fast[LocalRotation](ecs.raw(), eid, ids.turn):
            var now = body_quat(physics, b)
            # A body gets back what the core stored. Normalizing it again can change its bits.
            var q = target_turn if dynamic else target_turn.normalized()
            if q.x != now.x or q.y != now.y or q.z != now.z or q.w != now.w:
                physics_set_orientation(physics, body, target_turn)
    for idx in range(1, slots):
        if (has_body[idx >> 3] >> UInt8(idx & 7)) & 1 == 0:
            _sim_spawn_body(physics, ecs, idx, ids)


def _sim_impact_material(
    ecs: World, a: UInt64, b: UInt64, acoustic_cid: Int, materials_published: Bool, builtin_pool: Bool
) -> Tuple[Int32, Float32, Float32]:
    ref raw = ecs.raw()
    if acoustic_cid >= 0:
        for side in range(2):
            var eid = b if side == 0 else a
            if eid == 0 or not ecs_is_alive(raw, eid):
                continue
            var am = ecs_get_planar_fast[AcousticMaterial](raw, eid, acoustic_cid)
            if am:
                var m = am.value()
                var g = min(max(m.gain, Float32(0.0)), Float32(2.0))
                var p = min(max(m.pitch_scale, Float32(0.35)), Float32(3.0))
                return (Int32(m.material), g, p)
    for side in range(2):
        var eid = b if side == 0 else a
        if eid == 0 or not ecs_is_alive(raw, eid):
            continue
        var rec = raw.entities()[unsafe_offset=Int(entity_index(eid))]
        if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_PACKED_META):
            continue
        var slot = unpack_material_id(slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)])
        if not materials_published and (slot == 1 or slot == 2 or (slot == 9 and builtin_pool)):
            return (AUDIO_MAT_METAL, Float32(1.0), Float32(1.0))
        return (AUDIO_MAT_STONE, Float32(1.0), Float32(1.0))
    return (AUDIO_MAT_STONE, Float32(1.0), Float32(1.0))


def _sim_strike_new_contacts(
    mut ecs: World, physics: PhysicsWorld, mut audio: MalphasAudioWorld, materials_published: Bool, builtin_pool: Bool
) -> UInt32:
    """Plays one impact per pair of bodies that began to touch in the last step, and lists them for `sim_contacts`."""
    sim_clear_contacts(ecs)
    var entities = physics.u64_col(physics.off_entity)
    var inv_mass = physics.f32_col(physics.off_inv_mass)
    var contacts = physics.contacts_ptr()
    var total = Int(physics.stats.contact_count)
    var acoustic_cid = ecs_find_component_by_hash(ecs.raw(), schema_hash_of[AcousticMaterial]())
    var triggered = UInt32(0)
    var i = 0
    while i < total:
        var first = contacts[unsafe_offset=i]
        var began = physics_contact_began(physics, i)
        var impulse = Float32(0.0)
        var center = Vec3f(0.0, 0.0, 0.0)
        var hits = 0
        while i < total and contacts[unsafe_offset=i].body_a == first.body_a and contacts[unsafe_offset=i].body_b == first.body_b:
            var c = contacts[unsafe_offset=i]
            if c.normal_impulse > 0:
                impulse += c.normal_impulse
                center = center + Vec3f(c.px, c.py, c.pz)
                hits += 1
            i += 1
        if not began or hits == 0:
            continue
        var a = entities[unsafe_offset=Int(first.body_a)]
        var b = entities[unsafe_offset=Int(first.body_b)]
        var mat = _sim_impact_material(ecs, a, b, acoustic_cid, materials_published, builtin_pool)
        # The change of speed of the lighter body. The impulse alone would make every heavy body strike at full volume.
        var speed = impulse * max(inv_mass[unsafe_offset=Int(first.body_a)], inv_mass[unsafe_offset=Int(first.body_b)])
        var point = center * (Float32(1.0) / Float32(hits))
        sim_push_contact(ecs, BodyContact(Entity.from_raw(a), Entity.from_raw(b), point, speed))
        if audio_trigger_modal_impact(audio, mat[0], point, speed * mat[1], mat[2]) >= 0:
            triggered += 1
    return triggered


def _sim_write_pose(mut ecs: World, eid: UInt64, pos: Vec3f, q: Quat, vel: Vec3f, ids: _BodyIds):
    """Gives an entity the position, rotation and linear velocity of its body, all three in the world. Without a
    `LocalRotation` it only takes the turn about +Y."""
    ref raw = ecs.raw_mut()
    var rec = raw.entities()[unsafe_offset=Int(entity_index(eid))]
    if rec.slab_ptr == 0:
        return
    var hdr = slab_header(rec.slab_ptr)[]
    var row = Int(rec.row_in_slab)
    if slab_has_col(hdr, COL_VEL_X):
        slab_col_f32(rec.slab_ptr, COL_VEL_X)[unsafe_offset=row] = vel.x
        slab_col_f32(rec.slab_ptr, COL_VEL_Y)[unsafe_offset=row] = vel.y
        slab_col_f32(rec.slab_ptr, COL_VEL_Z)[unsafe_offset=row] = vel.z
    if slab_has_col(hdr, COL_WORLD_X):
        slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=row] = pos.x
        slab_col_f32(rec.slab_ptr, COL_WORLD_Y)[unsafe_offset=row] = pos.y
        slab_col_f32(rec.slab_ptr, COL_WORLD_Z)[unsafe_offset=row] = pos.z
    if slab_has_col(hdr, COL_YAW):
        slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=row] = Float32(2.0) * atan2(q.y, q.w)
    var local = pos
    var own = q
    var parent = _sim_parent(ecs, eid)
    if ecs_has_component(raw, parent, ids.basis) and ecs_has_component(raw, eid, ids.basis):
        var up = ecs_parent_frame(raw, eid)
        local = up.bring(pos - up.at)
        own = up.turn.conjugate().mul(q)
    elif parent != INVALID_ENTITY:
        var origin = ecs_get_telemetry(raw, parent)
        local = pos - Vec3f(origin.world_x, origin.world_y, origin.world_z)
    var turn = ecs_get_planar_leaf_ptr(raw, eid, ids.turn, 0)
    if turn != 0:
        var leaves = SIMD[DType.float32, 4](own.x, own.y, own.z, own.w)
        for k in range(4):
            f32_column(turn, Int(hdr.col_stride_64) << 6, k)[] = leaves[k]
    ecs_set_local_pos(raw, eid, local.x, local.y, local.z)


def sim_step_physics_with_audio(
    mut ecs: World,
    mut physics: PhysicsWorld,
    mut audio: MalphasAudioWorld,
    scratch_ptr: UInt64,
    scratch_cap: UInt64,
    dt_sec: Float32,
    materials_published: Bool = False,
    builtin_pool: Bool = True,
    dispatch_jobs: Optional[DispatchJobsFn] = None,
) -> UInt32:
    """Applies the queued motions, steps physics, plays an impact per new contact, and writes the poses and velocities of
    the awake bodies to the ECS. A body that falls asleep is written once more, at rest. See `_sim_sync_bodies` for the
    scratch buffer."""
    guard physics.storage_ptr != 0 else:
        return 0
    var scratch = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(scratch_ptr))
    _sim_sync_bodies(ecs, physics, Span(unsafe_ptr=scratch, length=Int(scratch_cap)))
    sim_drain_motions(ecs, physics)  # After the sync, which gives a body to what the project has just spawned.
    var jbank = sim_sync_joints(ecs, physics)
    if jbank:
        physics_step(physics, jbank.value()[], dt_sec, dispatch_jobs)
    else:
        physics_step(physics, dt_sec, dispatch_jobs)
    var triggered = _sim_strike_new_contacts(ecs, physics, audio, materials_published, builtin_pool)

    var flags = physics.u32_col(physics.off_flags)
    var entities = physics.u64_col(physics.off_entity)
    var ids = _BodyIds.of(ecs)
    comptime MOVED = BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_DIRTY_OUT
    for idx in range(physics.high_water):
        var flg = flags[unsafe_offset=idx]
        if (flg & MOVED) != MOVED:
            continue
        var eid = entities[unsafe_offset=idx]
        if eid != 0 and ecs_is_alive(ecs.raw(), eid):
            var pos = load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, idx)
            var q = body_quat(physics, idx)
            if physics.u32_col(physics.off_shape)[unsafe_offset=idx] == SHAPE_HULL:
                ref hull = body_hull(physics, idx)[]
                q = q.mul(hull.turn.conjugate())
                pos = pos - q.rotate_vec3(hull.center)
            var vel = load_vec3(physics, physics.off_vx, physics.off_vy, physics.off_vz, idx)
            _sim_write_pose(ecs, eid, pos, q, vel, ids)
        flags[unsafe_offset=idx] = flg & ~BODY_FLAG_DIRTY_OUT
    return triggered


def sim_mark_synced_positions(mut ecs: World, physics: PhysicsWorld):
    """Marks physics-owned dynamic bodies so ECS velocity integration does not double-integrate them."""
    guard physics.storage_ptr != 0 else:
        return
    var wfl = physics.u32_col(physics.off_flags)
    var went = physics.u64_col(physics.off_entity)
    for idx in range(physics.high_water):
        var flags = wfl[unsafe_offset=idx]
        if (flags & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC)) != (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC):
            continue
        var id = went[unsafe_offset=idx]
        if id != 0:
            ecs_mark_position_synced(ecs.raw_mut(), id)


def sim_bind_host_swarm_resource(mut ecs: World, gpu_telemetry_ptr: UInt64):
    """Publishes the host MalphasSwarmTable address as a `SwarmLink`. Another table has none of the voxels of this world."""
    var telemetry = GpuTelemetry.at(gpu_telemetry_ptr)
    var swarm_addr = telemetry.value().swarm_table_ptr if telemetry else UInt64(0)
    if not _swarm_link(ecs):
        if ecs_register_resource(ecs.raw_mut(), RESOURCE_HOST_SWARM_HASH, size_of[SwarmLink](), 8) < 0: return  # No memory
    ref link = _swarm_link(ecs).value()[]
    if link.table != swarm_addr:
        link = SwarmLink(swarm_addr, 0, 0)


def _play_cues(ecs: World, mut audio: MalphasAudioWorld):
    var found = sim_cues(ecs)
    if not found:
        return
    ref queue = found.value()[]
    for i in range(queue.count):
        var cue = queue.cues[i]
        var at = Vec3f(cue.x, cue.y, cue.z)
        if cue.material < 0:
            _ = audio_play_foley(audio, cue.kind, at, cue.level, cue.seed, cue.occlusion)
        elif isfinite(at.x + at.y + at.z + cue.level + cue.occlusion):  # The modal banks would ring with NaN from then on.
            _ = audio_trigger_modal_impact(audio, cue.material, at, cue.level, cue.occlusion)


def sim_drop_closed_systems(mut ecs: World, service: ProjectIo, seen: UInt32):
    """Forgets the callbacks of a systems library that a new one has replaced. Call it before anything else in a tick.

    A good build after generation `seen` registers its own observers and hooks. Those of the engine are attached again. State
    stays, and with it the code of the old library that can destroy it: the host closes no library before the world ends.
    """
    if service.status == 0 and service.generation != seen:
        ecs_clear_callbacks(ecs.raw_mut())
        scene_rebind_world_hooks(ecs)
        sim_unbind_project_components(ecs)


def sim_tick_project_systems(
    mut ecs: World, mut audio: MalphasAudioWorld, keys: InputActionMap, dt: Float32, tick_fn_addr: UInt64,
    dispatch_jobs: Optional[DispatchJobsFn] = None,
) -> Int32:
    """Runs tick(world, keys, dt) of the project's systems library and plays the sounds it queued.

    The library works on `ecs` itself, so a query with `Changed[T]` knows what it read in earlier ticks, and parallel
    ones run on `dispatch_jobs`. An event can be read until the end of the tick after the one that sent it. Impulses and
    velocities wait for the next physics step, and clips and bus volumes for `sim_drain_clips`.
    Returns -1 when the library was built from engine sources with other shared types. It then does nothing.
    """
    guard tick_fn_addr != 0 else:
        return 0
    sim_bind_cue_resource(ecs)
    sim_bind_clip_resource(ecs)
    sim_bind_motion_resource(ecs)
    sim_bind_crossed_cues(ecs)
    ecs.set_dispatch_jobs(dispatch_jobs)
    var fn_addr = tick_fn_addr
    var tick = Pointer(to=fn_addr).unsafe_bitcast[SystemsTick]()[]
    var dt_bits = Pointer(to=dt).unsafe_bitcast[UInt32]()[]
    var rc = tick(UInt64(Int(Pointer(to=ecs))), UInt64(Int(Pointer(to=keys))), dt_bits, project_layout_hash())
    if rc == 0: ecs_claim_names(ecs.raw_mut())  # The types of the project are registered by now
    _ = ecs_migrate_components(ecs.raw_mut(), ecs._alloc, ecs._free)  # What a query loop of the tick held in place
    ecs.swap_events()
    _play_cues(ecs, audio)
    return rc


def sim_state_refused(mut ecs: World) -> Bool:
    """Whether a resource was not stored: there was no memory, or the world has `MAX_RESOURCES` of them. True once per world,
    so that the host logs it once."""
    if ecs.raw().resource_refused != 1:
        return False
    ecs.raw_mut().resource_refused = 2
    return True


def sim_misread_note(mut ecs: World) -> StaticString:
    """What to log, once, after a value of the saved game did not fit its `SavedState` type. Empty if they all did."""
    var count = UInt32(0)
    for i in range(Int(ecs.raw().resource_count)):
        ref misread = ecs.raw_mut().resources()[unsafe_offset=i].misread
        count += misread; misread = 0
    return "A value in the saved game does not fit its type, so that state starts anew" if count != 0 else ""


def sim_world_destroy(mut ecs: World, free_fn: FreePagesFn):
    """Frees a world with its joint and level collider banks, which only its resources point to.

    The bodies of its `PhysicsWorld` hold addresses of the hulls and meshes, so nothing may step or query them afterwards.
    """
    sim_joints_destroy(ecs, free_fn)
    sim_level_colliders_destroy(ecs, free_fn)
    ecs.destroy_in_place()


def sim_read_mscene(
    mut incoming: World, io: Optional[HostIoTable], path_cstr: Pointer[UInt8, ImmAnyOrigin], is_save: Bool, alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn, mut view: MsceneView, mut alloc_ptr: UInt64, mut alloc_bytes: UInt64, mut out_note: LogText,
) -> Int32:
    """Loads a scene, or a saved game with the state that waits for its types, into a fresh World. Its .glb files are still
    to load. After VFS_OK, `view` lies in the pages at `alloc_ptr`, which the caller frees. If memory runs out after
    the read, `out_note` is empty: what a save would drop is not why it failed."""
    guard io else:
        return VFS_ERR_NULL
    var state_cap = SIM_MAX_STATE_BYTES if is_save else UInt64(0)
    var rc = mscene_load_io(
        io.value().read_file_fn, alloc_fn, free_fn, path_cstr,
        mscene_required_size(MSCENE_MAX_SCHEMAS, SIM_MAX_SNAP_BYTES + state_cap) + MSCENE_MAX_TABLE_BYTES, view, alloc_ptr, alloc_bytes,
    )
    out_note = scene_note(rc, view, path_cstr)
    guard rc == VFS_OK else:
        return rc
    if (view.state_size != 0) != is_save:
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        out_note = scene_note(VFS_ERR_MAGIC, view, path_cstr)
        return VFS_ERR_MAGIC
    if view.payload_size > SIM_MAX_SNAP_BYTES or view.state_size > state_cap:  # An empty one is damaged, which the match below finds.
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        out_note = scene_note(VFS_ERR_OVERFLOW, view, path_cstr)
        return VFS_ERR_OVERFLOW

    if scene_world_init(incoming, alloc_fn, 1, DEFAULT_MAX_ENTITIES, free_fn) != 0:
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        out_note = LogText()
        return VFS_ERR_ALLOC
    _ = rhi_register_scene_components(incoming, alloc_fn, free_fn)

    if (
        not match_scene_components(incoming, view, alloc_fn, free_fn)
        or ecs_world_snapshot_load(incoming.raw_mut(), alloc_fn, free_fn, view.payload_ptr, view.payload_size) <= 0
    ):
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        out_note = scene_note(VFS_ERR_CORRUPT, view, path_cstr)
        return VFS_ERR_CORRUPT
    var ready = migrate_scene(incoming, alloc_fn, free_fn)
    if ready and is_save:
        var section = Pointer(to=view.state_ptr).unsafe_bitcast[Pointer[UInt8, MutUntrackedOrigin]]()[]
        ready = ecs_restore_resources(incoming.raw_mut(), section.unsafe_offset(MSCENE_STATE_HEADER_BYTES), section.unsafe_bitcast[UInt32]()[unsafe_offset=3])
    if ready: return VFS_OK
    free_pages(free_fn, alloc_ptr, alloc_bytes)
    out_note = LogText()
    return VFS_ERR_ALLOC


def sim_load_mscene(
    mut ecs: World, io_addr: UInt64, path_cstr: Pointer[UInt8, ImmAnyOrigin], alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    mut out_cam: MsceneCamera, mut out_sirius_flags: UInt32, mut out_snap_ptr: UInt64, mut out_snap_cap: UInt64,
    mut out_snap_len: UInt64, mut out_note: LogText, mut out_lacks_meshes: Bool,
) -> Int32:
    """Loads a .mscene into a fresh World and retains a clean authored snapshot for restart.

    `out_lacks_meshes` tells whether objects of both show as cubes for lack of memory. It is False after a failure.
    """
    out_lacks_meshes = False
    var io = HostIoTable.at(io_addr); var incoming = World.empty()
    var view = MsceneView.empty(); var alloc_ptr = UInt64(0); var alloc_bytes = UInt64(0)
    var rc = sim_read_mscene(incoming, io, path_cstr, False, alloc_fn, free_fn, view, alloc_ptr, alloc_bytes, out_note)
    if rc != VFS_OK: return rc

    # Retain exact authored snapshot copy for deterministic Stop/Restart. It has the mesh slots of this session, which
    # those of the file are not, so a restart reads no .glb again.
    var host = HostRenderTable.at(io.value().render_table_ptr)
    var meshes = sim_load_mesh_assets(incoming, host, path_cstr, alloc_fn, free_fn)
    var copy_cap = (view.payload_size + SNAP_EXACT_GROWTH + 4095) & ~UInt64(4095)
    var copy_mem = alloc_fn(copy_cap, 64)
    var copy_len = ecs_world_snapshot_save(incoming.raw(), UInt64(Int(copy_mem.value())), copy_cap, True) if copy_mem else 0
    if copy_len == 0:
        if copy_mem:
            free_fn(copy_mem.value(), copy_cap)
        free_pages(free_fn, alloc_ptr, alloc_bytes)
        out_note = LogText()
        return VFS_ERR_ALLOC

    free_pages(free_fn, out_snap_ptr, out_snap_cap)
    out_snap_ptr = UInt64(Int(copy_mem.value()))
    out_snap_cap = copy_cap
    out_snap_len = copy_len
    out_cam = view.header.camera
    out_sirius_flags = view.header.sirius_flags

    sim_start_world(incoming, out_cam)

    sim_world_destroy(ecs, free_fn)
    ecs = incoming^
    free_pages(free_fn, alloc_ptr, alloc_bytes)
    out_lacks_meshes = meshes.lacks_memory
    return VFS_OK


def sim_start_world(mut incoming: World, cam: MsceneCamera, capture_pointer: UInt32 = 0):
    """Gives a world just read its root, its camera and the poses of its hierarchy."""
    var st = scene_state_get(incoming)
    st.capture_pointer = capture_pointer
    if incoming.raw().max_entities > 1 and incoming.raw().entities()[unsafe_offset=1].is_alive():
        st.root_entity_id = make_entity_id(UInt32(1), incoming.raw().generation_of(1))
    st.cam_yaw = cam.yaw
    st.cam_pitch = cam.pitch
    st.cam_dist = min(max(cam.dist, Float32(0.5)), CAM_DIST_MAX)
    st.cam_target_x = cam.target_x
    st.cam_target_y = cam.target_y
    st.cam_target_z = cam.target_z
    scene_state_set(incoming, st)
    _ = ecs_propagate_waves(incoming.raw_mut(), True)
    ecs_mark_all_sim_dirty(incoming.raw_mut())


def sim_load_snapshot(like: World, mut fresh: World, snap_ptr: UInt64, snap_len: UInt64, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Reads a snapshot of this session into a new World with the registrations of `like`, since a snapshot has no names."""
    if scene_world_init(fresh, alloc_fn, 1, Int(like.raw().max_entities), free_fn) != 0: return False
    if not ecs_copy_registrations(like.raw(), fresh.raw_mut(), alloc_fn, free_fn): return False
    _ = rhi_register_scene_components(fresh, alloc_fn, free_fn)
    return ecs_world_snapshot_load(fresh.raw_mut(), alloc_fn, free_fn, snap_ptr, snap_len) > 0 and migrate_scene(fresh, alloc_fn, free_fn)


def sim_restart_authored(
    mut ecs: World,
    mut physics: PhysicsWorld,
    mut audio: MalphasAudioWorld,
    snap_ptr: UInt64,
    snap_len: UInt64,
    cam: MsceneCamera,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    host: Optional[HostRenderTable] = None,
) -> Bool:
    """Replaces the running game with its authored scene, and silences the voices and DSP tails.

    The new world and its bodies are complete before the old ones go. With a damaged snapshot or without memory it
    returns False, and the game is as it was.
    """
    guard snap_ptr != 0 and snap_len > 0 else:
        return False
    var fresh = World.empty()
    guard sim_load_snapshot(ecs, fresh, snap_ptr, snap_len, alloc_fn, free_fn) else:
        return False
    sim_start_world(fresh, cam, scene_state_get(ecs).capture_pointer)  # The player does not have to click again.
    var bodies = PhysicsWorld.empty()
    guard sim_build_physics(bodies, fresh, alloc_fn, free_fn, host) else:
        return False

    physics_world_destroy(physics, free_fn)
    audio_reset_playback(audio)
    sim_release_voxels(ecs)
    sim_world_destroy(ecs, free_fn)
    ecs = fresh^
    physics = bodies^
    return True
