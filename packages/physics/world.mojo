"""64B-aligned Planar SoA PhysicsWorld storage, body lifecycle, and per-body accessors."""
from std.bit import count_trailing_zeros
from std.memory import OpaquePointer, pack_bits

from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import AabbTile, Quat, aabb_overlap_tile
from .contact import MAX_PATCH_POINTS
from .inertia import body_world_aabb_extents, compute_local_inv_inertia, world_inv_inertia_mul
from .storage import PATCHES_PER_BODY, STATE_DQW, STATE_FLOATS, STATE_QW, SolverArrays, _align64
from .types import (
    ALL_LAYERS, BODY_COORD_LIMIT, BODY_DYNAMIC, BODY_FLAG_ALIVE, BODY_FLAG_DIRTY_OUT, BODY_FLAG_DYNAMIC,
    BODY_FLAG_KINEMATIC, BODY_FLAG_SLEEPING, BODY_KINEMATIC, INVALID_BODY, SHAPE_BOX, SHAPE_MESH, SHAPE_PLANE,
    BodyDesc, ColliderShape, ContactManifold, PhysicsAllocFn, PhysicsFreeFn, PhysicsStats,
    _quat_valid, _vec3_finite, _vec3_within, body_handle_gen, body_handle_index, body_handle_make,
    collider_shape_from_raw, physics_body_desc_valid,
)

# Bump it whenever the fields below or the meaning of a column change. The systems module of a project reads this world.
comptime PHYSICS_WORLD_SCHEMA_HASH: UInt64 = 0xE1F9484376C8E271
comptime MAX_PLANE_BODIES: Int = 32
# Largest over smallest moment of inertia: a 1 m rod keeps its own down to 0.8 mm of half thickness.
comptime MAX_INERTIA_RATIO: Float32 = 2e5
comptime CONTACTS_PER_BODY: Int = PATCHES_PER_BODY * MAX_PATCH_POINTS  # Room for every solver point

# Bodies whose bounds come this close to a removed or moved one are woken.
comptime WAKE_MARGIN: Float32 = 0.05
comptime NO_BODY: UInt32 = 0xFFFFFFFF  # Ends a chain of `off_entity_links`


def _round_tile(v: Int) -> Int:
    var rem = v % TILE_WIDTH
    return v if rem == 0 else v + (TILE_WIDTH - rem)


