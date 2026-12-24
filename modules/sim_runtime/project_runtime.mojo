"""Shared freestanding simulation & project lifecycle for Workbench Play and standalone Player."""

from std.benchmark import keep
from std.math import atan2, ceil
from std.memory import OpaquePointer
from std.sys import size_of
from std.utils import StaticTuple
from abi.host import AllocPagesFn, FreePagesFn, GpuTelemetry, HostIoTable, RESOURCE_HOST_SWARM_HASH
from audio import AUDIO_MAT_METAL, AUDIO_MAT_STONE, MalphasAudioWorld, audio_reset_playback, audio_trigger_modal_impact
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.slab import (
    COL_LOCAL_X, COL_PACKED_META, COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z,
    COL_VEL_X, COL_VEL_Y, COL_VEL_Z, COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z, COL_YAW,
    COMP_DISABLED, COMP_PREFAB, COMP_RENDER, COMP_VELOCITY,
    slab_col_f32, slab_col_u32, slab_has_col, slab_header, unpack_material_id,
)
from ecs.planar_meta import schema_hash_of
from ecs.world_mutate import ecs_mark_position_synced
from ecs.world_storage import ecs_find_component_by_hash
from ecs.world import (
    EcsWorld, LocalRotation, WorldBasis, ecs_basis_component, ecs_get_planar_fast, ecs_get_planar_leaf_ptr,
    ecs_get_telemetry, ecs_has_component, ecs_is_alive, ecs_mark_all_sim_dirty, ecs_parent_frame, ecs_propagate_waves,
    ecs_query_relation_targets, ecs_register_resource,
    ecs_set_local_pos, ecs_set_resource, ecs_set_rotation, ecs_turn_children, ecs_world_destroy,
    ecs_world_snapshot_load,
)
from input import InputActionMap
from math.vec import Vec3f
from math.xform import Quat
from physics import (
    DispatchJobsFn, BODY_FLAG_ALIVE, BODY_FLAG_DIRTY_OUT, BODY_FLAG_DYNAMIC,
    BODY_DYNAMIC, BODY_STATIC, INVALID_BODY, SHAPE_BOX, SHAPE_CAPSULE, SHAPE_SPHERE, BodyDesc, PhysicsWorld, body_handle_make, physics_contact_began, physics_despawn_body,
    physics_set_angular_velocity, physics_set_orientation, physics_set_position, physics_spawn_body, physics_step,
    physics_world_destroy, physics_world_init,
)
from physics.solver import MAX_STEP
from physics.world import body_handle_index, body_quat, load_vec3
from scene.scene_components import (
    COLLIDER_BOX, COLLIDER_CAPSULE, COLLIDER_MESH, COLLIDER_NONE, COLLIDER_SPHERE, PRIM_CAPSULE, PRIM_SPHERE, Collider,
    rhi_register_scene_components,
)
from scene.scene_refs import AuthoredMeshRef
from scene.scene_runtime import scene_world_init
from scene.scene_state import CAM_DIST_MAX, scene_state_get, scene_state_set
from sim_runtime.scene_ids import match_scene_components
from vfs.vfs import (
    MSCENE_MAX_SCHEMAS, MsceneCamera, MsceneView, VFS_ERR_ALLOC, VFS_ERR_CORRUPT,
    VFS_ERR_NULL, VFS_ERR_OVERFLOW, VFS_OK, mscene_load_io, mscene_required_size,
)

comptime SystemsTick = def(UInt64, UInt64, UInt32, UInt64) thin abi("C") -> Int32
comptime SIM_MAX_SNAP_BYTES: UInt64 = 4 * 1024 * 1024
comptime MAX_FRAME_STEPS: Int = 5


@fieldwise_init
struct ProjectIo(TrivialRegisterPassable):
    """136-byte ABI prefix matching pal/pal_project.h ProjectIo."""

    var base: HostIoTable
    var root: UInt64
    var tick: UInt64
    var generation: UInt32
    var status: Int32
    var message: StaticTuple[UInt8, 80]


