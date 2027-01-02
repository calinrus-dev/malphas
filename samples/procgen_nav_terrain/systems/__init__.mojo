"""A generated landscape of GPU voxels that blasts can dig, with walkers that find their way across it."""

from abi.host import VOXEL_FLAG_EMISSIVE, ParticleEmitter, VoxelInstance32
from audio import AUDIO_MAT_STONE
from ecs import Entity, Mut, Read, World
from input import INPUT_KEY_SPACE, INPUT_PAD_BTN_A, InputActionMap
from math import Vec3f
from scene.scene_state import scene_set_camera
from sim_runtime import (
    find_role, sim_bind_input, sim_configure_voxels, sim_contacts, sim_cues, sim_emit_particles, sim_set_velocity, sim_set_voxel_collider,
    sim_spawn, sim_write_voxels,
)

from .terrain import (
    CELL, CELLS, CHUNKS, CHUNK_SIDE, CORNER, LAMPS, LAYERS, MAX_BOULDERS, SIDE, Crater, Terrain, argb,
)
from .walkers import WALKERS, Walker, Walkers

comptime SEED: UInt64 = 0x4D616C7068617321
comptime ACTION_BLAST: Int = 0
comptime MAX_FRAGMENTS: Int = 64  # One more takes the place of the oldest.
# Slots of the voxels: one for each cell of the ground, then the things on it, then the walkers.
comptime PILLAR_CUBES: Int = 3
comptime PROPS: Int = MAX_BOULDERS + LAMPS + 2 * PILLAR_CUBES
comptime FIRST_WALKER: Int = CELLS + PROPS
comptime SLOTS: Int = FIRST_WALKER + WALKERS
comptime LANDING_SPEED: Float32 = 1.5  # In m/s. A fragment that hits at less raises no dust

comptime STONE = Vec3f(0.42, 0.40, 0.38)
comptime LAMP = Vec3f(1.0, 0.75, 0.35)
comptime COAT = Vec3f(0.85, 0.25, 0.15)


struct Trek(Movable):
    """The sample between ticks. It is a resource of the world, so a restart builds it again from the seed."""

    var terrain: Terrain
    var walkers: Walkers
    var blasts: Int
    var fragments: Array[Entity, MAX_FRAGMENTS]
    var thrown: Int

    def __init__(out self, seed: UInt64):
        self.terrain = Terrain(seed)
        self.walkers = Walkers()
        self.blasts = 0
        self.fragments = Array[Entity, MAX_FRAGMENTS](fill=Entity.INVALID)
        self.thrown = 0

    def blast(mut self) -> Crater:
        """Digs under the walkers in turn, and gives them the new ground to plan on."""
        var crater = self.terrain.dig(self.walkers.places[self.blasts % WALKERS])
        self.blasts += 1
        try:
            self.terrain.bake()
        except error:
            print("TERRAIN error", error)
        return crater^

    def keep_fragment(mut self, fragment: Entity) -> Entity:
        """Returns the one that has to go for it."""
        var slot = self.thrown % MAX_FRAGMENTS
        var old = self.fragments[slot]
        self.fragments[slot] = fragment
        self.thrown += 1
        return old

    def step(mut self, dt: Float32) -> UInt32:
        try:
            return self.walkers.step(self.terrain, dt)
        except error:
            print("WALKERS error", error)
            return 0


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    if not world.resource[Trek]():
        if not world.insert_resource(Trek(SEED)): return  # The host logs it.
        _spawn_walkers(world)
        scene_set_camera(world, 0.6, 0.65, 34.0, 0.0, 3.0, 0.0)
        var map = InputActionMap.empty()
        _ = map.bind_key_action(ACTION_BLAST, INPUT_KEY_SPACE)
        _ = map.bind_gamepad_action(ACTION_BLAST, INPUT_PAD_BTN_A)
        _ = sim_bind_input(world, map)
        _set_chunks(world, (UInt32(1) << UInt32(CHUNKS)) - 1)
        if sim_configure_voxels(world, SLOTS):  # Without a GPU the walkers still walk.
            _draw_terrain(world, world.resource[Trek]().value().get().terrain)
    elif keys.action_just_pressed(ACTION_BLAST):
        _blast(world)
    _raise_dust(world)
    ref trek = world.resource_mut[Trek]().value().get()
    var arrived = trek.step(dt)
    var places = trek.walkers.places.copy()
    _move_walkers(world, places)
    _draw_walkers(world)
    for i in range(WALKERS):
        if arrived & (UInt32(1) << UInt32(i)) != 0:
            var at = places[i]
            print("WALKER", i, "arrives", at.x, at.y, at.z, flush=True)
            _ = sim_emit_particles(world, ParticleEmitter(
                at.x, at.y + 0.7, at.z, 0.2, 0.0, 1.0, 0.0, 3.0, 4.0, 1.6, 0.5, 0.03, 0.6, 1.2, 4.0, 1.0, 0.4, at.y, 0.02, 400,
            ))


def _set_chunks(mut world: World, chunks: UInt32):
    """Gives the ground objects of the scene the voxels of the chunks whose bits are set."""
    var names: Array[StaticString, CHUNKS] = ["ground_0", "ground_1", "ground_2", "ground_3"]
    for chunk in range(CHUNKS):
        var ground = find_role(world, names[chunk])
        if (chunks >> UInt32(chunk)) & 1 == 0 or not ground:
            continue
        var solid = world.resource[Trek]().value().get().terrain.chunk_voxels(chunk)
        if not sim_set_voxel_collider(world, ground.value(), Span(solid), CHUNK_SIDE, LAYERS, CHUNK_SIDE):
            print("GROUND has no collider in chunk", chunk, flush=True)


