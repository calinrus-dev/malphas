"""Body lifecycle, wake-up and per-body accessors of the PhysicsWorld kept in `world_storage.mojo`."""
from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import AabbTile, Quat, aabb_overlap_tile
from .inertia import body_world_aabb_extents, compute_local_inv_inertia, world_inv_inertia_mul
from .types import (
    ALL_LAYERS, BODY_COORD_LIMIT, BODY_DYNAMIC, BODY_FLAG_ALIVE, BODY_FLAG_DIRTY_OUT, BODY_FLAG_DYNAMIC,
    BODY_FLAG_KINEMATIC, BODY_FLAG_SLEEPING, BODY_KINEMATIC, INVALID_BODY, SHAPE_BOX, SHAPE_MESH, SHAPE_PLANE,
    BodyDesc, _quat_valid, _vec3_finite, _vec3_within, body_handle_index, body_handle_make, physics_body_desc_valid,
)
from .world_storage import (
    CONTACTS_PER_BODY, MAX_PLANE_BODIES, PhysicsWorld, _clear_state_row, _next_generation, _store_vec3,
    body_inv_inertia, body_quat, layers_meet, load_vec3, physics_contact_began, physics_is_alive,
    physics_world_destroy, physics_world_init, physics_world_init_in_buffer, physics_world_required_bytes,
    physics_world_reset,
)

# Largest over smallest moment of inertia: a 1 m rod keeps its own down to 0.8 mm of half thickness.
comptime MAX_INERTIA_RATIO: Float32 = 2e5

# Bodies whose bounds come this close to a removed or moved one are woken.
comptime WAKE_MARGIN: Float32 = 0.05


@always_inline
def _refresh_body_aabb(mut world: PhysicsWorld, idx: Int):
    var sk = world.u32_col(world.off_shape)[unsafe_offset=idx]
    if sk == SHAPE_PLANE:
        return
    var ext = body_world_aabb_extents(
        sk,
        world.f32_col(world.off_hx)[unsafe_offset=idx],
        world.f32_col(world.off_hy)[unsafe_offset=idx],
        world.f32_col(world.off_hz)[unsafe_offset=idx],
        body_quat(world, idx),
    )
    var px = world.f32_col(world.off_px)[unsafe_offset=idx]
    var py = world.f32_col(world.off_py)[unsafe_offset=idx]
    var pz = world.f32_col(world.off_pz)[unsafe_offset=idx]
    world.f32_col(world.off_min_x)[unsafe_offset=idx] = px - ext.x
    world.f32_col(world.off_min_y)[unsafe_offset=idx] = py - ext.y
    world.f32_col(world.off_min_z)[unsafe_offset=idx] = pz - ext.z
    world.f32_col(world.off_max_x)[unsafe_offset=idx] = px + ext.x
    world.f32_col(world.off_max_y)[unsafe_offset=idx] = py + ext.y
    world.f32_col(world.off_max_z)[unsafe_offset=idx] = pz + ext.z


@always_inline
def even_out_inertia(inv_i: Vec3f) -> Vec3f:
    """Rounding would eat the small moments of a longer needle once it is turned."""
    var most = min(inv_i.x, min(inv_i.y, inv_i.z)) * MAX_INERTIA_RATIO
    return Vec3f(min(inv_i.x, most), min(inv_i.y, most), min(inv_i.z, most))