@fieldwise_init
struct ProjectManifest(TrivialRegisterPassable):
    """Parsed malphas.project manifest (freestanding, zero heap allocations)."""

    var root: StaticTuple[UInt8, 256]
    var length: Int32
    var scenes: StaticTuple[UInt8, 256]
    var width: UInt32
    var height: UInt32

    @staticmethod
    def empty() -> Self:
        return Self(
            StaticTuple[UInt8, 256](fill=0), 0, StaticTuple[UInt8, 256](fill=0), 0, 0
        )


def _bytes_eq(ptr: Pointer[UInt8, ImmAnyOrigin], n: Int, lit: StaticString) -> Bool:
    var b = lit.as_bytes()
    if n != len(b):
        return False
    for i in range(n):
        if ptr[unsafe_offset=i] != b[i]:
            return False
    return True


def _valid_ident(ptr: Pointer[UInt8, ImmAnyOrigin], n: Int) -> Bool:
    if n < 1 or n > 31:
        return False
    for i in range(n):
        var c = Int(ptr[unsafe_offset=i])
        if not ((c >= 65 and c <= 90) or (c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 95 or c == 45):
            return False
    return True


def _parse_dim(p: Pointer[UInt8, ImmAnyOrigin], n: Int) -> UInt32:
    if n < 1 or n > 5:
        return 0
    var v = UInt32(0)
    for i in range(n):
        var c = p[unsafe_offset=i]
        if c < 48 or c > 57:
            return 0
        v = v * 10 + UInt32(c - 48)
    return v if v <= 16384 else 0


def parse_project_manifest(mut spec: ProjectManifest, data: Pointer[UInt8, ImmAnyOrigin], size: Int) -> Bool:
    var seen = 0
    var i = 0
    while i < size:
        var k = i
        while i < size and data[unsafe_offset=i] != 10:
            i += 1
        var end = i
        i += 1
        if end > k and data[unsafe_offset=end - 1] == 13:
            end -= 1
        if end == k or data[unsafe_offset=k] == 35:
            continue
        var eq = k
        while eq < end and data[unsafe_offset=eq] != 61:
            eq += 1
        if eq == k or eq + 1 >= end:
            return False
        var key = data.unsafe_offset(k)
        var klen = eq - k
        var val = data.unsafe_offset(eq + 1)
        var vlen = end - eq - 1
        var flag = 0
        if _bytes_eq(key, klen, "schema"):
            if not _bytes_eq(val, vlen, "1"):
                return False
            flag = 1
        elif _bytes_eq(key, klen, "scenes"):
            if vlen > 255:
                return False
            var start = 0
            for j in range(vlen + 1):
                if j == vlen or val[unsafe_offset=j] == 44:
                    if not _valid_ident(val.unsafe_offset(start), j - start):
                        return False
                    start = j + 1
                if j < vlen:
                    spec.scenes[j] = val[unsafe_offset=j]
            flag = 2
        elif _bytes_eq(key, klen, "assets"):
            if not _valid_ident(val, vlen):
                return False
            flag = 4
        elif _bytes_eq(key, klen, "systems"):
            if not _valid_ident(val, vlen):
                return False
            flag = 8
        elif _bytes_eq(key, klen, "pak"):
            if not _valid_ident(val, vlen):
                return False
            flag = 64
        elif _bytes_eq(key, klen, "width"):
            spec.width = _parse_dim(val, vlen)
            flag = 16
        elif _bytes_eq(key, klen, "height"):
            spec.height = _parse_dim(val, vlen)
            flag = 32
        if flag == 0 or (seen & flag) != 0:
            return False
        seen |= flag
    return (seen & 63) == 63 and spec.width != 0 and spec.height != 0


def _append_bytes(mut dst: Array[UInt8, 304], mut pos: Int, src: Pointer[UInt8, ImmAnyOrigin], n: Int):
    for i in range(n):
        if pos >= 303:
            break
        dst[pos] = src[unsafe_offset=i]
        pos += 1


def _append_lit(mut dst: Array[UInt8, 304], mut pos: Int, lit: StaticString):
    var b = lit.as_bytes()
    for i in range(len(b)):
        if pos >= 303:
            break
        dst[pos] = b[i]
        pos += 1


def read_project_manifest(
    mut spec: ProjectManifest, io_addr: UInt64, folder: Pointer[UInt8, ImmAnyOrigin], n: Int
) -> Bool:
    guard io_addr != 0 and n >= 1 and n <= 240 else:
        return False
    for i in range(n):
        var c = folder[unsafe_offset=i]
        if c < 32 or c == 127:
            return False
        spec.root[i] = c
    spec.length = Int32(n)
    var path = Array[UInt8, 304](fill=0)
    var pos = 0
    _append_bytes(path, pos, folder, n)
    _append_lit(path, pos, "/malphas.project")
    var bytes = Array[UInt8, 4096](fill=0)
    var length = UInt64(0)
    var io = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(io_addr))[]
    var rc = io.read_file_fn(
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path.unsafe_ptr())),
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(bytes.unsafe_ptr())),
        4096,
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=length))),
    )
    var ok = rc == 0 and length <= 4096 and parse_project_manifest(
        spec, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr())), Int(length)
    )
    keep(bytes)
    keep(path)
    return ok


