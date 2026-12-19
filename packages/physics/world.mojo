"""64B-aligned Planar SoA PhysicsWorld storage, lifecycle, and zero-write sleeping ECS sync."""
from std.memory import OpaquePointer

from std.math import floor
from std.sys import size_of
from math.vec import TILE_WIDTH, Vec3f
from .types import (
    BODY_DYNAMIC,
    BODY_FLAG_ALIVE,
    BODY_FLAG_DIRTY_OUT,
    BODY_FLAG_DYNAMIC,
    BODY_FLAG_KINEMATIC,
    BODY_FLAG_SLEEPING,
    BODY_KINEMATIC,
    HASH_TABLE_MASK,
    HASH_TABLE_SIZE,
    INVALID_BODY,
    SHAPE_BOX,
    SHAPE_CAPSULE,
    SHAPE_PLANE,
    SHAPE_SPHERE,
    BodyDesc,
    ContactManifold,
    PhysicsAllocFn,
    PhysicsFreeFn,
    PhysicsStats,
    body_handle_gen,
    body_handle_index,
    body_handle_make,
)

comptime MAX_PLANE_BODIES: Int = 32
comptime BROADPHASE_NODE_MULT: Int = 8  # Up to 8 spatial cells per body on average


def _align64(v: Int) -> Int:
    return (v + 63) & ~63


def _round_tile(v: Int) -> Int:
    var rem = v % TILE_WIDTH
    return v if rem == 0 else v + (TILE_WIDTH - rem)


