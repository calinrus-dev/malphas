"""Freestanding Continuous Collision Detection (CCD) sphere/capsule sweeps & 3D Kinematic Character Controller."""

from std.bit import count_trailing_zeros
from std.math import sqrt
from std.memory import pack_bits
from math.vec import TILE_WIDTH, TileF32, Vec3f, Vec3Tile
from math.xform import Quat, TileBool, TileU32
from .bounds import body_extents, load_col3
from .distance import ConvexCore, Vec3d, _wide, core_distance, core_touch_time
from .types import (
    ALL_LAYERS,
    BODY_FLAG_TRIGGER,
    INVALID_BODY,
    SHAPE_BOX,
    SHAPE_CAPSULE,
    SHAPE_HULL,
    SHAPE_MESH,
    SHAPE_PLANE,
    SHAPE_SPHERE,
    _f32_finite,
    _vec3_finite,
    body_handle_index,
    body_handle_make,
)
from .hull_bodies import body_core, sweep_core_hull
from .mesh_bodies import sweep_core_mesh
from .inertia import is_identity_quat
from .queries import _seen
from .world import PhysicsWorld, body_quat, load_vec3, physics_is_alive
from .geometry import ray_vs_oriented_capsule, ray_vs_rounded_box, ray_vs_rounded_obb, ray_vs_sphere, ray_vs_vertical_capsule

comptime SLIDE_ITERATIONS: Int = 6
comptime PROBE_RADIUS: Float32 = 0.005  # Ball that reads the surface under one point
comptime EDGE_INSET: Float32 = 0.02     # How far past the edge of a step its top is read
comptime STEP_TOLERANCE: Float32 = 1e-3


@fieldwise_init
struct SweepHit(TrivialRegisterPassable):
    """Exact time-of-impact (TOI in [0, 1]) result from a continuous sphere sweep."""
    var hit: UInt32
    var body: UInt64
    var toi: Float32
    var point: Vec3f
    var normal: Vec3f

    @staticmethod
    @always_inline
    def none() -> Self:
        return Self(0, INVALID_BODY, Float32(1.0), Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0))


struct CharacterConfig(TrivialRegisterPassable):
    """Configuration for a 3D kinematic collide-and-slide character controller."""
    var radius: Float32
    var half_height: Float32
    var step_height: Float32         # Highest riser that a grounded character climbs
    var max_slope_cos: Float32       # Surfaces with a lower normal.y are neither ground nor climbed
    var skin_width: Float32          # Gap kept to every surface
    var snap_down_distance: Float32  # How far a grounded character follows ground that falls away; 0 turns it off

    def __init__(
        out self, radius: Float32, half_height: Float32, step_height: Float32, max_slope_cos: Float32,
        skin_width: Float32, snap_down_distance: Float32 = 0.0,
    ):
        self.radius = radius
        self.half_height = half_height
        self.step_height = step_height
        self.max_slope_cos = max_slope_cos
        self.skin_width = skin_width
        self.snap_down_distance = snap_down_distance

    @staticmethod
    @always_inline
    def humanoid() -> Self:
        return Self(Float32(0.35), Float32(0.55), Float32(0.35), Float32(0.70710678), Float32(0.015))