def project_first_scene_path(spec: ProjectManifest) -> Array[UInt8, 304]:
    var out_buf = Array[UInt8, 304](fill=0)
    var pos = 0
    if spec.length > 0:
        _append_bytes(
            out_buf, pos,
            Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=spec.root))),
            Int(spec.length),
        )
        _append_lit(out_buf, pos, "/")
    var slen = 0
    while slen < 31 and spec.scenes[slen] != 0 and spec.scenes[slen] != 44:
        slen += 1
    _append_bytes(
        out_buf, pos,
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=spec.scenes))),
        slen,
    )
    _append_lit(out_buf, pos, ".mscene")
    return out_buf^


def make_gameplay_input_map() -> InputActionMap:
    """Authoritative project gameplay input map: axis 0 = D/A, axis 1 = W/S."""
    var m = InputActionMap.empty()
    _ = m.bind_key_axis(0, UInt32(ord("D")), UInt32(ord("A")))
    _ = m.bind_key_axis(1, UInt32(ord("W")), UInt32(ord("S")))
    return m^


def _sim_parent(world: EcsWorld, eid: UInt64) -> UInt64:
    if world.childof_rel_id == 0 or not ecs_is_alive(world, eid):
        return INVALID_ENTITY
    var par_arr = Array[UInt64, 2](fill=INVALID_ENTITY)
    var par_ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(par_arr.unsafe_ptr()))
    var cnt = ecs_query_relation_targets(world, eid, world.childof_rel_id, par_ptr, 2)
    var out = par_arr[0] if cnt > 0 and ecs_is_alive(world, par_arr[0]) else INVALID_ENTITY
    keep(par_arr)
    return out


@fieldwise_init
struct _BodyIds(TrivialRegisterPassable):
    """Components that shape and turn a body, or -1."""
    var basis: Int
    var turn: Int
    var collider: Int
    var mesh: Int

    @staticmethod
    def of(world: EcsWorld) -> Self:
        return Self(
            ecs_basis_component(world),
            ecs_find_component_by_hash(world, schema_hash_of[LocalRotation]()),
            ecs_find_component_by_hash(world, schema_hash_of[Collider]()),
            ecs_find_component_by_hash(world, schema_hash_of[AuthoredMeshRef]()),
        )


def _sim_carried(world: EcsWorld, eid: UInt64) -> Bool:
    """Whether an entity hangs from one that moves."""
    var parent = _sim_parent(world, eid)
    while parent != INVALID_ENTITY:
        if ecs_get_telemetry(world, parent).has_velocity != 0:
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


