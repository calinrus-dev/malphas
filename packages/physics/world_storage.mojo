"""64B-aligned Planar SoA PhysicsWorld storage, buffer setup, and per-body row loads."""
from std.memory import OpaquePointer

from std.sys import size_of
from math.vec import TILE_WIDTH, Vec3f
from math.xform import Quat
from .contact import MAX_PATCH_POINTS
from .storage import PATCHES_PER_BODY, STATE_DQW, STATE_FLOATS, STATE_QW, SolverArrays, _align64
from .types import (
    BODY_FLAG_ALIVE, INVALID_BODY, ColliderShape, ContactManifold, PhysicsAllocFn, PhysicsFreeFn, PhysicsStats,
    body_handle_gen, body_handle_index, collider_shape_from_raw,
)

comptime MAX_PLANE_BODIES: Int = 32
comptime CONTACTS_PER_BODY: Int = PATCHES_PER_BODY * MAX_PATCH_POINTS  # Room for every solver point


def _round_tile(v: Int) -> Int:
    var rem = v % TILE_WIDTH
    return v if rem == 0 else v + (TILE_WIDTH - rem)


@fieldwise_init
struct PhysicsWorld(Copyable, Movable):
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
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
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
    var cur = _column_bytes(cap) * 38 + _align64(cap * 8) * 3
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
    for i in range(world.capacity):
        flags[unsafe_offset=i] = 0
        gen[unsafe_offset=i] = _next_generation(gen[unsafe_offset=i])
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
