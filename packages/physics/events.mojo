"""Collision and trigger events, and the fixed-timestep accumulator with interpolation."""
from std.bit import count_trailing_zeros
from std.memory import OpaquePointer, pack_bits

from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import AabbTile, aabb_overlap_tile
from .contact import ContactSet
from .jobs import DispatchJobsFn
from .joint_bank import PhysicsJointBank
from .narrowphase import collide_bodies
from .solver import MAX_STEP, MIN_STEP, physics_step
from .types import (
    BODY_FLAG_ALIVE, BODY_FLAG_TRIGGER, SHAPE_PLANE,
    PhysicsAllocFn, PhysicsEvent, PhysicsFreeFn, _f32_finite, body_handle_index,
)
from .world import (
    PhysicsWorld, _wake_index, _wake_neighbors, body_bounds_tile, layers_meet, load_vec3, physics_contact_began,
    physics_is_alive,
)

comptime PHYS_EVENT_COLLISION: UInt32 = 1
comptime PHYS_EVENT_TRIGGER: UInt32 = 2


struct PhysicsFixedStepper(Copyable, Movable):
    """Deterministic fixed-timestep physics accumulator with smooth visual interpolation."""
    var fixed_dt: Float32
    var accumulator: Float32
    var alpha: Float32
    var max_substeps: Int
    var prev_ptr: Int
    var prev_bytes: UInt64
    var capacity: Int

    @staticmethod
    def empty() -> Self:
        return Self(Float32(1.0 / 60.0), 0.0, 1.0, 4, 0, 0, 0)

    def __init__(
        out self,
        fixed_dt: Float32,
        accumulator: Float32,
        alpha: Float32,
        max_substeps: Int,
        prev_ptr: Int,
        prev_bytes: UInt64,
        capacity: Int,
    ):
        self.fixed_dt = fixed_dt
        self.accumulator = accumulator
        self.alpha = alpha
        self.max_substeps = max_substeps
        self.prev_ptr = prev_ptr
        self.prev_bytes = prev_bytes
        self.capacity = capacity


@always_inline
def _previous(stepper: PhysicsFixedStepper, i: Int) -> Pointer[Float32, MutUntrackedOrigin]:
    """Position and generation of body `i` when the last step began."""
    return Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=stepper.prev_ptr + i * 16)


def physics_set_trigger(mut world: PhysicsWorld, handle: UInt64, is_trigger: Bool) -> Bool:
    """Marks or clears BODY_FLAG_TRIGGER on a live body (trigger volumes emit events without solid bounce).

    A change wakes the body and the ones next to it, which gain or lose a support.
    """
    if not physics_is_alive(world, handle):
        return False
    var idx = body_handle_index(handle)
    var fl = world.u32_col(world.off_flags)
    if ((fl[unsafe_offset=idx] & BODY_FLAG_TRIGGER) != 0) != is_trigger:
        fl[unsafe_offset=idx] ^= BODY_FLAG_TRIGGER
        _wake_neighbors(world, idx)
        _wake_index(world, idx)
    return True


def physics_collect_events(world: PhysicsWorld, mut bank: PhysicsJointBank) -> Int:
    """Collects solid collision manifolds and one event per overlapping trigger pair."""
    bank.event_count = 0
    if world.storage_ptr != 0:
        _append_events(world, bank)
    return bank.event_count