def _sim_body_desc(world: EcsWorld, idx: Int, ids: _BodyIds) -> Optional[BodyDesc]:
    """The body of an entity slot: dynamic with a velocity, static with a mesh or a collider, or none."""
    var rec = world.entities()[unsafe_offset=idx]
    if not rec.is_alive() or rec.slab_ptr == 0:
        return None
    var s = rec.slab_ptr
    var r = Int(rec.row_in_slab)
    var hdr = slab_header(s)[]
    if (hdr.comp_mask & (COMP_DISABLED | COMP_PREFAB)) != 0 or not slab_has_col(hdr, COL_LOCAL_X):
        return None
    var eid = make_entity_id(UInt32(idx), world.generation_of(idx))
    var own = ecs_get_planar_fast[Collider](world, eid, ids.collider)
    if (hdr.comp_mask & (COMP_RENDER | COMP_VELOCITY)) == 0 and not own:
        return None
    if own and own.value().shape == COLLIDER_NONE:
        return None
    var pose = ecs_get_telemetry(world, eid)
    var pos = Vec3f(pose.world_x, pose.world_y, pose.world_z)
    var size = Vec3f(1.0, 1.0, 1.0)
    if slab_has_col(hdr, COL_SCALE_X):
        size = Vec3f(
            slab_col_f32(s, COL_SCALE_X)[unsafe_offset=r],
            slab_col_f32(s, COL_SCALE_Y)[unsafe_offset=r],
            slab_col_f32(s, COL_SCALE_Z)[unsafe_offset=r],
        )
    var moves = (hdr.comp_mask & COMP_VELOCITY) != 0
    if not moves and ids.basis >= 0:
        var axes = ecs_get_planar_fast[WorldBasis](world, eid, ids.basis)
        if axes:  # The size that its parents give it.
            var b = axes.value()
            size = Vec3f(Vec3f(b.xx, b.xy, b.xz).length(), Vec3f(b.yx, b.yy, b.yz).length(), Vec3f(b.zx, b.zy, b.zz).length())
    var half = Vec3f(abs(size.x), abs(size.y), abs(size.z)) * 0.5
    var look = Collider(COLLIDER_MESH, 1, 1, 1, 0.55, 0.35, 1.0) if moves else Collider(COLLIDER_MESH, 1, 1, 1, 0.7, 0.2, 0.0)
    if own:
        look = own.value()
        half = Vec3f(half.x * look.size_x, half.y * look.size_y, half.z * look.size_z)
    else:
        half = Vec3f(max(half.x, Float32(0.15)), max(half.y, Float32(0.15)), max(half.z, Float32(0.15)))
    var mesh = ecs_get_planar_fast[AuthoredMeshRef](world, eid, ids.mesh)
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
    if (pos.y <= -0.2 and not own) or _sim_carried(world, eid):
        return None
    return d


@always_inline
def _same(a: Vec3f, b: Vec3f) -> Bool:
    return a.x == b.x and a.y == b.y and a.z == b.z


def _same_build(physics: PhysicsWorld, b: Int, want: BodyDesc) -> Bool:
    """Whether a body still has the shape and the material that its entity asks for."""
    return (
        physics.u32_col(physics.off_shape)[unsafe_offset=b] == want.shape_kind
        and _same(want.half_extents, load_vec3(physics, physics.off_hx, physics.off_hy, physics.off_hz, b))
        and physics.f32_col(physics.off_friction)[unsafe_offset=b] == want.friction
        and physics.f32_col(physics.off_restitution)[unsafe_offset=b] == want.restitution
        and (want.motion_type != BODY_DYNAMIC or physics.f32_col(physics.off_inv_mass)[unsafe_offset=b] == Float32(1.0) / want.mass)
    )


def _sim_turn(world: EcsWorld, idx: Int, ids: _BodyIds) -> Quat:
    """Rotation of an entity in the world."""
    var rec = world.entities()[unsafe_offset=idx]
    var eid = make_entity_id(UInt32(idx), world.generation_of(idx))
    var own = ecs_get_planar_fast[LocalRotation](world, eid, ids.turn)
    if own and _sim_parent(world, eid) == INVALID_ENTITY:
        return Quat(own.value().x, own.value().y, own.value().z, own.value().w)
    var axes = ecs_get_planar_fast[WorldBasis](world, eid, ids.basis)
    if axes:
        var b = axes.value()
        return Quat.from_axes(Vec3f(b.xx, b.xy, b.xz), Vec3f(b.yx, b.yy, b.yz))
    if not slab_has_col(slab_header(rec.slab_ptr)[], COL_YAW):
        return Quat.identity()
    var yaw = slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)]
    return Quat.from_axis_angle(Vec3f(0.0, 1.0, 0.0), yaw)