def physics_spawn_body(mut world: PhysicsWorld, desc: BodyDesc) -> UInt64:
    if world.storage_ptr == 0 or not physics_body_desc_valid(desc):
        return INVALID_BODY
    var idx: Int
    if world.free_count > 0:
        world.free_count -= 1
        idx = Int(world.u32_col(world.off_free_stack)[unsafe_offset=world.free_count])
    elif world.high_water < world.capacity:
        idx = world.high_water
        world.high_water += 1
    else:
        return INVALID_BODY

    if desc.shape_kind == SHAPE_PLANE and world.plane_count >= MAX_PLANE_BODIES:
        world.u32_col(world.off_free_stack)[unsafe_offset=world.free_count] = UInt32(idx)
        world.free_count += 1
        return INVALID_BODY

    var gen = world.u32_col(world.off_gen)[unsafe_offset=idx]
    var flg: UInt32 = BODY_FLAG_ALIVE
    var inv_m: Float32 = 0.0
    var inv_i = Vec3f(0.0, 0.0, 0.0)
    if desc.motion_type == BODY_DYNAMIC and desc.shape_kind != SHAPE_PLANE:
        flg |= BODY_FLAG_DYNAMIC | BODY_FLAG_DIRTY_OUT
        var m = max(desc.mass, Float32(1e-4))
        inv_m = Float32(1.0) / m
        inv_i = compute_local_inv_inertia(desc.shape_kind, desc.half_extents.x, desc.half_extents.y, desc.half_extents.z, m)
        inv_i = even_out_inertia(inv_i)
    elif desc.motion_type == BODY_KINEMATIC:
        flg |= BODY_FLAG_KINEMATIC

    world.f32_col(world.off_px)[unsafe_offset=idx] = desc.pos.x
    world.f32_col(world.off_py)[unsafe_offset=idx] = desc.pos.y
    world.f32_col(world.off_pz)[unsafe_offset=idx] = desc.pos.z
    world.f32_col(world.off_qx)[unsafe_offset=idx] = 0.0
    world.f32_col(world.off_qy)[unsafe_offset=idx] = 0.0
    world.f32_col(world.off_qz)[unsafe_offset=idx] = 0.0
    world.f32_col(world.off_qw)[unsafe_offset=idx] = 1.0
    var still = Vec3f(0.0, 0.0, 0.0)
    var vel = desc.vel if (flg & (BODY_FLAG_DYNAMIC | BODY_FLAG_KINEMATIC)) != 0 else still
    _store_vec3(world, idx, world.off_vx, world.off_vy, world.off_vz, vel)
    _store_vec3(world, idx, world.off_wx, world.off_wy, world.off_wz, still)
    var half = desc.half_extents.normalized() if desc.shape_kind == SHAPE_PLANE else desc.half_extents
    _store_vec3(world, idx, world.off_hx, world.off_hy, world.off_hz, half)
    world.f32_col(world.off_inner)[unsafe_offset=idx] = (
        Float32(1e30) if desc.shape_kind == SHAPE_PLANE
        else (min(half.x, min(half.y, half.z)) if desc.shape_kind == SHAPE_BOX else half.x)
    )
    world.f32_col(world.off_inv_mass)[unsafe_offset=idx] = inv_m
    world.f32_col(world.off_inv_ix)[unsafe_offset=idx] = inv_i.x
    world.f32_col(world.off_inv_iy)[unsafe_offset=idx] = inv_i.y
    world.f32_col(world.off_inv_iz)[unsafe_offset=idx] = inv_i.z
    world.f32_col(world.off_restitution)[unsafe_offset=idx] = min(max(desc.restitution, Float32(0.0)), Float32(1.0))
    world.f32_col(world.off_friction)[unsafe_offset=idx] = max(desc.friction, Float32(0.0))
    world.f32_col(world.off_lin_damp)[unsafe_offset=idx] = max(desc.linear_damping, Float32(0.0))
    world.f32_col(world.off_ang_damp)[unsafe_offset=idx] = max(desc.angular_damping, Float32(0.0))
    world.f32_col(world.off_sleep_timer)[unsafe_offset=idx] = 0.0
    world.u32_col(world.off_flags)[unsafe_offset=idx] = flg
    world.u32_col(world.off_layers)[unsafe_offset=idx] = 1
    world.u32_col(world.off_mask)[unsafe_offset=idx] = ALL_LAYERS
    world.u32_col(world.off_shape)[unsafe_offset=idx] = desc.shape_kind
    world.u64_col(world.off_entity)[unsafe_offset=idx] = desc.user_entity_id
    _clear_state_row(world, idx)
    _refresh_body_aabb(world, idx)
    if (flg & BODY_FLAG_DYNAMIC) == 0:
        _wake_neighbors(world, idx)  # A dynamic body wakes what it touches in the next step

    if desc.shape_kind == SHAPE_PLANE:
        world.u32_col(world.off_planes)[unsafe_offset=world.plane_count] = UInt32(idx)
        world.plane_count += 1

    world.body_count += 1
    return body_handle_make(UInt32(idx), gen)


