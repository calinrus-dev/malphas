"""A generated landscape of GPU voxels, with walkers that find their way across it."""

from abi.host import VOXEL_FLAG_EMISSIVE, ParticleEmitter, VoxelInstance32
from ecs import World
from input import InputActionMap
from math import Vec3f
from scene.scene_state import scene_set_camera
from sim_runtime import sim_configure_voxels, sim_emit_particles, sim_write_voxels

from .terrain import CELL, CELLS, CORNER, LAMPS, MAX_BOULDERS, SIDE, Terrain, argb
from .walkers import WALKERS, Walkers

comptime SEED: UInt64 = 0x4D616C7068617321
# Slots of the voxels: one for each cell of the ground, then the things on it, then the walkers.
comptime PILLAR_CUBES: Int = 3
comptime PROPS: Int = MAX_BOULDERS + LAMPS + 2 * PILLAR_CUBES
comptime FIRST_WALKER: Int = CELLS + PROPS
comptime SLOTS: Int = FIRST_WALKER + WALKERS

comptime STONE = Vec3f(0.42, 0.40, 0.38)
comptime LAMP = Vec3f(1.0, 0.75, 0.35)
comptime COAT = Vec3f(0.85, 0.25, 0.15)


struct Trek(Movable):
    """The sample between ticks. It is a resource of the world, so a restart builds it again from the seed."""

    var terrain: Terrain
    var walkers: Walkers

    def __init__(out self, seed: UInt64):
        self.terrain = Terrain(seed)
        self.walkers = Walkers()

    def step(mut self, dt: Float32) -> UInt32:
        try:
            return self.walkers.step(self.terrain, dt)
        except error:
            print("WALKERS error", error)
            return 0


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    if not world.resource[Trek]():
        if not world.insert_resource(Trek(SEED)): return  # The host logs it.
        scene_set_camera(world, 0.6, 0.65, 34.0, 0.0, 3.0, 0.0)
        if sim_configure_voxels(world, SLOTS):  # Without a GPU the walkers still walk.
            _draw_terrain(world, world.resource[Trek]().value().get().terrain)
    ref trek = world.resource_mut[Trek]().value().get()
    var arrived = trek.step(dt)
    var bodies = Array[VoxelInstance32, WALKERS](fill=VoxelInstance32.empty())
    for i in range(WALKERS):
        var at = trek.walkers.places[i]
        bodies[i] = _cube(at + Vec3f(0.0, 0.35, 0.0), 0.7, argb(COAT, 1.0))
        if arrived & (UInt32(1) << UInt32(i)) != 0:
            print("WALKER", i, "arrives", at.x, at.y, at.z, flush=True)
            _ = sim_emit_particles(world, ParticleEmitter(
                at.x, at.y + 0.7, at.z, 0.2, 0.0, 1.0, 0.0, 3.0, 4.0, 1.6, 0.5, 0.03, 0.6, 1.2, 4.0, 1.0, 0.4, at.y, 0.02, 400,
            ))
    _ = sim_write_voxels(world, FIRST_WALKER, Span(bodies))


def _draw_terrain(world: World, terrain: Terrain):
    """Writes what stands still. Empty slots stay hidden."""
    for row in range(SIDE):
        var cubes = Array[VoxelInstance32, SIDE](fill=VoxelInstance32.empty())
        for column in range(SIDE):
            var i = row * SIDE + column
            var center = Vec3f(
                CORNER.x + (Float32(column) + 0.5) * CELL, terrain.heights[i] - 0.5 * CELL, CORNER.z + (Float32(row) + 0.5) * CELL,
            )
            cubes[column] = _cube(center, CELL, terrain.colors[i])
        _ = sim_write_voxels(world, row * SIDE, Span(cubes))

    var props = Array[VoxelInstance32, PROPS](fill=VoxelInstance32.empty())
    for i in range(terrain.boulder_count):
        props[i] = _cube(terrain.boulders[i] + Vec3f(0.0, 0.4, 0.0), 1.1, argb(STONE, 0.8))
    for i in range(LAMPS):
        props[MAX_BOULDERS + i] = _cube(terrain.lamps[i] + Vec3f(0.0, 0.15, 0.0), 0.3, argb(LAMP, 1.0), VOXEL_FLAG_EMISSIVE)
    for i in range(2 * PILLAR_CUBES):
        var lift = Vec3f(0.0, Float32(i % PILLAR_CUBES) + 0.5, 0.0)
        props[MAX_BOULDERS + LAMPS + i] = _cube(terrain.pillars[i // PILLAR_CUBES] + lift, 1.0, argb(STONE, 1.0))
    _ = sim_write_voxels(world, CELLS, Span(props))


def _cube(center: Vec3f, size: Float32, color: UInt32, flags: UInt32 = 0) -> VoxelInstance32:
    return VoxelInstance32(center.x, center.y, center.z, size, color, 0, 0, flags)