def _sim_spawn_body(mut physics: PhysicsWorld, mut world: EcsWorld, idx: Int):
    """Adds the body of an entity slot, if it has one. A dynamic one can then turn about any axis, with its parts."""
    var ids = _BodyIds.of(world)
    var desc = _sim_body_desc(world, idx, ids)
    if not desc:
        return
    var body = physics_spawn_body(physics, desc.value())
    if body == INVALID_BODY:
        return
    physics_set_orientation(physics, body, _sim_turn(world, idx, ids))
    if desc.value().motion_type != BODY_DYNAMIC or world.free_fn_addr == 0:
        return
    # One that hangs from another body goes on showing its yaw.
    var eid = desc.value().user_entity_id
    if _sim_carried(world, eid):
        return
    var alloc_fn = Pointer(to=world.alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
    var free_fn = Pointer(to=world.free_fn_addr).unsafe_bitcast[FreePagesFn]()[]
    if ecs_turn_children(world, alloc_fn, free_fn, eid, COMP_VELOCITY):
        var up = ecs_parent_frame(world, eid).turn
        _ = ecs_set_rotation(world, alloc_fn, free_fn, eid, up.conjugate().mul(body_quat(physics, body_handle_index(body))))


def sim_build_physics(
    mut physics: PhysicsWorld, mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Bool:
    """Populates the authoritative SoA PhysicsWorld from live renderable/velocity ECS entities."""
    physics_world_destroy(physics, free_fn)
    if physics_world_init(physics, alloc_fn, max(Int(world.alive_entity_count) + 64, 256)) != 0:
        return False
    _ = physics_spawn_body(physics, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.25, 0.7))
    for idx in range(1, Int(world.next_entity_index)):
        _sim_spawn_body(physics, world, idx)
    return True


def _sim_sync_bodies(mut ecs: EcsWorld, mut physics: PhysicsWorld, scratch_ptr: UInt64, scratch_cap: UInt64):
    """Applies what the project did to its entities since the last step: removed, new, resized and moved ones.

    A child with a velocity keeps the pose of its body, which its parent also moves. The scratch buffer
    holds one bit per entity slot, and a slot beyond it gets no new body.
    """
    var ids = _BodyIds.of(ecs)
    var slots = min(Int(ecs.next_entity_index), Int(scratch_cap) * 8)
    var has_body = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(scratch_ptr))
    for i in range((slots + 7) // 8):
        has_body[unsafe_offset=i] = 0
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
        if not same or not _same_build(physics, b, want.value()):
            var vel = load_vec3(physics, physics.off_vx, physics.off_vy, physics.off_vz, b)
            var spin = load_vec3(physics, physics.off_wx, physics.off_wy, physics.off_wz, b)
            _ = physics_despawn_body(physics, body)
            if same and dynamic:  # A resize keeps the motion of the body.
                var desc = want.value()
                desc.vel = vel
                var resized = physics_spawn_body(physics, desc)
                physics_set_orientation(physics, resized, _sim_turn(ecs, idx, ids))
                physics_set_angular_velocity(physics, resized, spin)
                if idx < slots:
                    has_body[unsafe_offset=idx >> 3] |= UInt8(1) << UInt8(idx & 7)
            continue
        if idx < slots:
            has_body[unsafe_offset=idx >> 3] |= UInt8(1) << UInt8(idx & 7)
        if dynamic and _sim_parent(ecs, eid) != INVALID_ENTITY:
            # The parent moved the entity and not the body, so a body that sleeps needs its pose written again.
            var drift = want.value().pos - load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, b)
            if drift.dot(drift) > 1e-8:
                flags[unsafe_offset=b] |= BODY_FLAG_DIRTY_OUT
            continue
        if not _same(want.value().pos, load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, b)):
            physics_set_position(physics, body, want.value().pos)
        if not dynamic or ecs_get_planar_fast[LocalRotation](ecs, eid, ids.turn):
            var turn = _sim_turn(ecs, idx, ids)
            var now = body_quat(physics, b)
            # A body gets back what the core stored. Normalizing it again can change its bits.
            var q = turn if dynamic else turn.normalized()
            if q.x != now.x or q.y != now.y or q.z != now.z or q.w != now.w:
                physics_set_orientation(physics, body, turn)
    for idx in range(1, slots):
        if (has_body[unsafe_offset=idx >> 3] >> UInt8(idx & 7)) & 1 == 0:
            _sim_spawn_body(physics, ecs, idx)