def _append_events(world: PhysicsWorld, mut bank: PhysicsJointBank):
    if bank.event_count >= bank.event_cap:
        return
    var ent = world.u64_col(world.off_entity)
    var met = world.u64_col(world.off_contact_entity)
    var out = bank.events()
    var contacts = world.contacts_ptr()
    for i in range(min(Int(world.stats.contact_count), bank.event_cap - bank.event_count)):
        var c = contacts[unsafe_offset=i]
        out[unsafe_offset=bank.event_count] = PhysicsEvent(
            PHYS_EVENT_COLLISION, UInt32(1) if physics_contact_began(world, i) else UInt32(0),
            met[unsafe_offset=Int(c.body_a)], met[unsafe_offset=Int(c.body_b)],
            c.px, c.py, c.pz, c.nx, c.ny, c.nz, c.normal_impulse, c.penetration, c.body_a, c.body_b,
        )
        bank.event_count += 1

    # Triggers never enter the solver. For two triggers only the lower index emits.
    var fl = world.u32_col(world.off_flags)
    var shape = world.u32_col(world.off_shape)
    var px = world.f32_col(world.off_px); var py = world.f32_col(world.off_py); var pz = world.f32_col(world.off_pz)
    var min_x = world.f32_col(world.off_min_x); var max_x = world.f32_col(world.off_max_x)
    var contact = ContactSet.empty()
    for t in range(world.high_water):
        if (fl[unsafe_offset=t] & (BODY_FLAG_ALIVE | BODY_FLAG_TRIGGER)) != (BODY_FLAG_ALIVE | BODY_FLAG_TRIGGER):
            continue
        var plane = shape[unsafe_offset=t] == SHAPE_PLANE
        var box = AabbTile(
            TileF32(min_x[unsafe_offset=t]), TileF32(world.f32_col(world.off_min_y)[unsafe_offset=t]),
            TileF32(world.f32_col(world.off_min_z)[unsafe_offset=t]), TileF32(max_x[unsafe_offset=t]),
            TileF32(world.f32_col(world.off_max_y)[unsafe_offset=t]), TileF32(world.f32_col(world.off_max_z)[unsafe_offset=t]),
        )
        for base in range(0, world.high_water, TILE_WIDTH):
            var kind = shape.unsafe_load[width=TILE_WIDTH](base)
            # Most tiles are apart on x alone
            var level = min_x.unsafe_load[width=TILE_WIDTH](base).le(box.max_x)
            level = level & max_x.unsafe_load[width=TILE_WIDTH](base).ge(box.min_x)
            if not plane and not (level | kind.eq(SHAPE_PLANE)).reduce_or():
                continue
            var near = (fl.unsafe_load[width=TILE_WIDTH](base) & BODY_FLAG_ALIVE).ne(0)
            # Bounds only filter bounded shapes: a plane has none.
            near = near & (kind.ne(SHAPE_PLANE) if plane else (kind.eq(SHAPE_PLANE) | aabb_overlap_tile(box, body_bounds_tile(world, base))))
            var bits = pack_bits(near)
            while bits != 0:
                var o = base + Int(count_trailing_zeros(bits))
                bits &= bits - 1
                if o == t or (o < t and (fl[unsafe_offset=o] & BODY_FLAG_TRIGGER) != 0) or not layers_meet(world, t, o):
                    continue
                if not collide_bodies(world, o if plane else t, t if plane else o, Float32(0.0), contact):
                    continue
                if bank.event_count >= bank.event_cap:
                    return
                out[unsafe_offset=bank.event_count] = PhysicsEvent(
                    PHYS_EVENT_TRIGGER, 0, ent[unsafe_offset=t], ent[unsafe_offset=o],
                    px[unsafe_offset=o], py[unsafe_offset=o], pz[unsafe_offset=o],
                    0.0, 1.0, 0.0, 0.0, 0.0, UInt32(t), UInt32(o),
                )
                bank.event_count += 1


def physics_stepper_init(
    mut stepper: PhysicsFixedStepper,
    alloc_fn: PhysicsAllocFn,
    capacity: Int,
    fixed_dt: Float32 = Float32(1.0 / 60.0),
    max_substeps: Int = 4,
) -> Int32:
    """Allocates the previous positions of `capacity` bodies. `fixed_dt` is limited to one `physics_step`."""
    var cap = max(capacity, 16)
    var nbytes = UInt64(((cap * 16) + 4095) & ~4095)
    var mem = alloc_fn(nbytes, 64)
    if not mem:
        return -1
    var dt = min(max(fixed_dt, MIN_STEP), MAX_STEP)
    stepper = PhysicsFixedStepper(dt, 0.0, 1.0, max(max_substeps, 1), Int(mem.value()), nbytes, cap)
    for i in range(cap):
        _previous(stepper, i).unsafe_store[width=4](0, SIMD[DType.float32, 4](0.0))
    return 0


