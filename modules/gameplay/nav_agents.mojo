"""Agents that walk around physics bodies and each other, and that can come and go."""

from math.vec import Vec2f, Vec3f
from nav import (
    NavAgentShape, NavCrowd, NavError, NavGrid, NavPathStatus, NavScratch, nav_crowd_step, nav_crowd_storage, nav_find_path,
)
from physics import ALL_LAYERS, BODY_FLAG_ALIVE, INVALID_BODY, SHAPE_PLANE, PhysicsWorld
from physics.types import body_handle_make
from physics.world import load_vec3


def nav_block_bodies(
    mut grid: NavGrid, physics: PhysicsWorld, shape: NavAgentShape, skip: Span[UInt64, _], mask: UInt32 = ALL_LAYERS
):
    """Blocks the box of each live body in a layer of `mask`, also of a trigger, except body handles in `skip` (from
    `sim_body_of`).

    Skip the agents themselves, and a terrain mesh, whose box covers all of it. An infinite plane has no box and blocks
    nothing. Call `grid.build` afterwards.
    """
    for i in range(physics.high_water):
        if physics.flags_span()[i] & BODY_FLAG_ALIVE == 0: continue
        if physics.u32_col(physics.off_shape)[unsafe_offset=i] == SHAPE_PLANE: continue
        if physics.u32_col(physics.off_layers)[unsafe_offset=i] & mask == 0: continue
        var handle = body_handle_make(UInt32(i), physics.u32_col(physics.off_gen)[unsafe_offset=i])
        var skipped = False
        for k in range(len(skip)):
            skipped |= skip[k] != INVALID_BODY and skip[k] == handle
        if not skipped:
            grid.block_aabb(
                load_vec3(physics, physics.off_min_x, physics.off_min_y, physics.off_min_z, i),
                load_vec3(physics, physics.off_max_x, physics.off_max_y, physics.off_max_z, i), shape,
            )


def nav_reachable(grid: NavGrid, start: Vec3f, goal: Vec3f) -> Vec3f:
    """`goal` if an agent at `start` can walk there on the built grid, or else the center of the closest cell where it can.

    From inside an obstacle, every open cell counts. Regions come from `grid.build` and ignore later `NavObstacles` edits.
    """
    var here = grid.cell_at(start)
    var there = grid.cell_at(goal)
    var region = grid.region(here) if here >= 0 and grid.is_open(here) else -1
    if there >= 0 and grid.is_open(there) and (region < 0 or grid.region(there) == region):
        return goal
    var best = start
    var least = Float32.max
    for c in range(len(grid.cells)):
        if not grid.is_open(c) or (region >= 0 and grid.region(c) != region): continue
        var center = grid.center(c)
        var x = center.x - goal.x
        var z = center.z - goal.z
        var away = x.fma(x, z * z)
        if away < least:
            least = away
            best = center
    return best