def physics_despawn_body(mut world: PhysicsWorld, handle: UInt64) -> Bool:
    """Removes a body and wakes its island and whatever rested on it."""
    if not physics_is_alive(world, handle):
        return False
    var idx = body_handle_index(handle)
    _wake_index(world, idx)
    _wake_neighbors(world, idx)
    if world.u32_col(world.off_shape)[unsafe_offset=idx] == SHAPE_PLANE:
        var planes = world.u32_col(world.off_planes)
        for p in range(world.plane_count):
            if Int(planes[unsafe_offset=p]) == idx:
                world.plane_count -= 1
                planes[unsafe_offset=p] = planes[unsafe_offset=world.plane_count]
                break
    elif world.u32_col(world.off_shape)[unsafe_offset=idx] == SHAPE_MESH:
        world.mesh_count -= 1
    world.u32_col(world.off_flags)[unsafe_offset=idx] = 0
    var gen = world.u32_col(world.off_gen)
    gen[unsafe_offset=idx] = _next_generation(gen[unsafe_offset=idx])
    world.u32_col(world.off_free_stack)[unsafe_offset=world.free_count] = UInt32(idx)
    world.free_count += 1
    world.body_count -= 1
    return True


def _wake_index(mut world: PhysicsWorld, idx: Int):
    """Restarts the sleep timer of a dynamic body and wakes the island it fell asleep with."""
    var flags = world.u32_col(world.off_flags)
    var timer = world.f32_col(world.off_sleep_timer)
    var f = flags[unsafe_offset=idx]
    if (f & BODY_FLAG_DYNAMIC) == 0:
        return
    timer[unsafe_offset=idx] = 0.0
    if (f & BODY_FLAG_SLEEPING) == 0:
        return
    var island = world.u32_col(world.arrays.island)
    var root = island[unsafe_offset=idx]
    for i in range(world.high_water):
        if (flags[unsafe_offset=i] & BODY_FLAG_SLEEPING) != 0 and island[unsafe_offset=i] == root:
            flags[unsafe_offset=i] &= ~BODY_FLAG_SLEEPING
            timer[unsafe_offset=i] = 0.0
    world.arrays.thaw = True


@always_inline
def body_bounds_tile(world: PhysicsWorld, i: Int) -> AabbTile:
    return AabbTile(
        world.f32_col(world.off_min_x).unsafe_load[width=TILE_WIDTH](i),
        world.f32_col(world.off_min_y).unsafe_load[width=TILE_WIDTH](i),
        world.f32_col(world.off_min_z).unsafe_load[width=TILE_WIDTH](i),
        world.f32_col(world.off_max_x).unsafe_load[width=TILE_WIDTH](i),
        world.f32_col(world.off_max_y).unsafe_load[width=TILE_WIDTH](i),
        world.f32_col(world.off_max_z).unsafe_load[width=TILE_WIDTH](i),
    )


def _wake_neighbors(mut world: PhysicsWorld, idx: Int):
    """Wakes the sleeping bodies next to a body that is about to move, change or disappear."""
    if world.stats.sleeping_count == 0:
        return
    var flags = world.u32_col(world.off_flags)
    var everywhere = world.u32_col(world.off_shape)[unsafe_offset=idx] == SHAPE_PLANE
    var m = WAKE_MARGIN
    var near = AabbTile(
        TileF32(world.f32_col(world.off_min_x)[unsafe_offset=idx] - m),
        TileF32(world.f32_col(world.off_min_y)[unsafe_offset=idx] - m),
        TileF32(world.f32_col(world.off_min_z)[unsafe_offset=idx] - m),
        TileF32(world.f32_col(world.off_max_x)[unsafe_offset=idx] + m),
        TileF32(world.f32_col(world.off_max_y)[unsafe_offset=idx] + m),
        TileF32(world.f32_col(world.off_max_z)[unsafe_offset=idx] + m),
    )
    for i in range(0, world.high_water, TILE_WIDTH):
        var asleep = (flags.unsafe_load[width=TILE_WIDTH](i) & BODY_FLAG_SLEEPING).ne(0)
        if not asleep.reduce_or():
            continue
        var hit = asleep if everywhere else (asleep & aabb_overlap_tile(near, body_bounds_tile(world, i)))
        for k in range(TILE_WIDTH):
            if hit[k]:
                _wake_index(world, i + k)


