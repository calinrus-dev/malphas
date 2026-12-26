"""Crowd steering over SoA columns: waypoint following, sampled reciprocal velocity obstacles and separation.

Columns hold (x, z) pairs. Products that feed a sum are explicit `fma`: only -O3 fuses `a * b + c` by itself.
"""

from std.math import floor, isfinite, sqrt
from math.vec import TILE_WIDTH, TileF32, Vec2f, Vec3f
from .grid import NavError, NavGrid

comptime NAV_MAX_NEIGHBORS: Int = 8
comptime _BINS_SIDE: Int = 32
comptime _BINS: Int = _BINS_SIDE * _BINS_SIDE
# Eight headings, 45 degrees apart, the first along the wanted velocity.
comptime _HEADING_COS = TileF32(1.0, 0.70710678, 0.0, -0.70710678, -1.0, -0.70710678, 0.0, 0.70710678)
comptime _HEADING_SIN = TileF32(0.0, 0.70710678, 1.0, 0.70710678, 0.0, -0.70710678, -1.0, -0.70710678)
# Part of the turn that the agent with the lower index takes. An even split lets symmetric crowds lock up.
comptime _LOWER_INDEX_SHARE: Float32 = 0.4


def _length(x: Float32, z: Float32) -> Float32:
    return sqrt(x.fma(x, z * z))


def nav_crowd_storage(capacity: Int) -> Tuple[Int, Int]:
    """Lengths of the `pairs` and `ints` spans that a `NavCrowd` of `capacity` agents needs."""
    return (capacity * 5, capacity * 3 + _BINS + 1)