struct CharacterState(TrivialRegisterPassable):
    """Mutable state of a kinematic 3D character controller."""
    var position: Vec3f
    var velocity: Vec3f
    var grounded: UInt32
    var ground_normal: Vec3f
    var ground_body: UInt64
    var ground_position: Vec3f  # Pose of `ground_body` at the end of the last move
    var ground_turn: Quat       # All zero before the first one

    def __init__(
        out self, position: Vec3f, velocity: Vec3f, grounded: UInt32, ground_normal: Vec3f, ground_body: UInt64,
        ground_position: Vec3f = Vec3f(0.0, 0.0, 0.0), ground_turn: Quat = Quat(0.0, 0.0, 0.0, 0.0),
    ):
        self.position = position
        self.velocity = velocity
        self.grounded = grounded
        self.ground_normal = ground_normal
        self.ground_body = ground_body
        self.ground_position = ground_position
        self.ground_turn = ground_turn

    @staticmethod
    @always_inline
    def at(pos: Vec3f) -> Self:
        return Self(pos, Vec3f(0.0, 0.0, 0.0), 0, Vec3f(0.0, 1.0, 0.0), INVALID_BODY)

    def can_stand_up(
        self, w: PhysicsWorld, cfg: CharacterConfig, standing_half_height: Float32,
        ignore_body: UInt64 = INVALID_BODY, mask: UInt32 = ALL_LAYERS,
    ) -> Bool:
        """Whether a capsule of `standing_half_height` fits over the feet of the crouched one in `cfg`.

        On True the caller raises `position.y` and `cfg.half_height` by the same difference.
        """
        if (
            not (
                _f32_finite(standing_half_height)
                and _f32_finite(cfg.half_height)
                and _f32_finite(cfg.radius)
                and _f32_finite(cfg.skin_width)
                and _vec3_finite(self.position)
            )
            or standing_half_height < Float32(0.0)
            or cfg.half_height < Float32(0.0)
            or cfg.radius < Float32(0.0)
            or cfg.skin_width < Float32(0.0)
        ):
            return False
        # The crouched capsule moving up by twice the difference fills the standing one.
        var rise = Float32(2.0) * (standing_half_height - cfg.half_height)
        if not _f32_finite(rise):
            return False
        if rise <= Float32(0.0):
            return True
        var start = self.position + Vec3f(0.0, cfg.skin_width, 0.0)
        var end = self.position + Vec3f(0.0, rise + cfg.skin_width, 0.0)
        return physics_sweep_capsule(w, start, end, cfg.radius, cfg.half_height, ignore_body, mask).hit == 0


def _sweep_upright(
    start: Vec3f, delta: Vec3f, radius: Float32, half_height: Float32,
    kind: UInt32, center: Vec3f, q: Quat, half: Vec3f, mut t: Float32, mut n: Vec3f,
) -> Bool:
    """First touch before time `t` of an upright capsule with a turned box or capsule."""
    var core = half if kind == SHAPE_BOX else Vec3f(0.0, half.y, 0.0)
    var gap = radius if kind == SHAPE_BOX else radius + half.x
    # The box around the sum of both shapes rules out most bodies. Its corners reach up to
    # `half_height` past that sum, so the touch itself comes from the distance between them.
    var up = q.conjugate().rotate_vec3(Vec3f(0.0, half_height, 0.0))
    var enters = Float32(0.0)
    if not ray_vs_rounded_obb(
        start, delta, t, center, q, core.x + abs(up.x), core.y + abs(up.y), core.z + abs(up.z), gap, True, enters, n
    ):
        return False
    var touch = core_touch_time(
        _upright_core(radius, half_height), ConvexCore.of(kind, half, q),
        _wide(center) - _wide(start), _wide(delta), Float64(gap), Float64(t),
    )
    if touch.t >= Float64(t):
        return False
    t = Float32(touch.t)
    # Crossed cores have no closest direction and keep the way out of the box.
    if touch.normal[0] != 0.0 or touch.normal[1] != 0.0 or touch.normal[2] != 0.0:
        n = -_narrow(touch.normal)
    return True


@always_inline
def _upright_core(radius: Float32, half_height: Float32) -> ConvexCore:
    return ConvexCore.of(SHAPE_CAPSULE, Vec3f(radius, half_height, radius), Quat.identity())


@always_inline
def _narrow(v: Vec3d) -> Vec3f:
    return Vec3f(Float32(v[0]), Float32(v[1]), Float32(v[2]))


