"""Environments with a ball that takes a force and a box: physics steps them and ECS rows count their episodes."""

from std.ffi import external_call
from std.math import isfinite
from std.memory import unsafe_memset_zero
from std.sys import size_of
from ecs import Mut, PagePtr, Query, World
from math import Vec3f
from physics import BodyDesc, VectorizedWorld, physics_batch_destroy, physics_batch_init, physics_spawn_body

comptime EPISODE_STEPS: Int32 = 240


def alloc(size: UInt64, align: UInt32) abi("C") -> Optional[PagePtr]:
    var bytes = (size + UInt64(align) - 1) & ~(UInt64(align) - 1)
    var memory = external_call["aligned_alloc", Optional[PagePtr]](UInt64(align), bytes)
    if memory:
        unsafe_memset_zero(memory.value().unsafe_bitcast[UInt8](), Int(bytes))
    return memory


def free(memory: PagePtr, size: UInt64) abi("C"):
    external_call["free", NoneType](memory)


@fieldwise_init
struct Episode(TrivialRegisterPassable):
    var env: Int32; var steps: Int32


@fieldwise_init
struct SimArrays(TrivialRegisterPassable):
    """Addresses of f32[num_envs, obs_dim], f32[num_envs, act_dim] and u8[num_envs]. They never change."""
    var obs: UInt64; var act: UInt64; var reset_mask: UInt64
    var num_envs: UInt32; var obs_dim: UInt32; var act_dim: UInt32; var reserved: UInt32


struct SimBatch(Movable):
    var world: World
    var episodes: Query[Mut[Episode]]
    var batch: VectorizedWorld

    def __init__(out self, num_envs: Int) raises:
        try:
            self.world = World.create(alloc, free, max_entities=num_envs + 1)  # Entity 0 is reserved
        except:
            raise Error("out of memory")
        self.episodes = self.world.query[Mut[Episode]]()
        self.batch = VectorizedWorld.empty()
        for env in range(num_envs):
            if not self.world.spawn(Episode(Int32(env), 0)).is_valid():
                raise Error("out of memory")
        if physics_batch_init(self.batch, alloc, num_envs, max_bodies=8, observed=2, controlled=1) != 0:
            raise Error("out of memory")
        for env in range(num_envs):
            ref scene = self.batch.world_mut(env)
            scene.sleep_delay_sec = 1e9  # A body asleep reports no contact impulse
            _ = physics_spawn_body(scene, BodyDesc.static_plane(Vec3f(0, 0, 0), Vec3f(0, 1, 0)))
            var ball = physics_spawn_body(scene, BodyDesc.dynamic_sphere(Vec3f(0, 0.5, 0), 0.5))
            var box = physics_spawn_body(scene, BodyDesc.dynamic_box(Vec3f(2, 0.5, 0), Vec3f(0.5, 0.5, 0.5)))
            _ = self.batch.observe(env, 0, ball) and self.batch.observe(env, 1, box)
            _ = self.batch.control(env, 0, ball) and self.batch.save_start(env)

    def __deinit__(deinit self):
        physics_batch_destroy(self.batch, free)

    def step(mut self, dt: Float32, substeps: Int):
        """Steps every environment and marks in the reset mask the ones whose episode ran out."""
        self.batch.step(dt, substeps)
        var mask = self.batch.reset_mask_ptr()
        for row in self.episodes.iter(self.world):
            var episode = row.get[Episode]()
            episode.steps += 1
            row.set(episode)
            if episode.steps >= EPISODE_STEPS:
                mask[unsafe_offset=Int(episode.env)] = 1

    def reset(mut self) -> Int:
        """Restarts the environments marked by `step` or by the host, and clears their marks."""
        var mask = self.batch.reset_mask_ptr()
        for row in self.episodes.iter(self.world):
            var env = row.get[Episode]().env
            if mask[unsafe_offset=Int(env)] != 0:
                row.set(Episode(env, 0))
        return self.batch.reset_masked()


@export("sim_batch_create")
def sim_batch_create(num_envs: UInt32) abi("C") -> Optional[PagePtr]:
    if num_envs < 1 or num_envs > 4096:
        return None
    var memory = alloc(UInt64(size_of[SimBatch]()), 64)
    try:
        if memory:
            memory.value().unsafe_bitcast[SimBatch]().unsafe_write(SimBatch(Int(num_envs)))
        return memory
    except:
        free(memory.value(), 0)
        return None


@export("sim_batch_destroy")
def sim_batch_destroy(sim: PagePtr) abi("C"):
    sim.unsafe_bitcast[SimBatch]().unsafe_deinit_pointee()
    free(sim, 0)


@export("sim_batch_arrays")
def sim_batch_arrays(sim: PagePtr, out_arrays: Pointer[SimArrays, MutAnyOrigin]) abi("C"):
    ref b = sim.unsafe_bitcast[SimBatch]()[].batch
    out_arrays[] = SimArrays(
        UInt64(Int(b.obs_data_ptr())), UInt64(Int(b.act_data_ptr())), UInt64(Int(b.reset_mask_ptr())),
        UInt32(b.num_envs()), UInt32(b.obs_dim()), UInt32(b.act_dim()), 0,
    )


@export("sim_batch_step")
def sim_batch_step(sim: PagePtr, dt: Float32, substeps: UInt32) abi("C") -> Int32:
    if not isfinite(dt) or dt <= 0.0 or substeps < 1:
        return -1
    sim.unsafe_bitcast[SimBatch]()[].step(dt, Int(substeps))
    return 0


@export("sim_batch_reset")
def sim_batch_reset(sim: PagePtr) abi("C") -> UInt32:
    return UInt32(sim.unsafe_bitcast[SimBatch]()[].reset())
