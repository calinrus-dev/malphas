"""Progress of a game, which goes on in the next scene and into a saved game, and the foes, which are objects of the world."""

from std.hash import Hasher
from ecs import Entity, PersistedComponent, Read, SavedState, SessionState, StateReader, StateWriter, World
from math.vec import Vec3f

comptime YARD: UInt32 = 1
comptime VAULT: UInt32 = 2
comptime WAVES: UInt32 = 2  # In each scene
comptime MAX_FOES: Int = 4  # At once. Beyond 64 animated objects of a pack, the others would share a pose
comptime MAX_CORPSES: Int = 4  # At once. The engine poses 16 ragdolls, and the bodies of a corpse stop shots and the player
comptime FOE_HEALTH: UInt32 = 3
comptime FULL_HEALTH: UInt32 = 100


@fieldwise_init
struct Foe(Copyable, Movable, PersistedComponent, TrivialRegisterPassable):
    """A copy of the template `foe`, which has no such component itself."""

    comptime COMPONENT_NAME: StaticString = "fps.Foe"
    var health: UInt32
    var shown: Float32  # What its bar shows, from 0 to 1


@fieldwise_init
struct Corpse(Copyable, Movable, PersistedComponent, TrivialRegisterPassable):
    """A copy of the template `fallen`, in place of a dead foe."""

    comptime COMPONENT_NAME: StaticString = "fps.Corpse"
    var kill: UInt32  # `Run.kills` at its death, which tells the oldest


struct Squad(Movable):
    """The foes alive now. Its copy of the handles lets a loop change the world, which one over the query cannot."""

    var foes: Array[Entity, MAX_FOES]
    var count: Int

    def __init__(out self, mut world: World):
        self.foes = Array[Entity, MAX_FOES](fill=Entity.INVALID)
        self.count = 0
        var alive = world.query[Read[Foe]]()
        for row in alive.read_iter(world):
            self.foes[self.count] = row.entity()
            self.count += 1


struct Run(Movable, SavedState, SessionState):
    """Without this resource there is no game, and the title shows."""

    comptime STATE_NAME: StaticString = "fps.run"
    var level: UInt32  # 0 until the first tick in a scene
    var kills: UInt32
    var health: UInt32
    var yaw: Float32
    var pitch: Float32
    var wave: UInt32  # Of this scene, from 1

    def __init__(out self):
        self.level = 0
        self.kills = 0
        self.health = FULL_HEALTH
        self.yaw = 0.0
        self.pitch = 0.0
        self.wave = 0

    def __init__(out self, mut data: StateReader):
        """A save from before the waves is one byte short, so the engine drops it, says so and the title shows."""
        self.level = data.read[UInt32]()
        self.kills = data.read[UInt32]()
        self.health = data.read[UInt32]()
        self.yaw = data.read[Float32]()
        self.pitch = data.read[Float32]()
        self.wave = data.read[UInt32]()

    def save(self, mut data: StateWriter):
        data.write(self.level)
        data.write(self.kills)
        data.write(self.health)
        data.write(self.yaw)
        data.write(self.pitch)
        data.write(self.wave)

    def __hash__(self, mut hasher: Some[Hasher]):
        self.level.__hash__(hasher); self.kills.__hash__(hasher); self.health.__hash__(hasher)
        self.yaw.__hash__(hasher); self.pitch.__hash__(hasher); self.wave.__hash__(hasher)

    def report(self, at: Vec3f, left: Int):
        """`left` is how many foes are alive."""
        print(
            "STATE", self.level, at.x, at.y, at.z, self.yaw, self.pitch, self.health, self.kills, self.wave, left, flush=True,
        )