def _sim_impact_material(
    ecs: EcsWorld, a: UInt64, b: UInt64, materials_published: Bool, builtin_pool: Bool
) -> Int32:
    for side in range(2):
        var eid = b if side == 0 else a
        if eid == 0 or not ecs_is_alive(ecs, eid):
            continue
        var rec = ecs.entities()[unsafe_offset=Int(entity_index(eid))]
        if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_PACKED_META):
            continue
        var slot = unpack_material_id(slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)])
        if not materials_published and (slot == 1 or slot == 2 or (slot == 9 and builtin_pool)):
            return AUDIO_MAT_METAL
        return AUDIO_MAT_STONE
    return AUDIO_MAT_STONE


def _sim_strike_new_contacts(
    ecs: EcsWorld, physics: PhysicsWorld, mut audio: MalphasAudioWorld, materials_published: Bool, builtin_pool: Bool
) -> UInt32:
    """Plays one impact per pair of bodies that began to touch in the last step."""
    var entities = physics.u64_col(physics.off_entity)
    var contacts = physics.contacts_ptr()
    var total = Int(physics.stats.contact_count)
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
        var mat = _sim_impact_material(
            ecs, entities[unsafe_offset=Int(first.body_a)], entities[unsafe_offset=Int(first.body_b)],
            materials_published, builtin_pool,
        )
        if audio_trigger_modal_impact(audio, mat, center * (Float32(1.0) / Float32(hits)), impulse) >= 0:
            triggered += 1
    return triggered


def _sim_write_pose(mut ecs: EcsWorld, eid: UInt64, pos: Vec3f, q: Quat, ids: _BodyIds):
    """Moves an entity to a world position and rotation. Without a `LocalRotation` it only takes the turn about +Y."""
    var rec = ecs.entities()[unsafe_offset=Int(entity_index(eid))]
    if rec.slab_ptr == 0:
        return
    var hdr = slab_header(rec.slab_ptr)[]
    var row = Int(rec.row_in_slab)
    if slab_has_col(hdr, COL_WORLD_X):
        slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=row] = pos.x
        slab_col_f32(rec.slab_ptr, COL_WORLD_Y)[unsafe_offset=row] = pos.y
        slab_col_f32(rec.slab_ptr, COL_WORLD_Z)[unsafe_offset=row] = pos.z
    if slab_has_col(hdr, COL_YAW):
        slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=row] = Float32(2.0) * atan2(q.y, q.w)
    var local = pos
    var own = q
    var parent = _sim_parent(ecs, eid)
    if ecs_has_component(ecs, parent, ids.basis) and ecs_has_component(ecs, eid, ids.basis):
        var up = ecs_parent_frame(ecs, eid)
        local = up.bring(pos - up.at)
        own = up.turn.conjugate().mul(q)
    elif parent != INVALID_ENTITY:
        var origin = ecs_get_telemetry(ecs, parent)
        local = pos - Vec3f(origin.world_x, origin.world_y, origin.world_z)
    var turn = ecs_get_planar_leaf_ptr(ecs, eid, ids.turn, 0)
    if turn != 0:
        var leaves = SIMD[DType.float32, 4](own.x, own.y, own.z, own.w)
        for k in range(4):
            Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(turn) + k * (Int(hdr.col_stride_64) << 6))[] = leaves[k]
    ecs_set_local_pos(ecs, eid, local.x, local.y, local.z)


def sim_step_physics_with_audio(
    mut ecs: EcsWorld,
    mut physics: PhysicsWorld,
    mut audio: MalphasAudioWorld,
    scratch_ptr: UInt64,
    scratch_cap: UInt64,
    dt_sec: Float32,
    materials_published: Bool = False,
    builtin_pool: Bool = True,
    dispatch_jobs: Optional[DispatchJobsFn] = None,
) -> UInt32:
    """Steps physics, plays an impact per new contact, and writes the poses of the awake bodies to the
    ECS. A body that falls asleep is written once more. See `_sim_sync_bodies` for the scratch buffer."""
    guard physics.storage_ptr != 0 else:
        return 0
    _sim_sync_bodies(ecs, physics, scratch_ptr, scratch_cap)
    # `physics_step` cuts longer steps, so a slow frame takes several. Time beyond the last one is dropped.
    var elapsed = min(dt_sec, Float32(MAX_FRAME_STEPS) * MAX_STEP)
    var steps = max(Int(ceil(elapsed / MAX_STEP - Float32(1e-3))), 1)
    var triggered = UInt32(0)
    for _ in range(steps):
        physics_step(physics, elapsed / Float32(steps), dispatch_jobs)
        triggered += _sim_strike_new_contacts(ecs, physics, audio, materials_published, builtin_pool)

    var flags = physics.u32_col(physics.off_flags)
    var entities = physics.u64_col(physics.off_entity)
    var ids = _BodyIds.of(ecs)
    comptime MOVED = BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_DIRTY_OUT
    for idx in range(physics.high_water):
        var flg = flags[unsafe_offset=idx]
        if (flg & MOVED) != MOVED:
            continue
        var eid = entities[unsafe_offset=idx]
        if eid != 0 and ecs_is_alive(ecs, eid):
            var pos = load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, idx)
            _sim_write_pose(ecs, eid, pos, body_quat(physics, idx), ids)
        flags[unsafe_offset=idx] = flg & ~BODY_FLAG_DIRTY_OUT
    return triggered