struct PhysicsWorld(Copyable, Movable):
    """Freestanding 64B-aligned Planar SoA rigid-body simulation world (0 heap allocs per step)."""

    var storage_ptr: Int
    var storage_bytes: UInt64
    var capacity: Int
    var high_water: Int
    var body_count: Int
    var free_count: Int
    var plane_count: Int
    var contact_cap: Int
    var hash_node_cap: Int

    var gravity_x: Float32
    var gravity_y: Float32
    var gravity_z: Float32
    var cell_size: Float32
    var inv_cell_size: Float32
    var solver_iterations: Int
    var sleep_lin_vel2: Float32
    var sleep_ang_vel2: Float32
    var sleep_delay_sec: Float32

    # 64B-aligned SoA column addresses inside storage_ptr
    var off_px: Int
    var off_py: Int
    var off_pz: Int
    var off_qx: Int
    var off_qy: Int
    var off_qz: Int
    var off_qw: Int
    var off_vx: Int
    var off_vy: Int
    var off_vz: Int
    var off_wx: Int
    var off_wy: Int
    var off_wz: Int
    var off_hx: Int
    var off_hy: Int
    var off_hz: Int
    var off_inv_mass: Int
    var off_inv_inertia: Int
    var off_restitution: Int
    var off_friction: Int
    var off_lin_damp: Int
    var off_ang_damp: Int
    var off_sleep_timer: Int
    var off_min_x: Int
    var off_min_y: Int
    var off_min_z: Int
    var off_max_x: Int
    var off_max_y: Int
    var off_max_z: Int
    var off_flags: Int
    var off_shape: Int
    var off_gen: Int
    var off_entity: Int
    var off_free_stack: Int
    var off_planes: Int
    var off_contacts: Int
    var off_hash_head: Int
    var off_hash_next: Int
    var off_hash_body: Int
    var off_pair_stamp: Int
    var stats: PhysicsStats

    @staticmethod
    def empty() -> Self:
        return Self(
            0, 0, 0, 0, 0, 0, 0, 0, 0,
            0.0, -9.81, 0.0, 2.0, 0.5, 6, 0.0025, 0.0025, 0.45,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0,
            PhysicsStats(0, 0, 0, 0, 0, 0),
        )

    def __init__(
        out self,
        storage_ptr: Int,
        storage_bytes: UInt64,
        capacity: Int,
        high_water: Int,
        body_count: Int,
        free_count: Int,
        plane_count: Int,
        contact_cap: Int,
        hash_node_cap: Int,
        gravity_x: Float32,
        gravity_y: Float32,
        gravity_z: Float32,
        cell_size: Float32,
        inv_cell_size: Float32,
        solver_iterations: Int,
        sleep_lin_vel2: Float32,
        sleep_ang_vel2: Float32,
        sleep_delay_sec: Float32,
        off_px: Int,
        off_py: Int,
        off_pz: Int,
        off_qx: Int,
        off_qy: Int,
        off_qz: Int,
        off_qw: Int,
        off_vx: Int,
        off_vy: Int,
        off_vz: Int,
        off_wx: Int,
        off_wy: Int,
        off_wz: Int,
        off_hx: Int,
        off_hy: Int,
        off_hz: Int,
        off_inv_mass: Int,
        off_inv_inertia: Int,
        off_restitution: Int,
        off_friction: Int,
        off_lin_damp: Int,
        off_ang_damp: Int,
        off_sleep_timer: Int,
        off_min_x: Int,
        off_min_y: Int,
        off_min_z: Int,
        off_max_x: Int,
        off_max_y: Int,
        off_max_z: Int,
        off_flags: Int,
        off_shape: Int,
        off_gen: Int,
        off_entity: Int,
        off_free_stack: Int,
        off_planes: Int,
        off_contacts: Int,
        off_hash_head: Int,
        off_hash_next: Int,
        off_hash_body: Int,
        off_pair_stamp: Int,
        stats: PhysicsStats,
    ):
        self.storage_ptr = storage_ptr
        self.storage_bytes = storage_bytes
        self.capacity = capacity
        self.high_water = high_water
        self.body_count = body_count
        self.free_count = free_count
        self.plane_count = plane_count
        self.contact_cap = contact_cap
        self.hash_node_cap = hash_node_cap
        self.gravity_x = gravity_x
        self.gravity_y = gravity_y
        self.gravity_z = gravity_z
        self.cell_size = cell_size
        self.inv_cell_size = inv_cell_size
        self.solver_iterations = solver_iterations
        self.sleep_lin_vel2 = sleep_lin_vel2
        self.sleep_ang_vel2 = sleep_ang_vel2
        self.sleep_delay_sec = sleep_delay_sec
        self.off_px = off_px
        self.off_py = off_py
        self.off_pz = off_pz
        self.off_qx = off_qx
        self.off_qy = off_qy
        self.off_qz = off_qz
        self.off_qw = off_qw
        self.off_vx = off_vx
        self.off_vy = off_vy
        self.off_vz = off_vz
        self.off_wx = off_wx
        self.off_wy = off_wy
        self.off_wz = off_wz
        self.off_hx = off_hx
        self.off_hy = off_hy
        self.off_hz = off_hz
        self.off_inv_mass = off_inv_mass
        self.off_inv_inertia = off_inv_inertia
        self.off_restitution = off_restitution
        self.off_friction = off_friction
        self.off_lin_damp = off_lin_damp
        self.off_ang_damp = off_ang_damp
        self.off_sleep_timer = off_sleep_timer
        self.off_min_x = off_min_x
        self.off_min_y = off_min_y
        self.off_min_z = off_min_z
        self.off_max_x = off_max_x
        self.off_max_y = off_max_y
        self.off_max_z = off_max_z
        self.off_flags = off_flags
        self.off_shape = off_shape
        self.off_gen = off_gen
        self.off_entity = off_entity
        self.off_free_stack = off_free_stack
        self.off_planes = off_planes
        self.off_contacts = off_contacts
        self.off_hash_head = off_hash_head
        self.off_hash_next = off_hash_next
        self.off_hash_body = off_hash_body
        self.off_pair_stamp = off_pair_stamp
        self.stats = stats

    def f32_col(self, off: Int) -> Pointer[Float32, MutUntrackedOrigin]:
        return Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=self.storage_ptr + off)

    def u32_col(self, off: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
        return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=self.storage_ptr + off)

    def i32_col(self, off: Int) -> Pointer[Int32, MutUntrackedOrigin]:
        return Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=self.storage_ptr + off)

    def u64_col(self, off: Int) -> Pointer[UInt64, MutUntrackedOrigin]:
        return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=self.storage_ptr + off)

    def contacts_ptr(self) -> Pointer[ContactManifold, MutUntrackedOrigin]:
        return Pointer[ContactManifold, MutUntrackedOrigin](unsafe_from_address=self.storage_ptr + self.off_contacts)

    @always_inline
    def _grid_bounds(self, idx: Int) -> Tuple[Int, Int, Int, Int, Int, Int]:
        var inv = self.inv_cell_size
        return (
            Int(floor(self.f32_col(self.off_min_x)[unsafe_offset=idx] * inv)),
            Int(floor(self.f32_col(self.off_min_y)[unsafe_offset=idx] * inv)),
            Int(floor(self.f32_col(self.off_min_z)[unsafe_offset=idx] * inv)),
            Int(floor(self.f32_col(self.off_max_x)[unsafe_offset=idx] * inv)),
            Int(floor(self.f32_col(self.off_max_y)[unsafe_offset=idx] * inv)),
            Int(floor(self.f32_col(self.off_max_z)[unsafe_offset=idx] * inv)),
        )


