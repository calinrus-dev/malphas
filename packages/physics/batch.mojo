"""Independent worlds stepped together, with their observations and actions in dense arrays.

All of it lives in one allocation, so the arrays keep their address until `physics_batch_destroy` and
NumPy, MAX or a training loop can wrap them without a copy. One thread runs a world from the start of
a step to its end, so the number of threads changes no bit of the result.
"""

from std.atomic import Ordering
from std.benchmark import keep
from std.memory import OpaquePointer
from std.sys import size_of
from math.vec import Vec3f
from .jobs import DispatchJobsFn, _Line, flush_subnormals, set_float_mode
from .joint_bank import PhysicsJointBank
from .snapshot import BytesPtr, physics_snapshot_load, physics_snapshot_save
from .solver import MAX_STEP, MIN_STEP, physics_step
from .storage import _align64
from .types import INVALID_BODY, PhysicsAllocFn, PhysicsFreeFn, _f32_finite, body_handle_index
from .world import (
    PhysicsWorld, physics_apply_angular_impulse, physics_apply_impulse, physics_is_alive,
    physics_set_angular_velocity, physics_set_velocity, physics_world_init_in_buffer, physics_world_required_bytes,
)

comptime POSE_COLUMNS: Int = 13   # Position, orientation (x, y, z, w), velocity and spin of a body
# And the normal impulse of its contacts in the last physics step. A body asleep has none: a large
# `sleep_delay_sec` in its world keeps it awake.
comptime OBS_PER_BODY: Int = POSE_COLUMNS + 1
comptime ACT_PER_BODY: Int = 6    # A linear and an angular vector in world axes
comptime _WORLD_STRIDE: Int = _align64(size_of[PhysicsWorld]())  # Threads write neighboring worlds
comptime _INT_MAX: Int = Int.max
comptime _MAX_BATCH_BODIES: Int = 1 << 26  # 67M bodies/world exceeds tens of GiB before contacts


@always_inline
def _checked_add(a: Int, b: Int) -> Int:
    if a < 0 or b < 0 or a > _INT_MAX - b:
        return -1
    return a + b


@always_inline
def _checked_mul(a: Int, b: Int) -> Int:
    if a < 0 or b < 0:
        return -1
    if a == 0 or b == 0:
        return 0
    if a > _INT_MAX // b:
        return -1
    return a * b


@always_inline
def _checked_align_up(value: Int, align: Int) -> Int:
    var padded = _checked_add(value, align - 1)
    if padded < 0:
        return -1
    return padded & ~(align - 1)


enum ActionKind(TrivialRegisterPassable, Equatable):
    """What the six action values of a body mean."""

    case force     # N and N m, held for the whole call
    case impulse   # N s and N m s, once at the start of the call
    case velocity  # m/s and rad/s, set again before every physics step