def sim_mark_synced_positions(mut ecs: EcsWorld, physics: PhysicsWorld):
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
            ecs_mark_position_synced(ecs, id)


def sim_bind_host_swarm_resource(mut ecs: EcsWorld, gpu_telemetry_ptr: UInt64):
    """Publishes the host MalphasSwarmTable address as a generic ECS resource for project systems."""
    var swarm_addr: UInt64 = 0
    if gpu_telemetry_ptr != 0:
        swarm_addr = Pointer[GpuTelemetry, ImmAnyOrigin](unsafe_from_address=Int(gpu_telemetry_ptr))[].swarm_table_ptr
    var rid = -1
    var slots = ecs.resources()
    for i in range(Int(ecs.resource_count)):
        var slot = slots[unsafe_offset=i]
        if slot.active != 0 and slot.type_hash == RESOURCE_HOST_SWARM_HASH:
            rid = i
            break
    if rid < 0:
        rid = ecs_register_resource(ecs, RESOURCE_HOST_SWARM_HASH, 8, 8)
    if rid >= 0:
        var val = swarm_addr
        _ = ecs_set_resource(ecs, rid, UInt64(Int(Pointer(to=val))), 8)
        keep(val)


def sim_tick_project_systems(
    mut ecs: EcsWorld, keys: InputActionMap, dt: Float32, tick_fn_addr: UInt64
) -> Int32:
    """Invokes the project's independent systems shared library tick(world, keys, dt)."""
    guard tick_fn_addr != 0 else:
        return 0
    var fn_addr = tick_fn_addr
    var tick = Pointer(to=fn_addr).unsafe_bitcast[SystemsTick]()[]
    var layout = UInt64(size_of[EcsWorld]()) << 32 | UInt64(size_of[InputActionMap]())
    var dt_bits = Pointer(to=dt).unsafe_bitcast[UInt32]()[]
    return tick(UInt64(Int(Pointer(to=ecs))), UInt64(Int(Pointer(to=keys))), dt_bits, layout)