def _cell_hash(cx: Int, cy: Int, cz: Int) -> Int:
    var h = UInt32(cx) * 73856093 ^ UInt32(cy) * 19349663 ^ UInt32(cz) * 83492791
    return Int(h) & HASH_TABLE_MASK


def _build_spatial_hash(world: PhysicsWorld) -> Int:
    """Insert complete bounds or link the whole body into an ordered overflow list."""
    var hash_head = world.i32_col(world.off_hash_head)
    var hash_next = world.i32_col(world.off_hash_next)
    var hash_body = world.u32_col(world.off_hash_body)
    var pair_stamp = world.u32_col(world.off_pair_stamp)
    var flags = world.u32_col(world.off_flags)
    var shape = world.u32_col(world.off_shape)
    for b in range(HASH_TABLE_SIZE):
        hash_head[unsafe_offset=b] = -1

    var n = world.high_water
    var first = n
    var last = n
    var node_count = 0
    for idx in range(n):
        if (flags[unsafe_offset=idx] & BODY_FLAG_ALIVE) == 0 or shape[unsafe_offset=idx] == SHAPE_PLANE:
            continue
        var x0, y0, z0, x1, y1, z1 = world._grid_bounds(idx)
        var dx = x1 - x0 + 1
        var dy = y1 - y0 + 1
        var dz = z1 - z0 + 1
        if dx > 4 or dy > 4 or dz > 4 or dx * dy * dz > world.hash_node_cap - node_count:
            # Bodies outside the grid need no hash deduplication. Reuse their
            # stamp slots as next indices, even when all hash nodes are full.
            if first == n:
                first = idx
            else:
                pair_stamp[unsafe_offset=last] = UInt32(idx)
            pair_stamp[unsafe_offset=idx] = UInt32(n)
            last = idx
            continue
        pair_stamp[unsafe_offset=idx] = 0
        for cy in range(y0, y1 + 1):
            for cz in range(z0, z1 + 1):
                for cx in range(x0, x1 + 1):
                    var bucket = _cell_hash(cx, cy, cz)
                    hash_body[unsafe_offset=node_count] = UInt32(idx)
                    hash_next[unsafe_offset=node_count] = hash_head[unsafe_offset=bucket]
                    hash_head[unsafe_offset=bucket] = Int32(node_count)
                    node_count += 1
    return first


def physics_world_required_bytes(max_bodies: Int = 16384) -> UInt64:
    """Returns exact 4K-aligned backing bytes required for `physics_world_init_in_buffer`."""
    var cap = _round_tile(max(max_bodies, 64))
    var contact_cap = max(cap * 4, 256)
    var hash_node_cap = max(cap * BROADPHASE_NODE_MULT, 1024)
    var f32_bytes = _align64(cap * 4)
    var u32_bytes = _align64(cap * 4)
    var u64_bytes = _align64(cap * 8)
    var cur = f32_bytes * 29 + u32_bytes * 5 + u64_bytes
    cur += _align64(MAX_PLANE_BODIES * 4)
    cur += _align64(contact_cap * size_of[ContactManifold]())
    cur += _align64(HASH_TABLE_SIZE * 4)
    cur += _align64(hash_node_cap * 4) * 2
    return UInt64((cur + 64 + 4095) & ~4095)