@always_inline
def _on_path(
    w: PhysicsWorld, i: Int, start: Vec3f, delta: Vec3f, until: Float32, radius: Float32, half_height: Float32
) -> TileBool:
    """Those of eight bodies whose world bounds an upright capsule can meet before share `until` of its way. The bounds
    have room for the rounding of the exact tests, which grows with the coordinates and the whole way. Planes and
    meshes always pass."""
    var half = delta * (until * Float32(0.5))
    var at = load_col3(w, w.off_px, w.off_py, w.off_pz, i)
    var c = Vec3Tile(at.x - (start.x + half.x), at.y - (start.y + half.y), at.z - (start.z + half.z))
    var far = abs(at.x) + abs(at.y) + abs(at.z) + (
        abs(start.x) + abs(start.y) + abs(start.z) + abs(delta.x) + abs(delta.y) + abs(delta.z) + radius + half_height
    )
    var room = far * Float32(1e-5) + radius
    var ext = body_extents(w, i)
    var x = ext.x * Float32(1.0001) + room
    var y = ext.y * Float32(1.0001) + room + half_height
    var z = ext.z * Float32(1.0001) + room
    # Scaled to a largest part of 1: with the way itself the products below overflow from 1e19 m on
    var u = delta * (Float32(1.0) / max(abs(delta.x), abs(delta.y), abs(delta.z)))
    var ux = abs(u.x)
    var uy = abs(u.y)
    var uz = abs(u.z)
    var kind = w.u32_col(w.off_shape).unsafe_load[width=TILE_WIDTH](i)
    return (
        abs(c.x).le(x + abs(half.x)) & abs(c.y).le(y + abs(half.y)) & abs(c.z).le(z + abs(half.z))
        & abs(c.z * u.y - c.y * u.z).le(z * uy + y * uz)
        & abs(c.x * u.z - c.z * u.x).le(x * uz + z * ux)
        & abs(c.y * u.x - c.x * u.y).le(y * ux + x * uy)
    ) | kind.eq(TileU32(SHAPE_PLANE)) | kind.eq(TileU32(SHAPE_MESH))


@no_inline
def _touch_point(w: PhysicsWorld, i: Int, start: Vec3f, delta: Vec3f, t: Float32, inset: Vec3f, core: ConvexCore) -> Vec3f:
    """Where a swept capsule touches body `i`. The touch lies off the point of the axis next to the body, which seldom
    is the center. Not inlined: the compiler does not fuse a product shared with the sweep, which moves the last bits."""
    var at = start + delta * t
    var c = core_distance(core, body_core(w, i), _wide(load_vec3(w, w.off_px, w.off_py, w.off_pz, i)) - _wide(at))
    return at + _narrow(c.on_a) - inset