def sim_load_mscene(
    mut ecs: EcsWorld,
    io_addr: UInt64,
    path_cstr: Pointer[UInt8, ImmAnyOrigin],
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    mut out_cam: MsceneCamera,
    mut out_sirius_flags: UInt32,
    mut out_snap_ptr: UInt64,
    mut out_snap_cap: UInt64,
    mut out_snap_len: UInt64,
) -> Int32:
    """Loads a .mscene into a fresh EcsWorld and retains a clean authored snapshot for restart."""
    guard io_addr != 0 else:
        return VFS_ERR_NULL
    var io = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(io_addr))[]
    var view = MsceneView.empty()
    var alloc_ptr: UInt64 = 0
    var alloc_bytes: UInt64 = 0
    var rc = mscene_load_io(
        io.read_file_fn, alloc_fn, free_fn, path_cstr,
        mscene_required_size(MSCENE_MAX_SCHEMAS, SIM_MAX_SNAP_BYTES), view, alloc_ptr, alloc_bytes,
    )
    guard rc == VFS_OK else:
        return rc
    if view.payload_size > SIM_MAX_SNAP_BYTES or view.payload_size == 0:
        if alloc_ptr != 0 and alloc_bytes > 0:
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(alloc_ptr)), alloc_bytes)
        return VFS_ERR_OVERFLOW

    var incoming = EcsWorld.empty()
    if scene_world_init(incoming, alloc_fn, 1, 4096, free_fn) != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(alloc_ptr)), alloc_bytes)
        return VFS_ERR_ALLOC
    _ = rhi_register_scene_components(incoming, alloc_fn, free_fn)

    if (
        not match_scene_components(incoming, view)
        or ecs_world_snapshot_load(incoming, alloc_fn, free_fn, view.payload_ptr, view.payload_size) <= 0
    ):
        ecs_world_destroy(incoming, free_fn)
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(alloc_ptr)), alloc_bytes)
        return VFS_ERR_CORRUPT

    # Retain exact authored snapshot copy for deterministic Stop/Restart.
    var copy_cap = (view.payload_size + 4095) & ~UInt64(4095)
    var copy_mem = alloc_fn(copy_cap, 64)
    if not copy_mem:
        ecs_world_destroy(incoming, free_fn)
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(alloc_ptr)), alloc_bytes)
        return VFS_ERR_ALLOC
    var src_b = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(view.payload_ptr))
    var dst_b = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(copy_mem.value()))
    for i in range(Int(view.payload_size)):
        dst_b[unsafe_offset=i] = src_b[unsafe_offset=i]

    if out_snap_ptr != 0 and out_snap_cap > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(out_snap_ptr)), out_snap_cap)
    out_snap_ptr = UInt64(Int(copy_mem.value()))
    out_snap_cap = copy_cap
    out_snap_len = view.payload_size
    out_cam = view.header.camera
    out_sirius_flags = view.header.sirius_flags

    var st = scene_state_get(incoming)
    if incoming.max_entities > 1 and incoming.entities()[unsafe_offset=1].is_alive():
        st.root_entity_id = make_entity_id(UInt32(1), incoming.generation_of(1))
    st.cam_yaw = out_cam.yaw
    st.cam_pitch = out_cam.pitch
    st.cam_dist = min(max(out_cam.dist, Float32(0.5)), CAM_DIST_MAX)
    st.cam_target_x = out_cam.target_x
    st.cam_target_y = out_cam.target_y
    st.cam_target_z = out_cam.target_z
    scene_state_set(incoming, st)
    _ = ecs_propagate_waves(incoming, True)
    ecs_mark_all_sim_dirty(incoming)

    ecs_world_destroy(ecs, free_fn)
    ecs = incoming^
    free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(alloc_ptr)), alloc_bytes)
    return VFS_OK


def sim_restart_authored(
    mut ecs: EcsWorld,
    mut physics: PhysicsWorld,
    mut audio: MalphasAudioWorld,
    snap_ptr: UInt64,
    snap_len: UInt64,
    cam: MsceneCamera,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Stops active simulation, clears all audio voices/DSP tails, and restores exact authored state."""
    guard snap_ptr != 0 and snap_len > 0 else:
        return False
    physics_world_destroy(physics, free_fn)
    audio_reset_playback(audio)

    var fresh = EcsWorld.empty()
    guard scene_world_init(fresh, alloc_fn, 1, 4096, free_fn) == 0 else:
        return False
    _ = rhi_register_scene_components(fresh, alloc_fn, free_fn)
    if ecs_world_snapshot_load(fresh, alloc_fn, free_fn, snap_ptr, snap_len) <= 0:
        ecs_world_destroy(fresh, free_fn)
        return False
    var st = scene_state_get(fresh)
    if fresh.max_entities > 1 and fresh.entities()[unsafe_offset=1].is_alive():
        st.root_entity_id = make_entity_id(UInt32(1), fresh.generation_of(1))
    st.cam_yaw = cam.yaw
    st.cam_pitch = cam.pitch
    st.cam_dist = min(max(cam.dist, Float32(0.5)), CAM_DIST_MAX)
    st.cam_target_x = cam.target_x
    st.cam_target_y = cam.target_y
    st.cam_target_z = cam.target_z
    st.sim_running = 1
    scene_state_set(fresh, st)
    _ = ecs_propagate_waves(fresh, True)
    ecs_mark_all_sim_dirty(fresh)
    ecs_world_destroy(ecs, free_fn)
    ecs = fresh^
    return sim_build_physics(physics, ecs, alloc_fn, free_fn)