def physics_world_init_in_buffer(
    mut world: PhysicsWorld,
    base_addr: Int,
    byte_len: UInt64,
    max_bodies: Int = 16384,
    cell_size: Float32 = 2.0,
) -> Int32:
    """Initializes a Planar SoA PhysicsWorld inside a caller-owned buffer (e.g. `List[UInt8]`, zero FFI)."""
    var req = physics_world_required_bytes(max_bodies)
    if base_addr == 0 or byte_len < req:
        return -1
    var aligned = (base_addr + 63) & ~63
    var cap = _round_tile(max(max_bodies, 64))
    var contact_cap = max(cap * 4, 256)
    var hash_node_cap = max(cap * BROADPHASE_NODE_MULT, 1024)
    var f32_bytes = _align64(cap * 4)
    var u32_bytes = _align64(cap * 4)
    var u64_bytes = _align64(cap * 8)

    var cur = 0
    world = PhysicsWorld.empty()
    world.capacity = cap
    world.contact_cap = contact_cap
    world.hash_node_cap = hash_node_cap
    world.cell_size = max(cell_size, Float32(0.25))
    world.inv_cell_size = Float32(1.0) / world.cell_size

    world.off_px = cur; cur += f32_bytes
    world.off_py = cur; cur += f32_bytes
    world.off_pz = cur; cur += f32_bytes
    world.off_qx = cur; cur += f32_bytes
    world.off_qy = cur; cur += f32_bytes
    world.off_qz = cur; cur += f32_bytes
    world.off_qw = cur; cur += f32_bytes
    world.off_vx = cur; cur += f32_bytes
    world.off_vy = cur; cur += f32_bytes
    world.off_vz = cur; cur += f32_bytes
    world.off_wx = cur; cur += f32_bytes
    world.off_wy = cur; cur += f32_bytes
    world.off_wz = cur; cur += f32_bytes
    world.off_hx = cur; cur += f32_bytes
    world.off_hy = cur; cur += f32_bytes
    world.off_hz = cur; cur += f32_bytes
    world.off_inv_mass = cur; cur += f32_bytes
    world.off_inv_inertia = cur; cur += f32_bytes
    world.off_restitution = cur; cur += f32_bytes
    world.off_friction = cur; cur += f32_bytes
    world.off_lin_damp = cur; cur += f32_bytes
    world.off_ang_damp = cur; cur += f32_bytes
    world.off_sleep_timer = cur; cur += f32_bytes
    world.off_min_x = cur; cur += f32_bytes
    world.off_min_y = cur; cur += f32_bytes
    world.off_min_z = cur; cur += f32_bytes
    world.off_max_x = cur; cur += f32_bytes
    world.off_max_y = cur; cur += f32_bytes
    world.off_max_z = cur; cur += f32_bytes
    world.off_flags = cur; cur += u32_bytes
    world.off_shape = cur; cur += u32_bytes
    world.off_gen = cur; cur += u32_bytes
    world.off_entity = cur; cur += u64_bytes
    world.off_free_stack = cur; cur += u32_bytes
    world.off_planes = cur; cur += _align64(MAX_PLANE_BODIES * 4)
    world.off_contacts = cur; cur += _align64(contact_cap * size_of[ContactManifold]())
    world.off_hash_head = cur; cur += _align64(HASH_TABLE_SIZE * 4)
    world.off_hash_next = cur; cur += _align64(hash_node_cap * 4)
    world.off_hash_body = cur; cur += _align64(hash_node_cap * 4)
    world.off_pair_stamp = cur; cur += u32_bytes

    world.storage_ptr = aligned
    world.storage_bytes = req
    physics_world_reset(world)
    return 0


def physics_world_init(
    mut world: PhysicsWorld,
    alloc_fn: PhysicsAllocFn,
    max_bodies: Int = 16384,
    cell_size: Float32 = 2.0,
) -> Int32:
    """Allocates a single 64B-aligned Planar SoA backing slab for `max_bodies`."""
    var total_bytes = physics_world_required_bytes(max_bodies)
    var mem = alloc_fn(total_bytes, 64)
    if not mem:
        return -1
    var rc = physics_world_init_in_buffer(world, Int(mem.value()), total_bytes + 64, max_bodies, cell_size)
    world.storage_ptr = Int(mem.value())
    world.storage_bytes = total_bytes
    return rc


def physics_world_destroy(mut world: PhysicsWorld, free_fn: PhysicsFreeFn):
    if world.storage_ptr != 0 and world.storage_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=world.storage_ptr), world.storage_bytes)
    world = PhysicsWorld.empty()