@fieldwise_init
struct PhysicsWorld(Movable):
    """Freestanding 64B-aligned Planar SoA rigid-body simulation world (0 heap allocs per step)."""

    var storage_ptr: Int
    var storage_bytes: UInt64
    var capacity: Int
    var high_water: Int
    var body_count: Int
    var free_count: Int
    var plane_count: Int
    var mesh_count: Int
    var contact_cap: Int

    var gravity_x: Float32
    var gravity_y: Float32
    var gravity_z: Float32
    var solver_substeps: Int       # Substeps in 1/60 s, whatever the length of a step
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
    var off_inv_ix: Int
    var off_inv_iy: Int
    var off_inv_iz: Int
    var off_restitution: Int
    var off_friction: Int
    var off_lin_damp: Int
    var off_ang_damp: Int
    var off_sleep_timer: Int
    var off_inner: Int     # Radius of the largest ball that fits inside the shape
    var off_min_x: Int
    var off_min_y: Int
    var off_min_z: Int
    var off_max_x: Int
    var off_max_y: Int
    var off_max_z: Int
    var off_flags: Int
    var off_layers: Int    # Bits of the layers a body is in, and of those it collides with
    var off_mask: Int
    var off_shape: Int
    var off_gen: Int
    var off_entity: Int
    var off_hull: Int      # u64 per body: address of the PhysicsHull of a SHAPE_HULL or the PhysicsMesh of a SHAPE_MESH
    var off_free_stack: Int
    var off_entity_links: Int  # u32 per chain, its first body, and then per body, the next one. A chain shares a hash
    var off_link_to: Int       # u32 per body: which of these links leads to it
    var off_planes: Int
    var off_contacts: Int
    var off_began: Int     # One bit per contact: the pair did not touch in the step before
    var off_contact_entity: Int  # u64 per body: entity it had in the last step, even if its slot was reused
    var arrays: SolverArrays
    var stats: PhysicsStats

    @staticmethod
    def empty() -> Self:
        return Self(
            0, 0, 0, 0, 0, 0, 0, 0, 0,
            0.0, -9.81, 0.0, 8, 0.0025, 0.0025, 0.45,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            SolverArrays.empty(), PhysicsStats.zero(),
        )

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
    def contacts_span(self) -> Span[ContactManifold, origin_of(self)]:
        """Origin-tracked bounds-checked view of active contact manifolds."""
        var n = min(Int(self.stats.contact_count), self.contact_cap) if self.storage_ptr != 0 else 0
        var p = Pointer[ContactManifold, origin_of(self)](unsafe_from_address=self.storage_ptr + self.off_contacts)
        return Span(unsafe_ptr=p, length=n)

    @always_inline
    def pos_x_span(self) -> Span[Float32, origin_of(self)]:
        var n = self.high_water if self.storage_ptr != 0 else 0
        return Span(unsafe_ptr=Pointer[Float32, origin_of(self)](unsafe_from_address=self.storage_ptr + self.off_px), length=n)

    @always_inline
    def pos_y_span(self) -> Span[Float32, origin_of(self)]:
        var n = self.high_water if self.storage_ptr != 0 else 0
        return Span(unsafe_ptr=Pointer[Float32, origin_of(self)](unsafe_from_address=self.storage_ptr + self.off_py), length=n)

    @always_inline
    def pos_z_span(self) -> Span[Float32, origin_of(self)]:
        var n = self.high_water if self.storage_ptr != 0 else 0
        return Span(unsafe_ptr=Pointer[Float32, origin_of(self)](unsafe_from_address=self.storage_ptr + self.off_pz), length=n)

    @always_inline
    def flags_span(self) -> Span[UInt32, origin_of(self)]:
        var n = self.high_water if self.storage_ptr != 0 else 0
        return Span(unsafe_ptr=Pointer[UInt32, origin_of(self)](unsafe_from_address=self.storage_ptr + self.off_flags), length=n)

    def body_shape(self, handle: UInt64) -> Optional[ColliderShape]:
        if not physics_is_alive(self, handle):
            return None
        var idx = body_handle_index(handle)
        return collider_shape_from_raw(
            self.u32_col(self.off_shape)[unsafe_offset=idx],
            Vec3f(
                self.f32_col(self.off_hx)[unsafe_offset=idx],
                self.f32_col(self.off_hy)[unsafe_offset=idx],
                self.f32_col(self.off_hz)[unsafe_offset=idx],
            ),
        )


def _column_bytes(cap: Int) -> Int:
    """Bytes of a 4-byte column. Entry `cap` stands for the massless body of unused solver lanes."""
    return _align64((cap + TILE_WIDTH) * 4)