struct NavCrowd[pairs_origin: MutOrigin, ints_origin: MutOrigin, path_origin: MutOrigin](Movable):
    """Agents in caller-owned columns, addressed by the index that `add` returns. `limits` is (radius, top speed).

    Each agent avoids its `NAV_MAX_NEIGHBORS` nearest neighbors. One that touches that many stands still until some of
    them leave, because there may be more that it does not see.
    """
    var pos: Span[Vec2f, Self.pairs_origin]
    var vel: Span[Vec2f, Self.pairs_origin]
    var next_pos: Span[Vec2f, Self.pairs_origin]
    var next_vel: Span[Vec2f, Self.pairs_origin]
    var limits: Span[Vec2f, Self.pairs_origin]
    var path_count: Span[Int32, Self.ints_origin]
    var path_cursor: Span[Int32, Self.ints_origin]
    var binned: Span[Int32, Self.ints_origin]
    var bin_start: Span[Int32, Self.ints_origin]
    var waypoints: Span[Vec3f, Self.path_origin]
    var count: Int
    # Agents farther apart than this ignore each other. Leave a few steps of travel beyond the largest diameter.
    var neighbor_range: Float32
    var horizon: Float32  # Seconds ahead in which a collision matters.

    def __init__(
        out self, pairs: Span[Vec2f, Self.pairs_origin], ints: Span[Int32, Self.ints_origin],
        waypoints: Span[Vec3f, Self.path_origin], capacity: Int, neighbor_range: Float32, horizon: Float32 = 2.0,
    ) raises NavError:
        """Splits `waypoints` evenly: each agent stores paths of up to `len(waypoints) // capacity` points."""
        var n = capacity
        var need = nav_crowd_storage(n)
        if n < 1 or len(pairs) < need[0] or len(ints) < need[1] or len(waypoints) < n:
            raise NavError.storage_too_small
        if not (neighbor_range > 0.0 and horizon > 0.0 and isfinite(neighbor_range) and isfinite(horizon)):
            raise NavError.bad_agent
        self.pos = pairs[0:n]
        self.vel = pairs[n : 2 * n]
        self.next_pos = pairs[2 * n : 3 * n]
        self.next_vel = pairs[3 * n : 4 * n]
        self.limits = pairs[4 * n : 5 * n]
        self.path_count = ints[0:n]
        self.path_cursor = ints[n : 2 * n]
        self.binned = ints[2 * n : 3 * n]
        self.bin_start = ints[3 * n : 3 * n + _BINS + 1]
        self.waypoints = waypoints
        self.count = 0
        self.neighbor_range = neighbor_range
        self.horizon = horizon

    def add(mut self, position: Vec3f, radius: Float32, max_speed: Float32) raises NavError -> Int:
        """Adds an idle agent and returns its index."""
        if self.count == len(self.pos):
            raise NavError.storage_too_small
        if not (
            0.0 < radius * 2.0 <= self.neighbor_range
            and max_speed > 0.0
            and isfinite(position.x)
            and isfinite(position.z)
            and isfinite(max_speed)
        ):
            raise NavError.bad_agent
        var i = self.count
        self.count += 1
        self.pos[i] = Vec2f(position.x, position.z)
        self.vel[i] = Vec2f(0.0, 0.0)
        self.limits[i] = Vec2f(radius, max_speed)
        self.follow(i, 0)
        return i

    def path_storage(self, agent: Int) -> Span[Vec3f, Self.path_origin]:
        """Where `nav_find_path` writes the path of `agent` before `follow`."""
        var points = len(self.waypoints) // len(self.pos)
        return self.waypoints[agent * points : (agent + 1) * points]

    def follow(mut self, agent: Int, count: Int):
        """Starts the first `count` waypoints of `path_storage(agent)`, or all of them if `count` is larger.

        With 0 the agent idles but still steps aside.
        """
        self.path_count[agent] = Int32(min(count, len(self.path_storage(agent))))
        self.path_cursor[agent] = 0

    def is_moving(self, agent: Int) -> Bool:
        return self.path_cursor[agent] < self.path_count[agent]

    def needs_path(self, agent: Int, grid: NavGrid) -> Bool:
        """True while walls hide the current waypoint, after other agents pushed this one off its path."""
        var cursor = Int(self.path_cursor[agent])
        return self.is_moving(agent) and not grid.line_open(self._point(agent), self.path_storage(agent)[cursor])

    def _point(self, agent: Int) -> Vec3f:
        return Vec3f(self.pos[agent].x, 0.0, self.pos[agent].y)

    def _bin(self, p: Vec2f, around_x: Int = 0, around_z: Int = 0) -> Int:
        """Square bins one neighbor range wide, wrapped at `_BINS_SIDE`."""
        var gx = floor(p.x / self.neighbor_range)
        var gz = floor(p.y / self.neighbor_range)
        var x = (Int(gx) if (isfinite(gx) and abs(gx) < Float32(1.0e15)) else 0) + around_x
        var z = (Int(gz) if (isfinite(gz) and abs(gz) < Float32(1.0e15)) else 0) + around_z
        return (z & (_BINS_SIDE - 1)) * _BINS_SIDE + (x & (_BINS_SIDE - 1))

    def _sort_into_bins(mut self):
        self.bin_start.fill(0)
        for i in range(self.count):
            self.bin_start[self._bin(self.pos[i])] += 1
        for b in range(_BINS):
            self.bin_start[b + 1] += self.bin_start[b]
        for i in range(self.count - 1, -1, -1):
            var b = self._bin(self.pos[i])
            self.bin_start[b] -= 1
            self.binned[Int(self.bin_start[b])] = Int32(i)

    def _nearest(self, i: Int, mut nearest: Array[Int, NAV_MAX_NEIGHBORS]) -> Int:
        """Agents in range with the least room to them. Ties go to close indices, which spreads stacked agents."""
        var rooms = Array[Float32, NAV_MAX_NEIGHBORS](fill=0.0)
        var found = 0
        for around in range(9):
            var b = self._bin(self.pos[i], around % 3 - 1, around // 3 - 1)
            for s in range(Int(self.bin_start[b]), Int(self.bin_start[b + 1])):
                var j = Int(self.binned[s])
                var to = self.pos[j] - self.pos[i]
                var d2 = to.x.fma(to.x, to.y * to.y)
                if j == i or d2 > self.neighbor_range * self.neighbor_range:
                    continue
                var room = sqrt(d2) - self.limits[j].x
                var at = found
                found = min(found + 1, NAV_MAX_NEIGHBORS)
                while at > 0 and (room < rooms[at - 1] or (room == rooms[at - 1] and abs(j - i) < abs(nearest[at - 1] - i))):
                    at -= 1
                    if at + 1 < NAV_MAX_NEIGHBORS:
                        rooms[at + 1] = rooms[at]
                        nearest[at + 1] = nearest[at]
                if at < NAV_MAX_NEIGHBORS:
                    rooms[at] = room
                    nearest[at] = j
        return found

    def _wanted_velocity(mut self, grid: NavGrid, i: Int, dt_s: Float32) -> Vec2f:
        """Velocity toward the current waypoint, skipping to the next one as soon as it is in sight."""
        if not self.is_moving(i):
            return Vec2f(0.0, 0.0)
        var path = self.path_storage(i)
        var here = self._point(i)
        var cursor = Int(self.path_cursor[i])
        var last = Int(self.path_count[i]) - 1
        if cursor < last and grid.line_open(here, path[cursor + 1]):
            cursor += 1
        var to = path[cursor] - here
        var dist = _length(to.x, to.z)
        # Walls can stop a crowded agent short of an inner waypoint, so half a radius is close enough there.
        if dist <= self.limits[i].x * (Float32(0.5) if cursor < last else Float32(0.1)):
            cursor += 1
        self.path_cursor[i] = Int32(cursor)
        var scale = min(self.limits[i].y, dist / max(dt_s, Float32(0.1))) / max(dist, Float32(1e-6))
        return Vec2f(to.x * scale, to.z * scale)

    def _plan(mut self, grid: NavGrid, i: Int, dt_s: Float32):
        """Chooses the next state of agent `i`, reading only the current state of the others."""
        var wanted = self._wanted_velocity(grid, i, dt_s)
        var here = self.pos[i]
        var vel = self.vel[i]
        var nearest = Array[Int, NAV_MAX_NEIGHBORS](fill=0)
        var found = self._nearest(i, nearest)
        var rel = Array[Vec2f, NAV_MAX_NEIGHBORS](fill=here)
        var axis = Array[Vec2f, NAV_MAX_NEIGHBORS](fill=here)
        var apex = Array[Vec2f, NAV_MAX_NEIGHBORS](fill=here)
        var turn = Array[Float32, NAV_MAX_NEIGHBORS](fill=0.0)
        var gap = Array[Float32, NAV_MAX_NEIGHBORS](fill=0.0)
        var room = Array[Float32, NAV_MAX_NEIGHBORS](fill=0.0)
        for k in range(found):
            var j = nearest[k]
            var to = self.pos[j] - here
            var reach = self.limits[i].x + self.limits[j].x
            var dist = _length(to.x, to.y)
            rel[k] = to
            # Agents at the same position part along a heading that depends on the pair, opposite for each of the two.
            var heading = (i + j) % 4 + (0 if i < j else 4)
            var apart = Vec2f(_HEADING_COS[heading], _HEADING_SIN[heading])
            axis[k] = Vec2f(to.x / dist, to.y / dist) if dist > 0.0 else apart
            turn[k] = Float32(1.0) / (_LOWER_INDEX_SHARE if i < j else Float32(1.0) - _LOWER_INDEX_SHARE)
            apex[k] = Vec2f(vel.x.fma(turn[k] - 1.0, self.vel[j].x), vel.y.fma(turn[k] - 1.0, self.vel[j].y))
            gap[k] = to.x.fma(to.x, to.y.fma(to.y, -(reach * reach)))
            room[k] = (dist - reach) * Float32(0.5)

        var best = wanted
        if found > 0:
            var limit = self.limits[i].y
            var speed = _length(wanted.x, wanted.y)
            var ahead = Vec2f(wanted.x / speed, wanted.y / speed) if speed > 0.0 else Vec2f(1.0, 0.0)
            # Rings of headings around the best sample so far, each half as wide as the last.
            var dir_x = _HEADING_COS.fma(TileF32(ahead.x), -(_HEADING_SIN * ahead.y))
            var dir_z = _HEADING_COS.fma(TileF32(ahead.y), _HEADING_SIN * ahead.x)
            var best_cost = Float32.max
            var ring = Float32(0.0)
            for round in range(5):
                var raw_x = dir_x.fma(TileF32(ring), TileF32(best.x))
                var raw_z = dir_z.fma(TileF32(ring), TileF32(best.y))
                var clamp = min(TileF32(limit) / sqrt(max(raw_x.fma(raw_x, raw_z * raw_z), TileF32(1e-12))), TileF32(1.0))
                var vx = raw_x * clamp
                var vz = raw_z * clamp
                var hit = TileF32(self.horizon)
                for k in range(found):
                    # Relative velocity once the other agent has taken its own part of the turn.
                    var wx = vx.fma(TileF32(turn[k]), TileF32(-apex[k].x))
                    var wz = vz.fma(TileF32(turn[k]), TileF32(-apex[k].y))
                    var a = wx.fma(wx, wz * wz)
                    var b = wx.fma(TileF32(rel[k].x), wz * rel[k].y)
                    var disc = b.fma(b, -(a * gap[k]))
                    var t = max((b - sqrt(max(disc, TileF32(0.0)))) / max(a, TileF32(1e-12)), TileF32(0.0))
                    hit = (b.gt(0.0) & disc.gt(0.0)).select(min(hit, t), hit)
                var ex = raw_x.fma(clamp, TileF32(-wanted.x))
                var ez = raw_z.fma(clamp, TileF32(-wanted.y))
                var cx = raw_x.fma(clamp, TileF32(-vel.x))
                var cz = raw_z.fma(clamp, TileF32(-vel.y))
                # Weighs the wanted velocity, steadiness, a common side to pass on and the time to a collision.
                var cost = sqrt(ex.fma(ex, ez * ez)) * (Float32(2.0) / limit)
                cost = sqrt(cx.fma(cx, cz * cz)).fma(TileF32(Float32(0.5) / limit), cost)
                cost = vx.fma(TileF32(-ahead.y), vz * ahead.x).fma(TileF32(Float32(0.75) / limit), cost)
                cost += TileF32(2.5) / (hit / self.horizon + TileF32(0.1))
                for lane in range(TILE_WIDTH):
                    if cost[lane] < best_cost:
                        best_cost = cost[lane]
                        best = Vec2f(vx[lane], vz[lane])
                ring = limit if round == 0 else ring * Float32(0.5)

        # Two agents that each use at most half of the room between them cannot overlap. Negative room backs out.
        var move = Vec2f(best.x * dt_s, best.y * dt_s)
        var longest = max(_length(move.x, move.y), self.limits[i].y * dt_s)  # A step at top speed can round above it.
        for k in range(found - 1, -1, -1):
            var over = max(move.x.fma(axis[k].x, move.y.fma(axis[k].y, -room[k])), Float32(0.0))
            move = Vec2f(axis[k].x.fma(-over, move.x), axis[k].y.fma(-over, move.y))
        # Backing out is no faster than walking, so a deep overlap takes several steps.
        var length = _length(move.x, move.y)
        if length > longest:
            move = Vec2f(move.x * (longest / length), move.y * (longest / length))
        move = _slide(grid, here, move)
        # The passes above can undo each other. Shortening the move satisfies every neighbor not yet overlapped.
        var scale = Float32(1.0)
        # Agents left out of a full list have at least as much room as the last one in it.
        if found == NAV_MAX_NEIGHBORS and room[found - 1] > -1e-4:
            scale = min(scale, max(room[found - 1], Float32(0.0)) / max(_length(move.x, move.y), Float32(1e-12)))
        for k in range(found):
            var closing = move.x.fma(axis[k].x, move.y * axis[k].y)
            if room[k] > -1e-4 and closing > max(room[k], Float32(0.0)):
                scale = min(scale, max(room[k], Float32(0.0)) / closing)
        self.next_pos[i] = Vec2f(move.x.fma(scale, here.x), move.y.fma(scale, here.y))
        self.next_vel[i] = Vec2f(move.x * scale / dt_s, move.y * scale / dt_s)


@no_inline
def _slide(grid: NavGrid, here: Vec2f, move: Vec2f) -> Vec2f:
    """Drops the part of the move that enters a blocked cell. Inlined, `here + move` could fuse with a product."""
    var at = Vec3f(here.x, 0.0, here.y)
    var cell = grid.cell_at(at)
    # An agent placed inside an obstacle may walk out of it.
    if cell < 0 or not grid.is_open(cell) or grid.line_open(at, Vec3f(here.x + move.x, 0.0, here.y + move.y)):
        return move
    if grid.line_open(at, Vec3f(here.x + move.x, 0.0, here.y)):
        return Vec2f(move.x, 0.0)
    return Vec2f(0.0, move.y if grid.line_open(at, Vec3f(here.x, 0.0, here.y + move.y)) else Float32(0.0))


def nav_crowd_step(mut crowd: NavCrowd, grid: NavGrid, dt_s: Float32):
    """Advances every agent by `dt_s` seconds, or does nothing if it is not finite and positive.

    Plans read only the state before the step.
    """
    if not (dt_s > 0.0 and isfinite(dt_s)):
        return
    crowd._sort_into_bins()
    for i in range(crowd.count):
        crowd._plan(grid, i, dt_s)
    for i in range(crowd.count):
        crowd.pos[i] = crowd.next_pos[i]
        crowd.vel[i] = crowd.next_vel[i]