def physics_world_reset(mut world: PhysicsWorld):
    if world.storage_ptr == 0:
        return
    var flags = world.u32_col(world.off_flags)
    var gen = world.u32_col(world.off_gen)
    var stamp = world.u32_col(world.off_pair_stamp)
    for i in range(world.capacity):
        flags[unsafe_offset=i] = 0
        gen[unsafe_offset=i] = 1
        stamp[unsafe_offset=i] = 0
    world.high_water = 0
    world.body_count = 0
    world.free_count = 0
    world.plane_count = 0
    world.stats = PhysicsStats(0, 0, 0, 0, 0, 0)


def physics_is_alive(world: PhysicsWorld, handle: UInt64) -> Bool:
    if world.storage_ptr == 0 or handle == INVALID_BODY:
        return False
    var idx = body_handle_index(handle)
    if idx < 0 or idx >= world.high_water:
        return False
    var flags = world.u32_col(world.off_flags)[unsafe_offset=idx]
    if (flags & BODY_FLAG_ALIVE) == 0:
        return False
    return world.u32_col(world.off_gen)[unsafe_offset=idx] == body_handle_gen(handle)


def _compute_inv_inertia(shape: UInt32, hx: Float32, hy: Float32, hz: Float32, mass: Float32) -> Float32:
    if mass <= 1e-6:
        return 0.0
    var inertia: Float32
    if shape == SHAPE_SPHERE:
        inertia = Float32(0.4) * mass * max(hx * hx, Float32(1e-4))
    elif shape == SHAPE_CAPSULE:
        var r2 = max(hx * hx, Float32(1e-4))
        var h2 = (hy * 2.0) * (hy * 2.0)
        inertia = mass * (Float32(0.25) * r2 + Float32(0.0833333) * h2)
    else:
        var sx = max(hx * 2.0, Float32(0.05))
        var sy = max(hy * 2.0, Float32(0.05))
        var sz = max(hz * 2.0, Float32(0.05))
        inertia = Float32(0.0833333) * mass * (sx * sx + sy * sy + sz * sz) * Float32(0.6666667)
    return Float32(1.0) / max(inertia, Float32(1e-5))


def physics_spawn_body(mut world: PhysicsWorld, desc: BodyDesc) -> UInt64:
    if world.storage_ptr == 0:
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
    if gen == 0:
        gen = 1
        world.u32_col(world.off_gen)[unsafe_offset=idx] = gen

    var flg: UInt32 = BODY_FLAG_ALIVE
    var inv_m: Float32 = 0.0
    var inv_i: Float32 = 0.0
    if desc.motion_type == BODY_DYNAMIC and desc.shape_kind != SHAPE_PLANE:
        flg |= BODY_FLAG_DYNAMIC | BODY_FLAG_DIRTY_OUT
        var m = max(desc.mass, Float32(1e-4))
        inv_m = Float32(1.0) / m
        inv_i = _compute_inv_inertia(desc.shape_kind, desc.half_extents.x, desc.half_extents.y, desc.half_extents.z, m)
    elif desc.motion_type == BODY_KINEMATIC:
        flg |= BODY_FLAG_KINEMATIC

    world.f32_col(world.off_px)[unsafe_offset=idx] = desc.pos.x
    world.f32_col(world.off_py)[unsafe_offset=idx] = desc.pos.y
    world.f32_col(world.off_pz)[unsafe_offset=idx] = desc.pos.z
    world.f32_col(world.off_qx)[unsafe_offset=idx] = 0.0
    world.f32_col(world.off_qy)[unsafe_offset=idx] = 0.0
    world.f32_col(world.off_qz)[unsafe_offset=idx] = 0.0
    world.f32_col(world.off_qw)[unsafe_offset=idx] = 1.0
    world.f32_col(world.off_vx)[unsafe_offset=idx] = desc.vel.x
    world.f32_col(world.off_vy)[unsafe_offset=idx] = desc.vel.y
    world.f32_col(world.off_vz)[unsafe_offset=idx] = desc.vel.z
    world.f32_col(world.off_wx)[unsafe_offset=idx] = 0.0
    world.f32_col(world.off_wy)[unsafe_offset=idx] = 0.0
    world.f32_col(world.off_wz)[unsafe_offset=idx] = 0.0
    world.f32_col(world.off_hx)[unsafe_offset=idx] = desc.half_extents.x
    world.f32_col(world.off_hy)[unsafe_offset=idx] = desc.half_extents.y
    world.f32_col(world.off_hz)[unsafe_offset=idx] = desc.half_extents.z
    world.f32_col(world.off_inv_mass)[unsafe_offset=idx] = inv_m
    world.f32_col(world.off_inv_inertia)[unsafe_offset=idx] = inv_i
    world.f32_col(world.off_restitution)[unsafe_offset=idx] = min(max(desc.restitution, Float32(0.0)), Float32(1.0))
    world.f32_col(world.off_friction)[unsafe_offset=idx] = max(desc.friction, Float32(0.0))
    world.f32_col(world.off_lin_damp)[unsafe_offset=idx] = max(desc.linear_damping, Float32(0.0))
    world.f32_col(world.off_ang_damp)[unsafe_offset=idx] = max(desc.angular_damping, Float32(0.0))
    world.f32_col(world.off_sleep_timer)[unsafe_offset=idx] = 0.0
    world.u32_col(world.off_flags)[unsafe_offset=idx] = flg
    world.u32_col(world.off_shape)[unsafe_offset=idx] = desc.shape_kind
    world.u64_col(world.off_entity)[unsafe_offset=idx] = desc.user_entity_id

    if desc.shape_kind == SHAPE_PLANE:
        world.u32_col(world.off_planes)[unsafe_offset=world.plane_count] = UInt32(idx)
        world.plane_count += 1

    world.body_count += 1
    return body_handle_make(UInt32(idx), gen)