struct NavAgents[capacity: Int, turns: Int = 16](Movable):
    """The columns of a `NavCrowd`, with up to `turns` waypoints per agent.

    The caller names each agent by a key of its own (for example a slot index) and uses it for one agent at a time.
    """

    comptime PAIRS: Int = Self.capacity * 5
    comptime INTS: Int = Self.capacity * 3 + 1025  # Matches `_BINS = 32 * 32` in packages/nav/crowd.mojo

    var pairs: Array[Vec2f, Self.PAIRS]
    var ints: Array[Int32, Self.INTS]
    var waypoints: Array[Vec3f, Self.capacity * Self.turns]
    var keys: Array[UInt64, Self.capacity]
    var count: Int
    var neighbor_range: Float32

    def __init__(out self, neighbor_range: Float32):
        """Agents farther apart than `neighbor_range` ignore each other, as in `NavCrowd`."""
        comptime assert Self.PAIRS == nav_crowd_storage(Self.capacity)[0], "PAIRS drift vs nav_crowd_storage"
        comptime assert Self.INTS == nav_crowd_storage(Self.capacity)[1], "INTS drift vs nav_crowd_storage"
        self.pairs = Array[Vec2f, Self.PAIRS](fill=Vec2f(0.0, 0.0))
        self.ints = Array[Int32, Self.INTS](fill=0)
        self.waypoints = Array[Vec3f, Self.capacity * Self.turns](fill=Vec3f(0.0, 0.0, 0.0))
        self.keys = Array[UInt64, Self.capacity](fill=0)
        self.count = 0
        self.neighbor_range = neighbor_range

    def _crowd(
        mut self
    ) raises NavError -> NavCrowd[origin_of(self.pairs), origin_of(self.ints), origin_of(self.waypoints)]:
        var crowd = NavCrowd(
            Span(self.pairs), Span(self.ints), Span(self.waypoints), Self.capacity, self.neighbor_range
        )
        crowd.count = self.count
        return crowd^

    def _find(self, key: UInt64) -> Int:
        for i in range(self.count):
            if self.keys[i] == key: return i
        return -1

    def add(mut self, key: UInt64, position: Vec3f, radius: Float32, max_speed: Float32) raises NavError:
        """Adds an idle agent. Raises `storage_too_small` when `capacity` agents are there."""
        var crowd = self._crowd()
        var i = crowd.add(position, radius, max_speed)
        self.keys[i] = key
        self.count = crowd.count

    def remove(mut self, key: UInt64) raises NavError:
        """Does nothing without that agent. The last one takes its place and walks on."""
        var i = self._find(key)
        if i < 0: return
        var crowd = self._crowd()
        var last = self.count - 1
        crowd.pos[i] = crowd.pos[last]
        crowd.vel[i] = crowd.vel[last]
        crowd.limits[i] = crowd.limits[last]
        crowd.path_count[i] = crowd.path_count[last]
        crowd.path_cursor[i] = crowd.path_cursor[last]
        for k in range(Self.turns):
            crowd.path_storage(i)[k] = crowd.path_storage(last)[k]
        self.keys[i] = self.keys[last]
        self.count = last

    def send(mut self, key: UInt64, goal: Vec3f, grid: NavGrid, mut scratch: NavScratch) raises NavError -> NavPathStatus:
        """Plans a path to `goal`, or to the closest place that the agent can reach. Its own place stops it.

        `found` leads to `goal`. `truncated` takes more than `turns` waypoints, to `goal` or to the closest place, so send
        the agent again on the way. `unreachable` leads to the closest place, and is also the answer without that agent. `start_blocked` walks out
        of an obstacle first: send the agent again after that, and after a change of the grid.
        """
        var i = self._find(key)
        if i < 0: return NavPathStatus.unreachable
        var crowd = self._crowd()
        var here = Vec3f(crowd.pos[i].x, 0.0, crowd.pos[i].y)
        var place = nav_reachable(grid, here, goal)
        var path = nav_find_path(grid, scratch, here, place, crowd.path_storage(i))
        if path.status == NavPathStatus.start_blocked:
            crowd.path_storage(i)[0] = nav_reachable(grid, here, here)
            crowd.follow(i, 1)
            return NavPathStatus.start_blocked
        crowd.follow(i, path.count)
        var leads = (place.x == goal.x and place.z == goal.z) or path.status == NavPathStatus.truncated
        return path.status.copy() if leads else NavPathStatus.unreachable

    def step(mut self, grid: NavGrid, dt: Float32) raises NavError:
        """Moves every agent along its path and out of the way of the others."""
        var crowd = self._crowd()
        nav_crowd_step(crowd, grid, dt)

    def position(self, key: UInt64) -> Optional[Vec3f]:
        """Where an agent stands on the plane y = 0. None without that agent."""
        var i = self._find(key)
        if i < 0: return None
        return Vec3f(self.pairs[i].x, 0.0, self.pairs[i].y)  # The first column of a crowd has the positions.