struct VectorizedWorld(Movable):
    """`num_envs` worlds behind C-contiguous arrays that start on 64 bytes.

    The caller writes actions and the reset mask between calls, `step` and the resets write observations.
    Body slots pick what a row holds: slot `k` fills `OBS_PER_BODY` or `ACT_PER_BODY` floats from
    `k` times that on. An empty slot, or one whose body is gone, reads as zeros and ignores its action.
    An index `env` has to be below `num_envs()`.
    """

    var _memory: Int
    var _memory_bytes: UInt64
    var _envs: Int
    var _observed: Int
    var _controlled: Int
    var _action: ActionKind
    var _dispatch: Optional[DispatchJobsFn]
    var _slots: Int        # u64 per slot, the observed bodies of an environment before the controlled ones
    var _obs: Int
    var _act: Int
    var _mask: Int
    var _storage: Int      # Per environment, the world and then the snapshot that a reset loads
    var _world_bytes: Int

    @staticmethod
    def empty() -> Self:
        return Self()

    def __init__(out self):
        self._memory = 0
        self._memory_bytes = 0
        self._envs = 0
        self._observed = 0
        self._controlled = 0
        self._action = ActionKind.force
        self._dispatch = None
        self._slots = 0
        self._obs = 0
        self._act = 0
        self._mask = 0
        self._storage = 0
        self._world_bytes = 0

    def num_envs(self) -> Int:
        return self._envs

    def obs_dim(self) -> Int:
        return self._observed * OBS_PER_BODY

    def act_dim(self) -> Int:
        return self._controlled * ACT_PER_BODY

    def obs_shape(self) -> Tuple[Int, Int]:
        return self._envs, self.obs_dim()

    def act_shape(self) -> Tuple[Int, Int]:
        return self._envs, self.act_dim()

    def obs_strides(self) -> Tuple[Int, Int]:
        """In bytes, as NumPy counts them."""
        return self.obs_dim() * 4, 4

    def act_strides(self) -> Tuple[Int, Int]:
        """In bytes, as NumPy counts them."""
        return self.act_dim() * 4, 4

    def obs_data_ptr(ref self) -> Pointer[Float32, origin_of(self)]:
        return Pointer[Float32, origin_of(self)](unsafe_from_address=self._obs)

    def act_data_ptr(ref self) -> Pointer[Float32, origin_of(self)]:
        return Pointer[Float32, origin_of(self)](unsafe_from_address=self._act)

    def reset_mask_ptr(ref self) -> Pointer[UInt8, origin_of(self)]:
        return Pointer[UInt8, origin_of(self)](unsafe_from_address=self._mask)

    def world(ref self, env: Int) -> ref [self] PhysicsWorld:
        return Pointer[PhysicsWorld, origin_of(self)](unsafe_from_address=self._memory + env * _WORLD_STRIDE)[]

    def world_mut(mut self, env: Int) -> ref [self] PhysicsWorld:
        """The world itself. Spawn, despawn and set state through it, and `write_obs` to see the change
        before the next step."""
        return self.world(env)

    def _slot(self, env: Int, slot: Int) -> Pointer[UInt64, MutUntrackedOrigin]:
        return Pointer[UInt64, MutUntrackedOrigin](
            unsafe_from_address=self._slots + (env * (self._observed + self._controlled) + slot) * 8
        )

    def _start(self, env: Int) -> BytesPtr:
        return BytesPtr(unsafe_from_address=self._storage + (2 * env + 1) * self._world_bytes)

    def observe(mut self, env: Int, slot: Int, body: UInt64) -> Bool:
        """Puts a body in an observed slot. False if there is no such slot."""
        if slot < 0 or slot >= self._observed:
            return False
        self._slot(env, slot)[] = body
        return True

    def control(mut self, env: Int, slot: Int, body: UInt64) -> Bool:
        """Puts a dynamic or kinematic body in a controlled slot. False if there is no such slot."""
        if slot < 0 or slot >= self._controlled:
            return False
        self._slot(env, self._observed + slot)[] = body
        return True

    def save_start(mut self, env: Int) -> Bool:
        """Makes the present state of an environment the one its resets go back to, with the same handles."""
        self.write_obs(env)
        var bank = PhysicsJointBank.empty()
        return physics_snapshot_save(self.world(env), bank, self._start(env), UInt64(self._world_bytes)) != 0

    def reset_env(mut self, env: Int):
        """Takes one environment back to its saved start and writes its observations. Its actions stay."""
        var bank = PhysicsJointBank.empty()
        _ = physics_snapshot_load(self.world(env), bank, self._start(env), UInt64(self._world_bytes))
        self.write_obs(env)

    def reset_masked(mut self) -> Int:
        """Resets the environments whose mask is not zero, clears their mask and returns how many they were."""
        var count = 0
        for env in range(self._envs):
            var asked = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=self._mask + env)
            if asked[] != 0:
                asked[] = 0
                self.reset_env(env)
                count += 1
        return count

    def write_obs(mut self, env: Int):
        """Writes the row of an environment from the state of its world. `step` and the resets do it."""
        ref world = self.world(env)
        var column = world.off_py - world.off_px  # The pose columns follow one another
        var contacts = world.contacts_ptr()
        for slot in range(self._observed):
            var row = Pointer[Float32, MutUntrackedOrigin](
                unsafe_from_address=self._obs + (env * self._observed + slot) * OBS_PER_BODY * 4
            )
            var body = self._slot(env, slot)[]
            if not physics_is_alive(world, body):
                for k in range(OBS_PER_BODY):
                    row[unsafe_offset=k] = 0.0
                continue
            var index = body_handle_index(body)
            for k in range(POSE_COLUMNS):
                row[unsafe_offset=k] = world.f32_col(world.off_px + k * column)[unsafe_offset=index]
            var pressed = Float32(0.0)
            for i in range(Int(world.stats.contact_count)):
                ref contact = contacts[unsafe_offset=i]
                if contact.body_a == UInt32(index) or contact.body_b == UInt32(index):
                    pressed += contact.normal_impulse
            row[unsafe_offset=POSE_COLUMNS] = pressed

    def _apply_actions(mut self, env: Int, h: Float32, first: Bool):
        ref world = self.world(env)
        if self._action == ActionKind.impulse and not first:
            return
        var scale = h if self._action == ActionKind.force else Float32(1.0)
        for slot in range(self._controlled):
            var act = Pointer[Float32, MutUntrackedOrigin](
                unsafe_from_address=self._act + (env * self._controlled + slot) * ACT_PER_BODY * 4
            )
            var body = self._slot(env, self._observed + slot)[]
            var linear = Vec3f(act[], act[unsafe_offset=1], act[unsafe_offset=2]) * scale
            var angular = Vec3f(act[unsafe_offset=3], act[unsafe_offset=4], act[unsafe_offset=5]) * scale
            if self._action == ActionKind.velocity:
                physics_set_velocity(world, body, linear)
                physics_set_angular_velocity(world, body, angular)
                continue
            # A push of zero would keep a body at rest awake
            if linear.length_sq() > Float32(0.0):
                physics_apply_impulse(world, body, linear)
            if angular.length_sq() > Float32(0.0):
                physics_apply_angular_impulse(world, body, angular)

    def step(mut self, dt: Float32, substeps: Int = 1, threads: Int = 1):
        """Advances every environment by `dt` seconds in `substeps` equal physics steps, each clamped to
        0.1 ms .. 50 ms, and writes the observations.

        `threads` is the number of jobs handed to the dispatch of `physics_batch_init`. Without one the
        caller does all the work, with the same bits.
        """
        if not _f32_finite(dt) or dt <= Float32(0.0) or substeps < 1:
            return
        var h = min(max(dt / Float32(substeps), MIN_STEP), MAX_STEP)
        var work = _BatchStep(UInt64(Int(Pointer(to=self))), h, substeps)
        var at = UInt64(Int(Pointer(to=work)))
        var jobs = min(threads, self._envs)
        if jobs < 2 or not self._dispatch:
            _step_envs(at, 0, 1, 0)
        else:
            var job: def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None = _step_envs
            self._dispatch.value()(Pointer(to=job).unsafe_bitcast[UInt64]()[], at, UInt32(jobs), UInt32(1))
        keep(work)