def physics_despawn_body(mut world: PhysicsWorld, handle: UInt64) -> Bool:
    if not physics_is_alive(world, handle):
        return False
    var idx = body_handle_index(handle)
    var shape = world.u32_col(world.off_shape)[unsafe_offset=idx]
    if shape == SHAPE_PLANE:
        var planes = world.u32_col(world.off_planes)
        for p in range(world.plane_count):
            if Int(planes[unsafe_offset=p]) == idx:
                world.plane_count -= 1
                planes[unsafe_offset=p] = planes[unsafe_offset=world.plane_count]
                break
    world.u32_col(world.off_flags)[unsafe_offset=idx] = 0
    var next_gen = world.u32_col(world.off_gen)[unsafe_offset=idx] + 1
    if next_gen == 0:
        next_gen = 1
    world.u32_col(world.off_gen)[unsafe_offset=idx] = next_gen
    world.u32_col(world.off_free_stack)[unsafe_offset=world.free_count] = UInt32(idx)
    world.free_count += 1
    world.body_count -= 1
    return True


def physics_wake_body(mut world: PhysicsWorld, handle: UInt64):
    if not physics_is_alive(world, handle):
        return
    var idx = body_handle_index(handle)
    var flg = world.u32_col(world.off_flags)[unsafe_offset=idx]
    if (flg & BODY_FLAG_DYNAMIC) != 0:
        world.u32_col(world.off_flags)[unsafe_offset=idx] = flg & ~BODY_FLAG_SLEEPING
        world.f32_col(world.off_sleep_timer)[unsafe_offset=idx] = 0.0


def physics_set_position(mut world: PhysicsWorld, handle: UInt64, pos: Vec3f):
    if not physics_is_alive(world, handle):
        return
    var idx = body_handle_index(handle)
    world.f32_col(world.off_px)[unsafe_offset=idx] = pos.x
    world.f32_col(world.off_py)[unsafe_offset=idx] = pos.y
    world.f32_col(world.off_pz)[unsafe_offset=idx] = pos.z
    physics_wake_body(world, handle)


def physics_set_velocity(mut world: PhysicsWorld, handle: UInt64, vel: Vec3f):
    if not physics_is_alive(world, handle):
        return
    var idx = body_handle_index(handle)
    world.f32_col(world.off_vx)[unsafe_offset=idx] = vel.x
    world.f32_col(world.off_vy)[unsafe_offset=idx] = vel.y
    world.f32_col(world.off_vz)[unsafe_offset=idx] = vel.z
    physics_wake_body(world, handle)