def physics_world_required_bytes(max_bodies: Int = 16384) -> UInt64:
    """Returns exact 4K-aligned backing bytes required for `physics_world_init_in_buffer`."""
    var cap = _round_tile(max(max_bodies, 64))
    var cur = _column_bytes(cap) * 41 + _align64(cap * 8) * 3
    cur += _align64(MAX_PLANE_BODIES * 4)
    cur += _align64(cap * CONTACTS_PER_BODY * size_of[ContactManifold]())
    cur += _align64(cap * CONTACTS_PER_BODY // 8)
    _ = SolverArrays.place(cap, cur)
    return UInt64((cur + 64 + 4095) & ~4095)


def physics_world_init_in_buffer(
    mut world: PhysicsWorld,
    base_addr: Int,
    byte_len: UInt64,
    max_bodies: Int = 16384,
) -> Int32:
    """Initializes a Planar SoA PhysicsWorld inside a caller-owned buffer (e.g. `List[UInt8]`, zero FFI)."""
    var req = physics_world_required_bytes(max_bodies)
    if base_addr == 0 or byte_len < req:
        return -1
    var aligned = (base_addr + 63) & ~63
    var cap = _round_tile(max(max_bodies, 64))
    var f32_bytes = _column_bytes(cap)
    var u32_bytes = f32_bytes
    var u64_bytes = _align64(cap * 8)

    var cur = 0
    world = PhysicsWorld.empty()
    world.capacity = cap
    world.contact_cap = cap * CONTACTS_PER_BODY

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
    world.off_inv_ix = cur; cur += f32_bytes
    world.off_inv_iy = cur; cur += f32_bytes
    world.off_inv_iz = cur; cur += f32_bytes
    world.off_restitution = cur; cur += f32_bytes
    world.off_friction = cur; cur += f32_bytes
    world.off_lin_damp = cur; cur += f32_bytes
    world.off_ang_damp = cur; cur += f32_bytes
    world.off_sleep_timer = cur; cur += f32_bytes
    world.off_inner = cur; cur += f32_bytes
    world.off_min_x = cur; cur += f32_bytes
    world.off_min_y = cur; cur += f32_bytes
    world.off_min_z = cur; cur += f32_bytes
    world.off_max_x = cur; cur += f32_bytes
    world.off_max_y = cur; cur += f32_bytes
    world.off_max_z = cur; cur += f32_bytes
    world.off_flags = cur; cur += u32_bytes
    world.off_layers = cur; cur += u32_bytes
    world.off_mask = cur; cur += u32_bytes
    world.off_shape = cur; cur += u32_bytes
    world.off_gen = cur; cur += u32_bytes
    world.off_entity = cur; cur += u64_bytes
    world.off_hull = cur; cur += u64_bytes
    world.off_free_stack = cur; cur += u32_bytes
    world.off_entity_links = cur; cur += 2 * u32_bytes
    world.off_link_to = cur; cur += u32_bytes
    world.off_planes = cur; cur += _align64(MAX_PLANE_BODIES * 4)
    world.off_contacts = cur; cur += _align64(world.contact_cap * size_of[ContactManifold]())
    world.off_began = cur; cur += _align64(world.contact_cap // 8)
    world.off_contact_entity = cur; cur += u64_bytes
    world.arrays = SolverArrays.place(cap, cur)

    world.storage_ptr = aligned
    world.storage_bytes = req
    var gen = world.u32_col(world.off_gen)
    for i in range(cap):
        gen[unsafe_offset=i] = 0
    # The massless body: every column zero, not turned.
    for off in range(0, world.off_entity, f32_bytes):
        for k in range(cap, cap + TILE_WIDTH):
            world.u32_col(off)[unsafe_offset=k] = 0
    for k in range(cap, cap + TILE_WIDTH):
        world.f32_col(world.off_qw)[unsafe_offset=k] = 1.0
    physics_world_reset(world)
    return 0


def physics_world_init(
    mut world: PhysicsWorld,
    alloc_fn: PhysicsAllocFn,
    max_bodies: Int = 16384,
) -> Int32:
    """Allocates a single 64B-aligned Planar SoA backing slab for `max_bodies`."""
    var total_bytes = physics_world_required_bytes(max_bodies)
    var mem = alloc_fn(total_bytes, 64)
    if not mem:
        return -1
    var rc = physics_world_init_in_buffer(world, Int(mem.value()), total_bytes + 64, max_bodies)
    world.storage_ptr = Int(mem.value())
    world.storage_bytes = total_bytes
    return rc


def physics_world_destroy(mut world: PhysicsWorld, free_fn: PhysicsFreeFn):
    if world.storage_ptr != 0 and world.storage_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=world.storage_ptr), world.storage_bytes)
    world = PhysicsWorld.empty()


@always_inline
def _next_generation(gen: UInt32) -> UInt32:
    return gen + 1 if gen != 0xFFFFFFFF else UInt32(1)


def _clear_state_row(world: PhysicsWorld, idx: Int):
    """Writes the solver state of a body that never moves: massless, at rest, not turned."""
    var row = world.f32_col(world.arrays.state + idx * STATE_FLOATS * 4)
    for i in range(STATE_FLOATS):
        row[unsafe_offset=i] = 0.0
    row[unsafe_offset=STATE_DQW] = 1.0
    row[unsafe_offset=STATE_QW] = 1.0


def physics_world_reset(mut world: PhysicsWorld):
    """Removes every body. Handles from before the reset stay invalid."""
    if world.storage_ptr == 0:
        return
    var flags = world.u32_col(world.off_flags)
    var gen = world.u32_col(world.off_gen)
    var chains = world.u32_col(world.off_entity_links)
    for i in range(world.capacity):
        flags[unsafe_offset=i] = 0
        gen[unsafe_offset=i] = _next_generation(gen[unsafe_offset=i])
        chains[unsafe_offset=i] = NO_BODY
    world.high_water = 0
    world.body_count = 0
    world.free_count = 0
    world.plane_count = 0
    world.mesh_count = 0
    _clear_state_row(world, world.capacity)
    world.arrays.forget_contacts()
    world.stats = PhysicsStats.zero()


def physics_contact_began(world: PhysicsWorld, i: Int) -> Bool:
    """Whether the bodies of contact `i` of the last step did not touch in the step before."""
    if i < 0 or i >= Int(world.stats.contact_count):
        return False
    return (world.u64_col(world.off_began)[unsafe_offset=i >> 6] >> UInt64(i & 63)) & 1 != 0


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