struct _BatchStep:
    var batch: UInt64
    var h: Float32
    var substeps: Int
    var next: _Line[DType.int64]  # First environment that no job has taken

    def __init__(out self, batch: UInt64, h: Float32, substeps: Int):
        self.batch = batch
        self.h = h
        self.substeps = substeps
        self.next = _Line[DType.int64]()


def _step_envs(context: UInt64, begin: UInt32, end: UInt32, worker: UInt32) abi("C"):
    """Steps environments until none is left, whatever items the host gave to this call."""
    ref work = Pointer[_BatchStep, MutAnyOrigin](unsafe_from_address=Int(context))[]
    ref batch = Pointer[VectorizedWorld, MutAnyOrigin](unsafe_from_address=Int(work.batch))[]
    var mode = flush_subnormals()
    while True:
        var env = Int(work.next.value.fetch_add[ordering=Ordering.relaxed](1))
        if env >= batch._envs:
            break
        for k in range(work.substeps):
            batch._apply_actions(env, work.h, k == 0)
            physics_step(batch.world(env), work.h)
        batch.write_obs(env)
    set_float_mode(mode)


def physics_batch_init(
    mut batch: VectorizedWorld,
    alloc_fn: PhysicsAllocFn,
    num_envs: Int,
    max_bodies: Int,
    observed: Int,
    controlled: Int,
    action: ActionKind = ActionKind.force,
    dispatch_jobs: Optional[DispatchJobsFn] = None,
) -> Int32:
    """Makes `num_envs` empty worlds of `max_bodies` with `observed` and `controlled` body slots each.

    Returns -1 for a size out of range or if the allocation fails. Build each scene through `world_mut`,
    fill its slots with `observe` and `control`, and end with `save_start`.
    """
    if num_envs < 1 or max_bodies < 1 or max_bodies > _MAX_BATCH_BODIES or observed < 0 or controlled < 0:
        return -1
    var obs_dim = _checked_mul(observed, OBS_PER_BODY)
    var act_dim = _checked_mul(controlled, ACT_PER_BODY)
    var body_slots = _checked_add(observed, controlled)
    var world_bytes_u64 = physics_world_required_bytes(max_bodies)
    if obs_dim < 0 or act_dim < 0 or body_slots < 0 or world_bytes_u64 == 0 or world_bytes_u64 > UInt64(_INT_MAX):
        return -1
    var world_bytes = Int(world_bytes_u64)
    var slot_count = _checked_mul(num_envs, body_slots)
    var slot_bytes = _checked_align_up(_checked_mul(slot_count, 8), 64)
    var slots = _checked_mul(num_envs, _WORLD_STRIDE)
    var obs = _checked_add(slots, slot_bytes)
    var obs_bytes = _checked_align_up(_checked_mul(_checked_mul(num_envs, obs_dim), 4), 64)
    var act = _checked_add(obs, obs_bytes)
    var act_bytes = _checked_align_up(_checked_mul(_checked_mul(num_envs, act_dim), 4), 64)
    var mask = _checked_add(act, act_bytes)
    var storage = _checked_align_up(_checked_add(mask, num_envs), 4096)
    var world_span = _checked_mul(_checked_mul(2, num_envs), world_bytes)
    var total_bytes = _checked_add(storage, world_span)
    if obs < 0 or act < 0 or mask < 0 or storage < 0 or total_bytes < 0:
        return -1
    var made = VectorizedWorld.empty()
    made._envs = num_envs
    made._observed = observed
    made._controlled = controlled
    made._action = action
    made._dispatch = dispatch_jobs
    made._world_bytes = world_bytes
    made._memory_bytes = UInt64(total_bytes)
    var memory = alloc_fn(made._memory_bytes, 64)
    if not memory:
        return -1
    made._memory = Int(memory.value())
    made._slots = made._memory + slots
    made._obs = made._memory + obs
    made._act = made._memory + act
    made._mask = made._memory + mask
    made._storage = made._memory + storage
    for i in range(slot_count):
        made._slot(0, i)[] = INVALID_BODY
    for i in range(obs, storage):
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=made._memory + i)[] = 0
    for env in range(num_envs):
        _ = physics_world_init_in_buffer(
            made.world(env), made._storage + 2 * env * made._world_bytes, UInt64(made._world_bytes), max_bodies
        )
        _ = made.save_start(env)
    batch = made^
    return 0


def physics_batch_destroy(mut batch: VectorizedWorld, free_fn: PhysicsFreeFn):
    if batch._memory != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=batch._memory), batch._memory_bytes)
    batch = VectorizedWorld.empty()