def physics_apply_impulse(mut world: PhysicsWorld, handle: UInt64, impulse: Vec3f):
    if not physics_is_alive(world, handle):
        return
    var idx = body_handle_index(handle)
    var im = world.f32_col(world.off_inv_mass)[unsafe_offset=idx]
    if im <= 0.0:
        return
    world.f32_col(world.off_vx)[unsafe_offset=idx] += impulse.x * im
    world.f32_col(world.off_vy)[unsafe_offset=idx] += impulse.y * im
    world.f32_col(world.off_vz)[unsafe_offset=idx] += impulse.z * im
    physics_wake_body(world, handle)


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


def physics_is_sleeping(world: PhysicsWorld, handle: UInt64) -> Bool:
    if not physics_is_alive(world, handle):
        return False
    var idx = body_handle_index(handle)
    return (world.u32_col(world.off_flags)[unsafe_offset=idx] & BODY_FLAG_SLEEPING) != 0


def physics_sync_from_soa(
    mut world: PhysicsWorld,
    handles: Pointer[UInt64, ImmAnyOrigin],
    src_px: Pointer[Float32, ImmAnyOrigin],
    src_py: Pointer[Float32, ImmAnyOrigin],
    src_pz: Pointer[Float32, ImmAnyOrigin],
    dirty_bits: Pointer[UInt64, ImmAnyOrigin],
    count: Int,
) -> Int:
    """Bulk-pushes dirty ECS/caller SoA positions into physics bodies (skips clean entries)."""
    var synced = 0
    var wpx = world.f32_col(world.off_px)
    var wpy = world.f32_col(world.off_py)
    var wpz = world.f32_col(world.off_pz)
    var wfl = world.u32_col(world.off_flags)
    var wst = world.f32_col(world.off_sleep_timer)

    for i in range(count):
        var word = dirty_bits[unsafe_offset=i >> 6]
        if ((word >> UInt64(i & 63)) & 1) == 0:
            continue
        var h = handles[unsafe_offset=i]
        if not physics_is_alive(world, h):
            continue
        var idx = body_handle_index(h)
        wpx[unsafe_offset=idx] = src_px[unsafe_offset=i]
        wpy[unsafe_offset=idx] = src_py[unsafe_offset=i]
        wpz[unsafe_offset=idx] = src_pz[unsafe_offset=i]
        wfl[unsafe_offset=idx] &= ~BODY_FLAG_SLEEPING
        wst[unsafe_offset=idx] = 0.0
        synced += 1
    return synced


def physics_sync_to_soa(
    mut world: PhysicsWorld,
    handles: Pointer[UInt64, ImmAnyOrigin],
    dst_px: Pointer[Float32, MutUntrackedOrigin],
    dst_py: Pointer[Float32, MutUntrackedOrigin],
    dst_pz: Pointer[Float32, MutUntrackedOrigin],
    dst_dirty_bits: Pointer[UInt64, MutUntrackedOrigin],
    count: Int,
) -> Int:
    """Bulk-copies ONLY awake dirty dynamic bodies back to caller SoA buffers (sleeping = 0 writes)."""
    var written = 0
    var wpx = world.f32_col(world.off_px)
    var wpy = world.f32_col(world.off_py)
    var wpz = world.f32_col(world.off_pz)
    var wfl = world.u32_col(world.off_flags)

    for i in range(count):
        var h = handles[unsafe_offset=i]
        if not physics_is_alive(world, h):
            continue
        var idx = body_handle_index(h)
        var flg = wfl[unsafe_offset=idx]
        if (flg & BODY_FLAG_DIRTY_OUT) == 0 or (flg & BODY_FLAG_SLEEPING) != 0:
            continue
        dst_px[unsafe_offset=i] = wpx[unsafe_offset=idx]
        dst_py[unsafe_offset=i] = wpy[unsafe_offset=idx]
        dst_pz[unsafe_offset=i] = wpz[unsafe_offset=idx]
        dst_dirty_bits[unsafe_offset=i >> 6] |= UInt64(1) << UInt64(i & 63)
        wfl[unsafe_offset=idx] = flg & ~BODY_FLAG_DIRTY_OUT
        written += 1

    world.stats.sync_written = UInt32(written)
    return written