@always_inline
def layers_meet(world: PhysicsWorld, a: Int, b: Int) -> Bool:
    """Whether each body is in a layer the other one collides with."""
    var layers = world.u32_col(world.off_layers)
    var mask = world.u32_col(world.off_mask)
    return (
        (layers[unsafe_offset=a] & mask[unsafe_offset=b]) != 0
        and (layers[unsafe_offset=b] & mask[unsafe_offset=a]) != 0
    )


@always_inline
def body_quat(world: PhysicsWorld, idx: Int) -> Quat:
    return Quat(
        world.f32_col(world.off_qx)[unsafe_offset=idx],
        world.f32_col(world.off_qy)[unsafe_offset=idx],
        world.f32_col(world.off_qz)[unsafe_offset=idx],
        world.f32_col(world.off_qw)[unsafe_offset=idx],
    )


@always_inline
def body_inv_inertia(world: PhysicsWorld, idx: Int) -> Vec3f:
    return Vec3f(
        world.f32_col(world.off_inv_ix)[unsafe_offset=idx],
        world.f32_col(world.off_inv_iy)[unsafe_offset=idx],
        world.f32_col(world.off_inv_iz)[unsafe_offset=idx],
    )


@always_inline
def load_vec3(world: PhysicsWorld, off_x: Int, off_y: Int, off_z: Int, idx: Int) -> Vec3f:
    return Vec3f(
        world.f32_col(off_x)[unsafe_offset=idx],
        world.f32_col(off_y)[unsafe_offset=idx],
        world.f32_col(off_z)[unsafe_offset=idx],
    )


@always_inline
def _store_vec3(world: PhysicsWorld, idx: Int, off_x: Int, off_y: Int, off_z: Int, v: Vec3f):
    world.f32_col(off_x)[unsafe_offset=idx] = v.x
    world.f32_col(off_y)[unsafe_offset=idx] = v.y
    world.f32_col(off_z)[unsafe_offset=idx] = v.z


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


@always_inline
def _entity_chain(world: PhysicsWorld, entity: UInt64) -> Int:
    """The chain of an entity. There are as many as body slots, so most hold one body at most."""
    var hash = (entity * UInt64(0x9E3779B97F4A7C15)) >> 32
    return Int((hash * UInt64(world.capacity)) >> 32)


def _set_link(world: PhysicsWorld, link: Int, body: UInt32):
    world.u32_col(world.off_entity_links)[unsafe_offset=link] = body
    if body != NO_BODY:
        world.u32_col(world.off_link_to)[unsafe_offset=Int(body)] = UInt32(link)


def _link_entity(world: PhysicsWorld, idx: Int):
    """Lets `physics_body_of` find a body, unless it belongs to no entity."""
    var entity = world.u64_col(world.off_entity)[unsafe_offset=idx]
    world.u32_col(world.off_link_to)[unsafe_offset=idx] = NO_BODY
    if entity != 0:
        var chain = _entity_chain(world, entity)
        _set_link(world, world.capacity + idx, world.u32_col(world.off_entity_links)[unsafe_offset=chain])
        _set_link(world, chain, UInt32(idx))


def _unlink_entity(world: PhysicsWorld, idx: Int):
    """Does not ask for the entity: a client of the SDK can write another one to its column."""
    var link = world.u32_col(world.off_link_to)[unsafe_offset=idx]
    if link != NO_BODY:
        _set_link(world, Int(link), world.u32_col(world.off_entity_links)[unsafe_offset=world.capacity + idx])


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
    _link_entity(world, idx)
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
    _unlink_entity(world, idx)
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
    for i in range(0, world.high_water, TILE_WIDTH):
        var f8 = flags.unsafe_load[width=TILE_WIDTH](i)
        var woken = (f8 & BODY_FLAG_SLEEPING).ne(0) & island.unsafe_load[width=TILE_WIDTH](i).eq(root)
        if woken.reduce_or():
            flags.unsafe_store[width=TILE_WIDTH](i, woken.select(f8 & ~BODY_FLAG_SLEEPING, f8))
            var t8 = timer.unsafe_load[width=TILE_WIDTH](i)
            timer.unsafe_store[width=TILE_WIDTH](i, woken.select(TileF32(0.0), t8))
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
        var bits = pack_bits(hit)
        while bits != 0:
            _wake_index(world, i + Int(count_trailing_zeros(bits)))
            bits &= bits - 1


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