def physics_sweep_capsule(
    w: PhysicsWorld,
    start: Vec3f,
    end: Vec3f,
    radius: Float32,
    half_height: Float32,
    ignore_body: UInt64 = INVALID_BODY,
    mask: UInt32 = ALL_LAYERS,
    also_ignore: UInt64 = INVALID_BODY,
) -> SweepHit:
    """Exact continuous sweep of a vertical capsule (radius, half_height) from start to end."""
    var best = SweepHit.none()
    if (
        w.storage_ptr == 0
        or not (_vec3_finite(start) and _vec3_finite(end) and _f32_finite(radius) and _f32_finite(half_height))
        or radius < Float32(0.0)
        or half_height < Float32(0.0)
    ):
        return best
    var delta = end - start
    if delta.length_sq() <= Float32(1e-12):
        return best

    var r = max(radius, Float32(0.0))
    var ch = max(half_height, Float32(0.0))

    var flags_p = w.u32_col(w.off_flags)
    var shape_p = w.u32_col(w.off_shape)
    var gen_p = w.u32_col(w.off_gen)
    var px_p = w.f32_col(w.off_px)
    var py_p = w.f32_col(w.off_py)
    var pz_p = w.f32_col(w.off_pz)
    var hx_p = w.f32_col(w.off_hx)
    var hy_p = w.f32_col(w.off_hy)
    var hz_p = w.f32_col(w.off_hz)

    var first = 0
    var left = UInt32(0)
    while True:
        while left == 0 and first < w.high_water:
            var solid = (flags_p.unsafe_load[width=TILE_WIDTH](first) & BODY_FLAG_TRIGGER).eq(0)
            left = UInt32(pack_bits(_seen(w, first, mask) & solid & _on_path(w, first, start, delta, best.toi, r, ch)))
            first += TILE_WIDTH
        if left == 0:
            break
        var i = first - TILE_WIDTH + Int(count_trailing_zeros(left))
        left &= left - 1
        var handle = body_handle_make(UInt32(i), gen_p[unsafe_offset=i])
        if handle == ignore_body or handle == also_ignore:
            continue

        var kind = shape_p[unsafe_offset=i]
        var bp = Vec3f(px_p[unsafe_offset=i], py_p[unsafe_offset=i], pz_p[unsafe_offset=i])
        var hx = hx_p[unsafe_offset=i]
        var hy = hy_p[unsafe_offset=i]
        var hz = hz_p[unsafe_offset=i]

        if kind == SHAPE_PLANE:
            var pn = Vec3f(hx, hy, hz).normalized()
            var pd = bp.dot(pn)
            var support = r + abs(pn.y) * ch
            var d0 = start.dot(pn) - pd - support
            var d1 = end.dot(pn) - pd - support
            # A start under the surface is a hit at once, as with the other shapes, up to the center.
            if d0 >= -support and d1 < Float32(0.0):
                var denom = d0 - d1
                if denom > Float32(1e-6):
                    var t = max(Float32(0.0), d0 / denom)
                    if t < best.toi:
                        var y_off = ch if pn.y > Float32(0.0) else (-ch if pn.y < Float32(0.0) else Float32(0.0))
                        var hp = start + delta * t - pn * r - Vec3f(0.0, y_off, 0.0)
                        best = SweepHit(1, handle, t, hp, pn)
        elif kind == SHAPE_SPHERE:
            var t_hit = Float32(1.0)
            var n_hit = Vec3f(0.0, 1.0, 0.0)
            var ok = (
                ray_vs_vertical_capsule(start, delta, best.toi, bp, r + hx, ch, True, t_hit, n_hit)
                if ch > Float32(1e-6)
                else ray_vs_sphere(start, delta, best.toi, bp, r + hx, True, t_hit, n_hit)
            )
            if ok and t_hit < best.toi:
                var cp = start + delta * t_hit
                best = SweepHit(1, handle, t_hit, cp - n_hit * r, n_hit)
        elif kind == SHAPE_CAPSULE:
            var t_hit = Float32(1.0)
            var n_hit = Vec3f(0.0, 1.0, 0.0)
            var q = body_quat(w, i)
            var ok: Bool
            if is_identity_quat(q):
                ok = ray_vs_vertical_capsule(start, delta, best.toi, bp, r + hx, ch + hy, True, t_hit, n_hit)
            elif ch <= Float32(1e-6):
                ok = ray_vs_oriented_capsule(start, delta, best.toi, bp, q, r + hx, hy, True, t_hit, n_hit)
            else:
                t_hit = best.toi
                ok = _sweep_upright(start, delta, r, ch, kind, bp, q, Vec3f(hx, hy, hz), t_hit, n_hit)
            if ok and t_hit < best.toi:
                var cp = start + delta * t_hit
                best = SweepHit(1, handle, t_hit, cp - n_hit * r, n_hit)
        elif kind == SHAPE_BOX:
            var t_hit = Float32(1.0)
            var n_hit = Vec3f(0.0, 1.0, 0.0)
            var q = body_quat(w, i)
            var ok: Bool
            if is_identity_quat(q):
                ok = ray_vs_rounded_box(start, delta, best.toi, bp, hx, hy + ch, hz, r, True, t_hit, n_hit)
            elif ch <= Float32(1e-6):
                ok = ray_vs_rounded_obb(start, delta, best.toi, bp, q, hx, hy, hz, r, True, t_hit, n_hit)
            else:
                t_hit = best.toi
                ok = _sweep_upright(start, delta, r, ch, kind, bp, q, Vec3f(hx, hy, hz), t_hit, n_hit)
            if ok and t_hit < best.toi:
                var cp = start + delta * t_hit
                best = SweepHit(1, handle, t_hit, cp - n_hit * r, n_hit)
        elif kind == SHAPE_HULL:
            var t_hit = best.toi
            var n_hit = Vec3f(0.0, 1.0, 0.0)
            if sweep_core_hull(w, i, _upright_core(r, ch), start, delta, r, t_hit, n_hit):
                best = SweepHit(1, handle, t_hit, start + delta * t_hit - n_hit * r, n_hit)
        elif kind == SHAPE_MESH:
            var t_hit = best.toi
            var n_hit = Vec3f(0.0, 1.0, 0.0)
            var on = Vec3f(0.0, 0.0, 0.0)
            if sweep_core_mesh(w, i, _upright_core(r, ch), start, delta, r, t_hit, n_hit, on):
                best = SweepHit(1, handle, t_hit, on, n_hit)

    var hit = body_handle_index(best.body)
    if best.hit != 0 and ch > Float32(0.0) and shape_p[unsafe_offset=hit] != SHAPE_PLANE and shape_p[unsafe_offset=hit] != SHAPE_MESH:
        best.point = _touch_point(w, hit, start, delta, best.toi, best.normal * r, _upright_core(r, ch))
    return best


