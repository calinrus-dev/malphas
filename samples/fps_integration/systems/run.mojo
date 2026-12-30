"""Progress of a game. It goes on in the next scene and into a saved game. The world keeps the positions."""

from std.hash import Hasher
from ecs import SavedState, SessionState, StateReader, StateWriter
from math.vec import Vec3f

comptime YARD: UInt32 = 1
comptime VAULT: UInt32 = 2
comptime FOES: Int = 3
comptime FOE_HEALTH: UInt8 = 3
comptime FULL_HEALTH: UInt32 = 100


struct Run(Movable, SavedState, SessionState):
    """Without this resource there is no game, and the title shows."""

    comptime STATE_NAME: StaticString = "fps.run"
    var level: UInt32  # 0 until the first tick in a scene
    var kills: UInt32
    var health: UInt32
    var yaw: Float32
    var pitch: Float32
    var foes: Array[UInt8, FOES]  # Health of the objects with the roles foe_0, foe_1 and foe_2

    def __init__(out self):
        self.level = 0
        self.kills = 0
        self.health = FULL_HEALTH
        self.yaw = 0.0
        self.pitch = 0.0
        self.foes = Array[UInt8, FOES](fill=0)

    def __init__(out self, mut data: StateReader):
        self.level = data.read[UInt32]()
        self.kills = data.read[UInt32]()
        self.health = data.read[UInt32]()
        self.yaw = data.read[Float32]()
        self.pitch = data.read[Float32]()
        self.foes = Array[UInt8, FOES](fill=0)
        data.read_bytes(Span(self.foes))

    def save(self, mut data: StateWriter):
        data.write(self.level)
        data.write(self.kills)
        data.write(self.health)
        data.write(self.yaw)
        data.write(self.pitch)
        data.write_bytes(Span(self.foes))

    def __hash__(self, mut hasher: Some[Hasher]):
        self.level.__hash__(hasher); self.kills.__hash__(hasher); self.health.__hash__(hasher)
        self.yaw.__hash__(hasher); self.pitch.__hash__(hasher)
        for i in range(FOES): self.foes[i].__hash__(hasher)

    def cleared(self) -> Bool:
        return self.foes[0] == 0 and self.foes[1] == 0 and self.foes[2] == 0

    def report(self, at: Vec3f):
        print(
            "STATE", self.level, at.x, at.y, at.z, self.yaw, self.pitch, self.health, self.kills,
            self.foes[0], self.foes[1], self.foes[2], flush=True,
        )
