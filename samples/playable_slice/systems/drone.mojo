"""A sentry drone: it patrols three posts, follows a player it sees and backs off from one who comes too close."""

from std.math import sqrt
from std.sys import size_of
from ecs.world import EcsWorld, ecs_get_pos_checked, ecs_register_resource, ecs_set_local_pos
from math.vec import Vec3f
from nav import NavAgentShape, NavGrid, NavNode, NavPathStatus, NavScratch, nav_find_path
from physics import BODY_FLAG_ALIVE, PhysicsWorld
from scene.gpu_slots import scene_resource
from scene.scene_refs import ecs_resolve_role, ecs_role_hash_bytes
from tween import Spring, SpringFloat

comptime DRONE_RESOURCE_HASH: UInt64 = 0x534C49434544524E  # "SLICEDRN"
comptime ROLE: StaticString = "drone"
# Straight lines between the posts cross the two pillars of the room.
comptime POST_COUNT: Int = 3
comptime POSTS: Array[Vec3f, POST_COUNT] = [Vec3f(-4.1, 0.0, -3.0), Vec3f(0.0, 0.0, -2.9), Vec3f(4.1, 0.0, -2.8)]
comptime HOVER_Y: Float32 = 1.0
# It floats over the clay step, which is 0.3 m high.
comptime SHAPE = NavAgentShape(radius=0.29, height=1.4, step_height=0.35)
comptime SIDE: Int = 40
comptime CELL: Float32 = 0.25
comptime CORNER = Vec3f(-5.0, 0.0, -5.0)
comptime MAX_TURNS: Int = 16

comptime THINK_PERIOD: Float32 = 0.25
comptime SIGHT: Float32 = 2.5
comptime LOSE_SIGHT: Float32 = 4.0
comptime FOLLOW_DISTANCE: Float32 = 1.8
comptime TOO_CLOSE: Float32 = 1.2
comptime CLOSEST: Float32 = 1.5  # Where a chase stops however long the frame, so that it never ends in an evasion.
comptime BRAKES = Spring(frequency_hz=3.0)
comptime SAFE_DISTANCE: Float32 = 3.2
comptime REPORT_STEP: Float32 = 0.25  # Print a line whenever the drone moves by this much.


enum DroneMode(Copyable, Movable, Equatable):
    case patrol
    case chase
    case evade

    def label(self) -> StaticString:
        match self:
            case .patrol: return "patrol"
            case .chase: return "chase"
            case .evade: return "evade"

    def speed(self) -> Float32:
        match self:
            case .patrol: return 1.8
            case .chase: return 2.6
            case .evade: return 4.5