def physics_sweep_sphere(
    w: PhysicsWorld,
    start: Vec3f,
    end: Vec3f,
    radius: Float32,
    ignore_body: UInt64 = INVALID_BODY,
    mask: UInt32 = ALL_LAYERS,
) -> SweepHit:
    """Continuous sphere sweep (CCD) from start to end against all solid world bodies."""
    return physics_sweep_capsule(w, start, end, radius, Float32(0.0), ignore_body, mask)


@fieldwise_init
struct _Mover(TrivialRegisterPassable):
    """What the sweeps of one character move have in common."""
    var cfg: CharacterConfig
    var ignore_body: UInt64
    var also_ignore: UInt64
    var mask: UInt32

    def advance(self, w: PhysicsWorld, pos: Vec3f, delta: Vec3f, mut hit: SweepHit) -> Float32:
        """Share of `delta` the capsule can go and still keep the skin to what it meets. Sets `hit`."""
        hit = SweepHit.none()
        var dx = Float64(delta.x)
        var dy = Float64(delta.y)
        var dz = Float64(delta.z)
        var len_d = sqrt(dx * dx + dy * dy + dz * dz)
        if len_d <= 1e-6:
            return Float32(1.0)
        var scale_d = (len_d + Float64(self.cfg.skin_width)) / len_d
        var ahead = delta * Float32(scale_d)
        if not _vec3_finite(pos + ahead):
            return Float32(0.0)
        hit = physics_sweep_capsule(
            w, pos, pos + ahead, self.cfg.radius, self.cfg.half_height, self.ignore_body, self.mask, self.also_ignore
        )
        if hit.hit == 0:
            return Float32(1.0)
        var closing = -(
            Float64(ahead.x) * Float64(hit.normal.x)
            + Float64(ahead.y) * Float64(hit.normal.y)
            + Float64(ahead.z) * Float64(hit.normal.z)
        )
        if closing <= 0.0:
            return Float32(0.0)
        var skin_t = Float64(self.cfg.skin_width) / closing
        return Float32(min(max(Float64(hit.toi) - skin_t, 0.0) * scale_d, 1.0))

    def surface_below(self, w: PhysicsWorld, start: Vec3f, depth: Float32) -> SweepHit:
        """Walkable surface within `depth` under a point, or no hit."""
        var at = start
        for _ in range(2):
            var hit = physics_sweep_capsule(
                w, at, at - Vec3f(0.0, depth, 0.0), PROBE_RADIUS, Float32(0.0), self.ignore_body, self.mask
            )
            if hit.toi <= Float32(0.0):
                break
            if hit.normal.y >= self.cfg.max_slope_cos:
                return hit
            # The ball may have met the edge of a step it just left, so look once more beside it.
            at = at + Vec3f(hit.normal.x, 0.0, hit.normal.z).normalized() * (Float32(2.0) * PROBE_RADIUS)
        return SweepHit.none()

    def step_top(self, w: PhysicsWorld, pos: Vec3f, edge: SweepHit, move: Vec3f) -> SweepHit:
        """Surface behind the riser or edge that `move` leads into, or no hit if it is too high to climb."""
        var out = Vec3f(edge.normal.x, 0.0, edge.normal.z).normalized()
        if move.x * out.x + move.z * out.z >= Float32(-1e-6):
            return SweepHit.none()
        var floor = pos.y - self.cfg.half_height - self.cfg.radius - self.cfg.skin_width
        var inside = edge.point - out * EDGE_INSET
        var over = self.cfg.step_height + EDGE_INSET
        var top = self.surface_below(w, Vec3f(inside.x, floor + over, inside.z), over)
        return top if top.point.y - floor <= self.cfg.step_height + STEP_TOLERANCE else SweepHit.none()

    def step_up(self, w: PhysicsWorld, wall: SweepHit, mut pos: Vec3f, mut rem: Vec3f, mut top: SweepHit) -> Bool:
        """Climbs the step whose riser is `wall`, spends `rem` over it and sets `top` to its surface."""
        var found = self.step_top(w, pos, wall, rem)
        if found.hit == 0:
            return False
        var out = Vec3f(wall.normal.x, 0.0, wall.normal.z).normalized()
        var along = Vec3f(rem.x, 0.0, rem.z)
        var feet = pos.y - self.cfg.half_height - self.cfg.radius
        var lift = Vec3f(0.0, found.point.y + self.cfg.skin_width + PROBE_RADIUS - feet, 0.0)
        var hit = SweepHit.none()
        if lift.y <= Float32(0.0) or self.advance(w, pos, lift, hit) < Float32(1.0):
            return False
        # A short move ends on the edge, where the round bottom meets a steep normal. The step counts
        # when there is room to go on to where that normal is walkable, and no ceiling before its top.
        var lean = self.cfg.radius * sqrt(max(Float32(1.0) - self.cfg.max_slope_cos * self.cfg.max_slope_cos, Float32(0.0)))
        var onto = (pos - wall.point).dot(out) + EDGE_INSET
        var share = self.advance(w, pos + lift, out * -onto, hit)
        if share < Float32(1.0) and (share * onto < onto - lean or hit.normal.y < Float32(-0.01)):
            return False
        share = self.advance(w, pos + lift, along, hit)
        if share <= Float32(0.0):
            return False
        pos = pos + lift + along * share
        pos = pos - lift * self.advance(w, pos, -lift, hit)
        rem = along * (Float32(1.0) - share)
        top = found
        return True

    def slide(self, w: PhysicsWorld, mut pos: Vec3f, move: Vec3f, can_step: Bool) -> SweepHit:
        """Moves `pos` by `move` along what it meets. Returns the top of the last step it climbed."""
        var top = SweepHit.none()
        var rem = move
        var planes = Array[Vec3f, SLIDE_ITERATIONS](fill=Vec3f(0.0, 0.0, 0.0))
        var count = 0
        for _ in range(SLIDE_ITERATIONS):
            if rem.length_sq() <= Float32(1e-10):
                break
            var hit = SweepHit.none()
            var share = self.advance(w, pos, rem, hit)
            pos = pos + rem * share
            rem = rem * (Float32(1.0) - share)
            if hit.hit == 0 or share >= Float32(1.0):
                break
            if hit.toi <= Float32(0.0):
                pos = pos + hit.normal * self.cfg.skin_width  # It starts inside the body
            elif can_step and hit.normal.y < self.cfg.max_slope_cos and self.step_up(w, hit, pos, rem, top):
                count = 0
                continue
            rem = self.deflect(rem, hit.normal, planes, count)
            planes[count] = hit.normal
            count += 1
        return top

    def deflect(self, rem: Vec3f, n: Vec3f, planes: Array[Vec3f, SLIDE_ITERATIONS], count: Int) -> Vec3f:
        """Part of `rem` that leads into neither the surface `n` nor the ones met before it."""
        var steep = n.y < self.cfg.max_slope_cos
        var highest = max(rem.y, Float32(0.0))
        var level = Vec3f(rem.x, highest, rem.z)
        var slid = _along_plane(rem, n)
        if not steep and level.dot(n) <= Float32(0.0):
            slid = _along_plane(level, n)  # Ground takes up the fall, which would pull a climb back
        elif steep and n.y > Float32(0.0) and slid.y > highest:
            # Pushing into a steep slope does not lead up it: it stops the way in as a wall does.
            slid = _along_plane(_along_plane(rem, Vec3f(n.x, 0.0, n.z).normalized()), n)
        var tolerance = rem.length() * Float32(-1e-5)
        for i in range(count):
            if slid.dot(planes[i]) >= tolerance:
                continue
            var crease = n.cross(planes[i])
            if crease.length_sq() <= Float32(1e-8):
                return Vec3f(0.0, 0.0, 0.0)
            crease = crease.normalized()
            slid = crease * rem.dot(crease)
            if steep and planes[i].y < self.cfg.max_slope_cos and slid.y > highest:
                return Vec3f(0.0, 0.0, 0.0)
            for k in range(count):
                if slid.dot(planes[k]) < tolerance:
                    return Vec3f(0.0, 0.0, 0.0)
            break
        return slid


