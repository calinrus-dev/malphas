"""Trigger volumes, checkpoints, collectibles and jump timing. Sets of triggers are 64-bit masks indexed by trigger ID."""

from std.bit import count_leading_zeros, count_trailing_zeros, pop_count
from std.math import isfinite
from math.vec import Vec3f

comptime MAX_TRIGGERS: Int = 64
comptime TIMER_SLOP: Float32 = 1e-4  # Above the rounding of summed steps, so a window ends on the same tick at any rate


@always_inline
def _bit(trigger: Int) -> UInt64:
    return UInt64(1) << UInt64(trigger)


@fieldwise_init
struct TriggerContacts(Copyable, Movable, TrivialRegisterPassable):
    """Triggers that one actor touches. Keep one per actor and pass it to each `TriggerSystem.update`."""

    var inside: UInt64
    var entered: UInt64
    var exited: UInt64

    @staticmethod
    def none() -> Self:
        return Self(0, 0, 0)

    def stayed(self) -> UInt64:
        return self.inside & ~self.entered


struct TriggerSystem(Copyable, Movable):
    """Fixed set of up to `MAX_TRIGGERS` volumes. Each one is a box grown by a radius, and a sphere has an empty box."""

    var count: Int
    var _center: Array[Vec3f, MAX_TRIGGERS]
    var _half: Array[Vec3f, MAX_TRIGGERS]
    var _radius: Array[Float32, MAX_TRIGGERS]

    def __init__(out self):
        self.count = 0
        self._center = Array[Vec3f, MAX_TRIGGERS](fill=Vec3f(0.0, 0.0, 0.0))
        self._half = Array[Vec3f, MAX_TRIGGERS](fill=Vec3f(0.0, 0.0, 0.0))
        self._radius = Array[Float32, MAX_TRIGGERS](fill=0.0)

    def add_box(mut self, center: Vec3f, half_extents: Vec3f) -> Optional[Int]:
        """ID of the new volume, or none when the set is full."""
        return self._add(center, half_extents, 0.0)

    def add_sphere(mut self, center: Vec3f, radius: Float32) -> Optional[Int]:
        """ID of the new volume, or none when the set is full."""
        return self._add(center, Vec3f(0.0, 0.0, 0.0), radius)

    def _add(mut self, center: Vec3f, half: Vec3f, radius: Float32) -> Optional[Int]:
        if self.count == MAX_TRIGGERS:
            return None
        var trigger = self.count
        self._center[trigger] = center
        self._half[trigger] = half
        self._radius[trigger] = radius
        self.count += 1
        return trigger

    def update(self, mut contacts: TriggerContacts, position: Vec3f, radius: Float32 = 0.0):
        """Moves an actor with a bounding sphere of `radius` to `position`. Touching a surface counts as inside."""
        if not (isfinite(position.x) and isfinite(position.y) and isfinite(position.z) and isfinite(radius)):
            return
        var inside = UInt64(0)
        for i in range(self.count):
            var d = position - self._center[i]
            var h = self._half[i]
            var gap = Vec3f(max(abs(d.x) - h.x, 0.0), max(abs(d.y) - h.y, 0.0), max(abs(d.z) - h.z, 0.0))
            var reach = self._radius[i] + radius
            # As an `fma`, or a touch at the limit would depend on the products that the compiler fuses.
            if reach >= 0.0 and gap.x.fma(gap.x, gap.y.fma(gap.y, gap.z * gap.z)) <= reach * reach:
                inside |= _bit(i)
        contacts = TriggerContacts(inside, inside & ~contacts.inside, contacts.inside & ~inside)


@fieldwise_init
struct RespawnPose(Copyable, Movable, TrivialRegisterPassable):
    var position: Vec3f
    var yaw: Float32


struct CheckpointTracker(Copyable, Movable):
    """Respawn pose of the furthest checkpoint reached. A higher trigger ID is further, so walking back keeps progress."""

    var active: Optional[Int]
    var _start: RespawnPose
    var _poses: Array[RespawnPose, MAX_TRIGGERS]
    var _members: UInt64

    def __init__(out self, start: RespawnPose):
        self.active = None
        self._start = start
        self._poses = Array[RespawnPose, MAX_TRIGGERS](fill=start)
        self._members = 0

    def add(mut self, trigger: Int, pose: RespawnPose):
        if trigger < 0 or trigger >= MAX_TRIGGERS:
            return
        self._poses[trigger] = pose
        self._members |= _bit(trigger)

    def visit(mut self, entered: UInt64) -> Bool:
        """Takes the `entered` mask of an actor and returns whether it advanced the respawn pose."""
        var ahead = entered & self._members
        if self.active:
            ahead &= ~UInt64(0) << UInt64(self.active.value()) << 1
        if ahead == 0:
            return False
        self.active = MAX_TRIGGERS - 1 - Int(count_leading_zeros(ahead))
        return True

    def respawn(self) -> RespawnPose:
        return self._poses[self.active.value()] if self.active else self._start

    def reset(mut self):
        self.active = None


struct CollectibleSet(Copyable, Movable):
    """Pickups that each count once until `reset`."""

    var score: UInt32
    var collected: UInt64
    var _members: UInt64
    var _values: Array[UInt32, MAX_TRIGGERS]

    def __init__(out self):
        self.score = 0
        self.collected = 0
        self._members = 0
        self._values = Array[UInt32, MAX_TRIGGERS](fill=0)

    def add(mut self, trigger: Int, value: UInt32 = 1):
        if trigger < 0 or trigger >= MAX_TRIGGERS:
            return
        self._values[trigger] = value
        self._members |= _bit(trigger)

    def collect(mut self, entered: UInt64) -> UInt64:
        """Takes the `entered` mask of an actor and returns the pickups that it collected now."""
        var fresh = entered & self._members & ~self.collected
        self.collected |= fresh
        var left = fresh
        while left != 0:
            self.score += self._values[Int(count_trailing_zeros(left))]
            left &= left - 1
        return fresh

    def is_collected(self, trigger: Int) -> Bool:
        if trigger < 0 or trigger >= MAX_TRIGGERS:
            return False
        return self.collected & _bit(trigger) != 0

    def collected_count(self) -> Int:
        return Int(pop_count(self.collected))

    def total_count(self) -> Int:
        return Int(pop_count(self._members))

    def reset(mut self):
        self.collected = 0
        self.score = 0


struct JumpAssist(Copyable, Movable, TrivialRegisterPassable):
    """Accepts a jump shortly after the actor leaves the ground, and a press shortly before it lands."""

    var coyote_window: Float32
    var buffer_window: Float32
    var coyote_left: Float32
    var buffer_left: Float32

    def __init__(out self, coyote_window: Float32 = 0.1, buffer_window: Float32 = 0.12):
        self.coyote_window = coyote_window
        self.buffer_window = buffer_window
        self.coyote_left = 0.0
        self.buffer_left = 0.0

    def step(mut self, grounded: Bool, jump_pressed: Bool, dt: Float32) -> Bool:
        """Whether the actor jumps on this tick. A ground probe can still touch the floor just after takeoff: pass
        `grounded` as false while the actor rises, or that contact opens a second coyote window."""
        self.coyote_left = self.coyote_window if grounded else self.coyote_left - dt
        self.buffer_left = self.buffer_window if jump_pressed else self.buffer_left - dt
        var may_jump = grounded or self.coyote_left > TIMER_SLOP
        var wants_jump = jump_pressed or self.buffer_left > TIMER_SLOP
        if not (may_jump and wants_jump):
            return False
        self.coyote_left = 0.0
        self.buffer_left = 0.0
        return True