def physics_wake_body(mut world: PhysicsWorld, handle: UInt64):
    """Wakes a body together with its island."""
    if physics_is_alive(world, handle):
        _wake_index(world, body_handle_index(handle))


def physics_set_position(mut world: PhysicsWorld, handle: UInt64, pos: Vec3f):
    """Teleports a body within BODY_COORD_LIMIT, like a spawn; other positions are ignored.

    A kinematic body pushes others only through its velocity.
    """
    if not physics_is_alive(world, handle) or not _vec3_within(pos, BODY_COORD_LIMIT):
        return
    var idx = body_handle_index(handle)
    _wake_neighbors(world, idx)
    world.f32_col(world.off_px)[unsafe_offset=idx] = pos.x
    world.f32_col(world.off_py)[unsafe_offset=idx] = pos.y
    world.f32_col(world.off_pz)[unsafe_offset=idx] = pos.z
    _refresh_body_aabb(world, idx)
    _wake_neighbors(world, idx)
    _wake_index(world, idx)


def physics_get_orientation(world: PhysicsWorld, handle: UInt64) -> Quat:
    if not physics_is_alive(world, handle):
        return Quat.identity()
    return body_quat(world, body_handle_index(handle))


def physics_set_orientation(mut world: PhysicsWorld, handle: UInt64, q: Quat):
    if not physics_is_alive(world, handle) or not _quat_valid(q.x, q.y, q.z, q.w):
        return
    var idx = body_handle_index(handle)
    _wake_neighbors(world, idx)
    var qn = q.normalized()
    world.f32_col(world.off_qx)[unsafe_offset=idx] = qn.x
    world.f32_col(world.off_qy)[unsafe_offset=idx] = qn.y
    world.f32_col(world.off_qz)[unsafe_offset=idx] = qn.z
    world.f32_col(world.off_qw)[unsafe_offset=idx] = qn.w
    _refresh_body_aabb(world, idx)
    _wake_neighbors(world, idx)
    _wake_index(world, idx)


def _has_velocity(world: PhysicsWorld, handle: UInt64) -> Bool:
    """A live dynamic or kinematic body. Static ones never move."""
    if not physics_is_alive(world, handle):
        return False
    var flags = world.u32_col(world.off_flags)[unsafe_offset=body_handle_index(handle)]
    return (flags & (BODY_FLAG_DYNAMIC | BODY_FLAG_KINEMATIC)) != 0


def physics_get_angular_velocity(world: PhysicsWorld, handle: UInt64) -> Vec3f:
    if not physics_is_alive(world, handle):
        return Vec3f(0.0, 0.0, 0.0)
    var idx = body_handle_index(handle)
    return Vec3f(
        world.f32_col(world.off_wx)[unsafe_offset=idx],
        world.f32_col(world.off_wy)[unsafe_offset=idx],
        world.f32_col(world.off_wz)[unsafe_offset=idx],
    )


def physics_set_angular_velocity(mut world: PhysicsWorld, handle: UInt64, ang_vel: Vec3f):
    if not _has_velocity(world, handle) or not _vec3_finite(ang_vel):
        return
    var idx = body_handle_index(handle)
    _store_vec3(world, idx, world.off_wx, world.off_wy, world.off_wz, ang_vel)
    _wake_index(world, idx)


def physics_apply_angular_impulse(mut world: PhysicsWorld, handle: UInt64, ang_impulse: Vec3f):
    if not physics_is_alive(world, handle) or not _vec3_finite(ang_impulse):
        return
    var idx = body_handle_index(handle)
    var inv_i = body_inv_inertia(world, idx)
    if inv_i.x <= Float32(0.0) and inv_i.y <= Float32(0.0) and inv_i.z <= Float32(0.0):
        return
    var dw = world_inv_inertia_mul(body_quat(world, idx), inv_i, ang_impulse)
    world.f32_col(world.off_wx)[unsafe_offset=idx] += dw.x
    world.f32_col(world.off_wy)[unsafe_offset=idx] += dw.y
    world.f32_col(world.off_wz)[unsafe_offset=idx] += dw.z
    _wake_index(world, idx)