def _blast(mut world: World):
    """Opens a crater and throws its voxels up. Physics takes the new ground and the fragments in the same step."""
    var crater = world.resource_mut[Trek]().value().get().blast()
    print("BLAST", crater.center.x, crater.center.y, crater.center.z, flush=True)
    _set_chunks(world, crater.chunks)
    _draw_terrain(world, world.resource[Trek]().value().get().terrain)
    for i in range(crater.loose_count):
        var made = sim_spawn(world, "fragment", crater.loose[i], 0.0)
        if not made:
            break
        var away = crater.loose[i] - crater.center
        _ = sim_set_velocity(world, made.value(), Vec3f(0.5 * away.x, 3.0 + away.y, 0.5 * away.z))
        var oldest = world.resource_mut[Trek]().value().get().keep_fragment(made.value())
        _ = world.despawn(oldest)
    var sounds = sim_cues(world)
    if sounds: _ = sounds.value()[].strike(AUDIO_MAT_STONE, crater.center, 1.8, 0.5)


def _raise_dust(world: World):
    """Puffs where fragments hit the ground or each other. Nothing else in the scene has a body that moves."""
    for contact in sim_contacts(world):
        if contact.speed < LANDING_SPEED: continue
        var at = contact.point
        _ = sim_emit_particles(world, ParticleEmitter(
            at.x, at.y + 0.05, at.z, 0.15, 0.0, 1.0, 0.0, 0.8, 0.35, 0.28, 0.2, 0.025, 0.6, 0.8, 1.0, 1.5, 0.3, at.y, 0.02, 24,
        ))


def _spawn_walkers(mut world: World):
    while True:
        var stale = Array[Entity, WALKERS](fill=Entity.INVALID)
        var count = 0
        var old = world.query[Read[Walker]]()
        for slab in old.read_slabs(world):
            var ents = slab.entities()
            for i in range(len(ents)):
                if count == WALKERS:
                    break
                stale[count] = ents[i]
                count += 1
            if count == WALKERS:
                break
        if count == 0:
            break
        for i in range(count):
            _ = world.despawn(stale[i])
    var crowd = Array[Walker, WALKERS](fill=Walker(0.0, 0.0, 0.0, 0))
    for i in range(WALKERS):
        crowd[i].slot = UInt32(i)
    var ids = Array[Entity, WALKERS](fill=Entity.INVALID)
    _ = world.spawn_batch_into[Walker](Span(crowd), Span(ids))


def _move_walkers(mut world: World, places: Array[Vec3f, WALKERS]):
    var moved = world.query[Mut[Walker]]()
    for slab in moved.slabs(world):
        var slot = slab.col[Walker, "slot", DType.uint32]()
        var x = slab.mut_col[Walker, "x"]()
        var y = slab.mut_col[Walker, "y"]()
        var z = slab.mut_col[Walker, "z"]()
        for i in range(len(slab)):
            var at = places[Int(slot[i])]
            x[i] = at.x
            y[i] = at.y
            z[i] = at.z


def _draw_walkers(mut world: World):
    var bodies = Array[VoxelInstance32, WALKERS](fill=VoxelInstance32.empty())
    var drawn = world.query[Read[Walker]]()
    for slab in drawn.read_slabs(world):
        var slot = slab.col[Walker, "slot", DType.uint32]()
        var x = slab.col[Walker, "x"]()
        var y = slab.col[Walker, "y"]()
        var z = slab.col[Walker, "z"]()
        for i in range(len(slab)):
            bodies[Int(slot[i])] = _cube(Vec3f(x[i], y[i] + 0.35, z[i]), 0.7, argb(COAT, 1.0))
    _ = sim_write_voxels(world, FIRST_WALKER, Span(bodies))


def _draw_terrain(world: World, terrain: Terrain):
    """Writes what stands still until a blast. Empty slots stay hidden."""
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
        props[i] = _cube(terrain.on_ground(terrain.boulders[i]) + Vec3f(0.0, 0.4, 0.0), 1.1, argb(STONE, 0.8))
    for i in range(LAMPS):
        var lamp = terrain.on_ground(terrain.lamps[i]) + Vec3f(0.0, 0.15, 0.0)
        props[MAX_BOULDERS + i] = _cube(lamp, 0.3, argb(LAMP, 1.0), VOXEL_FLAG_EMISSIVE)
    for i in range(2 * PILLAR_CUBES):
        var lift = Vec3f(0.0, Float32(i % PILLAR_CUBES) + 0.5, 0.0)
        props[MAX_BOULDERS + LAMPS + i] = _cube(terrain.on_ground(terrain.pillars[i // PILLAR_CUBES]) + lift, 1.0, argb(STONE, 1.0))
    _ = sim_write_voxels(world, CELLS, Span(props))


def _cube(center: Vec3f, size: Float32, color: UInt32, flags: UInt32 = 0) -> VoxelInstance32:
    return VoxelInstance32(center.x, center.y, center.z, size, color, 0, 0, flags)