struct SliceDrone(Copyable, Movable):
    """Where the drone is and the path it follows. It is a resource of the world, so a restart clears it."""

    var position: Vec3f
    var reported: Vec3f
    var mode: DroneMode
    var post: Int
    var path: Array[Vec3f, MAX_TURNS]
    var path_count: Int
    var path_next: Int
    var think_in: Float32
    var speed: SpringFloat

    def __init__(out self, position: Vec3f):
        self.position = Vec3f(position.x, 0.0, position.z)
        self.reported = self.position
        self.mode = DroneMode.patrol
        self.post = 1
        self.path = Array[Vec3f, MAX_TURNS](fill=self.position)
        self.path_count = 0
        self.path_next = 0
        self.think_in = 0.0
        self.speed = SpringFloat(0.0)

    def tick(mut self, physics: PhysicsWorld, player: Vec3f, dt: Float32):
        self.think_in -= dt
        var arrived = self.path_next == self.path_count
        if arrived and self.mode == DroneMode.patrol and _gap(self.position, _post(self.post)) < 0.1:
            self.post = (self.post + 1) % POST_COUNT
            self.think_in = 0.0
        if self.think_in <= 0.0:
            self.think_in = THINK_PERIOD
            self._think(physics, player)

        var holding = self.mode == DroneMode.chase and _gap(self.position, player) < FOLLOW_DISTANCE
        self.speed.advance(Float32(0.0) if holding else self.mode.speed(), BRAKES.step(dt))
        var left = self.speed.value * dt
        if self.mode == DroneMode.chase:
            left = min(left, max(_gap(self.position, player) - CLOSEST, 0.0))
        while left > 0.0 and self.path_next < self.path_count:
            var to = self.path[self.path_next] - self.position
            var length = _gap(self.path[self.path_next], self.position)
            if length <= left:
                self.position = self.path[self.path_next]
                self.path_next += 1
            else:
                self.position = self.position + to * (left / length)
            left -= length
        if _gap(self.position, self.reported) >= REPORT_STEP:
            self._report()

    def _think(mut self, physics: PhysicsWorld, player: Vec3f):
        """Chooses the mode and plans a new path around the bodies where they are now."""
        var cells = Array[UInt32, SIDE * SIDE](fill=0)
        var nodes = Array[NavNode, SIDE * SIDE](fill=NavNode.empty())
        try:
            var grid = NavGrid(Span(cells), SIDE, SIDE, CORNER, CELL)
            for i in range(physics.high_water):
                if physics.flags_span()[i] & BODY_FLAG_ALIVE != 0:
                    grid.block_aabb(
                        _corner(physics, physics.off_min_x, physics.off_min_y, physics.off_min_z, i),
                        _corner(physics, physics.off_max_x, physics.off_max_y, physics.off_max_z, i), SHAPE,
                    )
            grid.build()

            var gap = _gap(self.position, player)
            var before = self.mode.copy()
            var fleeing = self.mode == DroneMode.evade and self.path_next < self.path_count
            if gap < TOO_CLOSE or (fleeing and gap < SAFE_DISTANCE):
                self.mode = DroneMode.evade
            elif gap < (LOSE_SIGHT if self.mode == DroneMode.chase else SIGHT) and grid.line_open(self.position, player):
                self.mode = DroneMode.chase
            else:
                self.mode = DroneMode.patrol
            var goal = player
            if self.mode == DroneMode.patrol:
                goal = _post(self.post)
            elif self.mode == DroneMode.evade:
                goal = _refuge(self.position, player)

            var scratch = NavScratch(Span(nodes))
            var found = nav_find_path(grid, scratch, self.position, goal, Span(self.path))
            # Without a path, as when the player stands on a pillar, it hovers and asks again.
            self.path_count = found.count if found.status == NavPathStatus.found else 0
            self.path_next = 0
            if self.mode != before:
                self._report()
        except error:
            print("DRONE error", error)

    def _report(mut self):
        self.reported = self.position
        print("DRONE", self.mode.label(), self.position.x, self.position.z, self.post, self.path_count, flush=True)


def _gap(a: Vec3f, b: Vec3f) -> Float32:
    var x = a.x - b.x
    var z = a.z - b.z
    return sqrt(x * x + z * z)


def _post(index: Int) -> Vec3f:
    return materialize[POSTS]()[index]


def _refuge(drone: Vec3f, player: Vec3f) -> Vec3f:
    """The post farthest from the player among those that the drone reaches first, or else the one that it loses by least."""
    var best = _post(0)
    var best_score = -Float32.max
    for i in range(POST_COUNT):
        var away = _gap(player, _post(i))
        var lead = away - _gap(drone, _post(i))
        var score = away if lead > 0.0 else lead
        if score > best_score:
            best = _post(i)
            best_score = score
    return best


def _corner(physics: PhysicsWorld, x: Int, y: Int, z: Int, body: Int) -> Vec3f:
    return Vec3f(
        physics.f32_col(x)[unsafe_offset=body], physics.f32_col(y)[unsafe_offset=body],
        physics.f32_col(z)[unsafe_offset=body],
    )


def tick_drone(mut world: EcsWorld, physics: PhysicsWorld, player: Vec3f, dt: Float32):
    var entity = ecs_resolve_role(world, ecs_role_hash_bytes(ROLE.unsafe_ptr(), ROLE.byte_length()))
    if not scene_resource[SliceDrone](world, DRONE_RESOURCE_HASH):
        var at = Vec3f(0.0, 0.0, 0.0)
        _ = ecs_get_pos_checked(world, entity, at.x, at.y, at.z)
        _ = ecs_register_resource(world, DRONE_RESOURCE_HASH, size_of[SliceDrone]())
        scene_resource[SliceDrone](world, DRONE_RESOURCE_HASH).value()[] = SliceDrone(at)
    ref drone = scene_resource[SliceDrone](world, DRONE_RESOURCE_HASH).value()[]
    drone.tick(physics, player, dt)
    var at = drone.position
    ecs_set_local_pos(world, entity, at.x, HOVER_Y, at.z)