def physics_apply_impulse_at_point(
    mut world: PhysicsWorld,
    handle: UInt64,
    impulse: Vec3f,
    world_point: Vec3f,
):
    if not physics_is_alive(world, handle) or not (_vec3_finite(impulse) and _vec3_finite(world_point)):
        return
    var idx = body_handle_index(handle)
    var im = world.f32_col(world.off_inv_mass)[unsafe_offset=idx]
    if im <= Float32(0.0):
        return
    world.f32_col(world.off_vx)[unsafe_offset=idx] += impulse.x * im
    world.f32_col(world.off_vy)[unsafe_offset=idx] += impulse.y * im
    world.f32_col(world.off_vz)[unsafe_offset=idx] += impulse.z * im
    var pos = Vec3f(
        world.f32_col(world.off_px)[unsafe_offset=idx],
        world.f32_col(world.off_py)[unsafe_offset=idx],
        world.f32_col(world.off_pz)[unsafe_offset=idx],
    )
    var r = world_point - pos
    var torque_imp = r.cross(impulse)
    var dw = world_inv_inertia_mul(body_quat(world, idx), body_inv_inertia(world, idx), torque_imp)
    world.f32_col(world.off_wx)[unsafe_offset=idx] += dw.x
    world.f32_col(world.off_wy)[unsafe_offset=idx] += dw.y
    world.f32_col(world.off_wz)[unsafe_offset=idx] += dw.z
    _wake_index(world, idx)


def physics_set_velocity(mut world: PhysicsWorld, handle: UInt64, vel: Vec3f):
    if not _has_velocity(world, handle) or not _vec3_finite(vel):
        return
    var idx = body_handle_index(handle)
    _store_vec3(world, idx, world.off_vx, world.off_vy, world.off_vz, vel)
    _wake_index(world, idx)


def physics_apply_impulse(mut world: PhysicsWorld, handle: UInt64, impulse: Vec3f):
    if not physics_is_alive(world, handle) or not _vec3_finite(impulse):
        return
    var idx = body_handle_index(handle)
    var im = world.f32_col(world.off_inv_mass)[unsafe_offset=idx]
    if im <= 0.0:
        return
    world.f32_col(world.off_vx)[unsafe_offset=idx] += impulse.x * im
    world.f32_col(world.off_vy)[unsafe_offset=idx] += impulse.y * im
    world.f32_col(world.off_vz)[unsafe_offset=idx] += impulse.z * im
    _wake_index(world, idx)


def physics_get_position(world: PhysicsWorld, handle: UInt64) -> Vec3f:
    if not physics_is_alive(world, handle):
        return Vec3f(0.0, 0.0, 0.0)
    var idx = body_handle_index(handle)
    return Vec3f(
        world.f32_col(world.off_px)[unsafe_offset=idx],
        world.f32_col(world.off_py)[unsafe_offset=idx],
        world.f32_col(world.off_pz)[unsafe_offset=idx],
    )


def physics_get_velocity(world: PhysicsWorld, handle: UInt64) -> Vec3f:
    if not physics_is_alive(world, handle):
        return Vec3f(0.0, 0.0, 0.0)
    var idx = body_handle_index(handle)
    return Vec3f(
        world.f32_col(world.off_vx)[unsafe_offset=idx],
        world.f32_col(world.off_vy)[unsafe_offset=idx],
        world.f32_col(world.off_vz)[unsafe_offset=idx],
    )


def physics_set_layers(mut world: PhysicsWorld, handle: UInt64, layers: UInt32, mask: UInt32) -> Bool:
    """Puts a body in the layers whose bits are set in `layers` and lets it touch those of `mask`.

    Two bodies touch if each is in a layer of the other's mask. A body starts in layer 1 and touches
    all. A change wakes the body and the ones next to it, which gain or lose a support.
    """
    if not physics_is_alive(world, handle):
        return False
    var idx = body_handle_index(handle)
    ref old_layers = world.u32_col(world.off_layers)[unsafe_offset=idx]
    ref old_mask = world.u32_col(world.off_mask)[unsafe_offset=idx]
    if layers != old_layers or mask != old_mask:
        old_layers = layers
        old_mask = mask
        _wake_neighbors(world, idx)
        _wake_index(world, idx)
    return True


def physics_is_sleeping(world: PhysicsWorld, handle: UInt64) -> Bool:
    if not physics_is_alive(world, handle):
        return False
    var idx = body_handle_index(handle)
    return (world.u32_col(world.off_flags)[unsafe_offset=idx] & BODY_FLAG_SLEEPING) != 0