def physics_stepper_destroy(mut stepper: PhysicsFixedStepper, free_fn: PhysicsFreeFn):
    if stepper.prev_ptr != 0 and stepper.prev_bytes > 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=stepper.prev_ptr), stepper.prev_bytes)
    stepper = PhysicsFixedStepper.empty()


def physics_stepper_forget(stepper: PhysicsFixedStepper):
    """Drops the positions to blend from. For bodies that were put elsewhere, as by loading a snapshot."""
    for i in range(stepper.capacity):
        _previous(stepper, i)[unsafe_offset=3] = 0.0


def physics_step_fixed(
    mut world: PhysicsWorld,
    mut stepper: PhysicsFixedStepper,
    mut bank: PhysicsJointBank,
    frame_dt: Float32,
    dispatch_jobs: Optional[DispatchJobsFn] = None,
) -> Int:
    """Run fixed substeps and update interpolation alpha. `dispatch_jobs` is the one of `physics_step`.

    Direct collection replaces prior events. Each fixed update also starts
    with an empty event bank, even when no substep runs.
    Keep the first event_cap events in substep order and discard later events.
    """
    bank.event_count = 0
    if (
        world.storage_ptr == 0
        or stepper.prev_ptr == 0
        or not _f32_finite(frame_dt)
        or frame_dt < Float32(0.0)
        or not _f32_finite(stepper.fixed_dt)
        or stepper.fixed_dt <= Float32(0.0)
    ):
        return 0
    stepper.accumulator += min(frame_dt, Float32(0.1))
    var steps = 0
    while stepper.accumulator >= stepper.fixed_dt and steps < stepper.max_substeps:
        _keep_positions(world, stepper)
        physics_step(world, bank, stepper.fixed_dt, dispatch_jobs)
        _append_events(world, bank)
        stepper.accumulator -= stepper.fixed_dt
        steps += 1
    if stepper.accumulator > stepper.fixed_dt * Float32(stepper.max_substeps):
        stepper.accumulator = 0.0
    stepper.alpha = min(max(stepper.accumulator / stepper.fixed_dt, Float32(0.0)), Float32(1.0))
    return steps


def _keep_positions(world: PhysicsWorld, stepper: PhysicsFixedStepper):
    var gen = world.f32_col(world.off_gen)
    for i in range(min(world.high_water, stepper.capacity)):
        var p = load_vec3(world, world.off_px, world.off_py, world.off_pz, i)
        _previous(stepper, i).unsafe_store[width=4](0, SIMD[DType.float32, 4](p.x, p.y, p.z, gen[unsafe_offset=i]))


def physics_stepper_interp_pos(world: PhysicsWorld, stepper: PhysicsFixedStepper, body_idx: Int) -> Vec3f:
    """Position of a body between its last two steps, at the fraction `alpha` the stepper reached.
    A body spawned since then has nothing to blend from and is where it is."""
    if body_idx < 0 or body_idx >= world.high_water:
        return Vec3f(0.0, 0.0, 0.0)
    var now = load_vec3(world, world.off_px, world.off_py, world.off_pz, body_idx)
    if body_idx >= stepper.capacity:
        return now
    var prev = _previous(stepper, body_idx)
    if prev.unsafe_bitcast[UInt32]()[unsafe_offset=3] != world.u32_col(world.off_gen)[unsafe_offset=body_idx]:
        return now
    return Vec3f(prev[unsafe_offset=0], prev[unsafe_offset=1], prev[unsafe_offset=2]).lerp(now, stepper.alpha)