@always_inline
def _along_plane(v: Vec3f, n: Vec3f) -> Vec3f:
    return v - n * min(v.dot(n), Float32(0.0))


def _ground_shift(w: PhysicsWorld, cfg: CharacterConfig, state: CharacterState) -> Vec3f:
    """How far the point the character stands on has moved with its body since the last move."""
    var still = Vec3f(0.0, 0.0, 0.0)
    if state.grounded == 0 or not physics_is_alive(w, state.ground_body):
        return still
    var i = body_handle_index(state.ground_body)
    var at = load_vec3(w, w.off_px, w.off_py, w.off_pz, i)
    var q = body_quat(w, i)
    var before = state.ground_turn
    if before.dot(before) == Float32(0.0):
        return still
    if q.x == before.x and q.y == before.y and q.z == before.z and q.w == before.w:
        return at - state.ground_position
    var foot = state.position - Vec3f(0.0, cfg.half_height, 0.0) - state.ground_normal * cfg.radius
    var arm = foot - state.ground_position
    return at - state.ground_position + q.mul(before.conjugate()).normalized().rotate_vec3(arm) - arm


def physics_move_character(
    w: PhysicsWorld,
    cfg: CharacterConfig,
    mut state: CharacterState,
    desired_move: Vec3f,
    ignore_body: UInt64 = INVALID_BODY,
    mask: UInt32 = ALL_LAYERS,
):
    """Moves a kinematic 3D character with exact full-capsule collide-and-slide, auto-step, and ground detection.

    A grounded character first goes along with the motion of `ground_body` since the last move, so keep the
    state between moves and call this after the step that moves the platforms.
    """
    if (
        not (_vec3_finite(state.position) and _vec3_finite(desired_move))
        or not (
            _f32_finite(cfg.radius)
            and _f32_finite(cfg.half_height)
            and _f32_finite(cfg.step_height)
            and _f32_finite(cfg.max_slope_cos)
            and _f32_finite(cfg.skin_width)
            and _f32_finite(cfg.snap_down_distance)
        )
        or cfg.radius < Float32(0.0)
        or cfg.half_height < Float32(0.0)
        or cfg.skin_width < Float32(0.0)
    ):
        return
    var pos = state.position
    var was_grounded = state.grounded != 0

    var shift = _ground_shift(w, cfg, state)
    _ = _Mover(cfg, ignore_body, state.ground_body, mask).slide(w, pos, shift, False)

    var mover = _Mover(cfg, ignore_body, INVALID_BODY, mask)
    var steps = was_grounded and cfg.step_height > Float32(0.01)
    var top = mover.slide(w, pos, desired_move, steps)

    # Ground probe below feet
    var snaps = was_grounded and desired_move.y <= Float32(0.0) and cfg.snap_down_distance > Float32(0.0)
    var depth = cfg.skin_width * Float32(4.0) + Float32(0.04)
    if snaps:
        depth = max(depth, cfg.snap_down_distance)
    var ground = SweepHit.none()
    var share = mover.advance(w, pos, Vec3f(0.0, -depth, 0.0), ground)
    if ground.hit != 0 and ground.normal.y < cfg.max_slope_cos:
        # On the edge of a step the surface next to it decides: the one it climbs to, or the one it goes down to.
        var lowered = pos - Vec3f(0.0, depth * share, 0.0)
        if top.hit == 0 and steps:
            top = mover.step_top(w, lowered, ground, desired_move)
        ground = top
        if snaps and top.hit == 0:
            ground = mover.surface_below(
                w, lowered - Vec3f(0.0, cfg.half_height, 0.0), cfg.radius + cfg.skin_width + cfg.snap_down_distance
            )
    elif ground.hit != 0:
        # Moves that end between a wall and the ground can use up part of the skin.
        var gap = ground.toi * (depth + cfg.skin_width) * ground.normal.y
        var short = max(cfg.skin_width - gap, Float32(0.0))
        var hit = SweepHit.none()
        pos.y += short * mover.advance(w, pos, Vec3f(0.0, short, 0.0), hit)
    if ground.hit != 0:
        if snaps:
            pos.y -= depth * share
        var i = body_handle_index(ground.body)
        state.grounded = 1
        state.ground_normal = ground.normal
        state.ground_body = ground.body
        state.ground_position = load_vec3(w, w.off_px, w.off_py, w.off_pz, i)
        state.ground_turn = body_quat(w, i)
    else:
        state.grounded = 0
        state.ground_normal = Vec3f(0.0, 1.0, 0.0)
        state.ground_body = INVALID_BODY
    state.position = pos
