"""Freestanding Continuous Collision Detection (CCD) sphere sweep & 3D Kinematic Character Controller."""

from std.math import sqrt
from math.vec import Vec3f
from .types import (
    BODY_FLAG_ALIVE,
    BODY_FLAG_TRIGGER,
    INVALID_BODY,
    SHAPE_BOX,
    SHAPE_CAPSULE,
    SHAPE_PLANE,
    SHAPE_SPHERE,
    body_handle_make,
)
from .world import PhysicsWorld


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


@fieldwise_init
struct CharacterConfig(TrivialRegisterPassable):
    """Configuration for a 3D kinematic collide-and-slide character controller."""
    var radius: Float32
    var half_height: Float32
    var step_height: Float32
    var max_slope_cos: Float32
    var skin_width: Float32

    @staticmethod
    @always_inline
    def humanoid() -> Self:
        return Self(Float32(0.35), Float32(0.55), Float32(0.35), Float32(0.70710678), Float32(0.015))


@fieldwise_init
struct CharacterState(TrivialRegisterPassable):
    """Mutable state of a kinematic 3D character controller."""
    var position: Vec3f
    var velocity: Vec3f
    var grounded: UInt32
    var ground_normal: Vec3f
    var ground_body: UInt64

    @staticmethod
    @always_inline
    def at(pos: Vec3f) -> Self:
        return Self(pos, Vec3f(0.0, 0.0, 0.0), 0, Vec3f(0.0, 1.0, 0.0), INVALID_BODY)


def _sweep_sphere_vs_aabb(
    start: Vec3f,
    delta: Vec3f,
    bmin: Vec3f,
    bmax: Vec3f,
    mut out_t: Float32,
    mut out_n: Vec3f,
) -> Bool:
    """Slab raycast against Minkowski-expanded AABB [bmin, bmax] for t in [0, 1]."""
    out_t = Float32(1.0)
    out_n = Vec3f(0.0, 1.0, 0.0)
    var tmin = Float32(0.0)
    var tmax = Float32(1.0)
    var hit_n = Vec3f(0.0, 1.0, 0.0)

    # X slab
    if abs(delta.x) < Float32(1e-8):
        if start.x < bmin.x or start.x > bmax.x:
            return False
    else:
        var inv = Float32(1.0) / delta.x
        var t1 = (bmin.x - start.x) * inv
        var t2 = (bmax.x - start.x) * inv
        var nx: Float32 = -1.0 if inv > 0.0 else 1.0
        if t1 > t2:
            var tmp = t1; t1 = t2; t2 = tmp
        if t1 > tmin:
            tmin = t1; hit_n = Vec3f(nx, 0.0, 0.0)
        if t2 < tmax:
            tmax = t2
        if tmin > tmax:
            return False

    # Y slab
    if abs(delta.y) < Float32(1e-8):
        if start.y < bmin.y or start.y > bmax.y:
            return False
    else:
        var inv = Float32(1.0) / delta.y
        var t1 = (bmin.y - start.y) * inv
        var t2 = (bmax.y - start.y) * inv
        var ny: Float32 = -1.0 if inv > 0.0 else 1.0
        if t1 > t2:
            var tmp = t1; t1 = t2; t2 = tmp
        if t1 > tmin:
            tmin = t1; hit_n = Vec3f(0.0, ny, 0.0)
        if t2 < tmax:
            tmax = t2
        if tmin > tmax:
            return False

    # Z slab
    if abs(delta.z) < Float32(1e-8):
        if start.z < bmin.z or start.z > bmax.z:
            return False
    else:
        var inv = Float32(1.0) / delta.z
        var t1 = (bmin.z - start.z) * inv
        var t2 = (bmax.z - start.z) * inv
        var nz: Float32 = -1.0 if inv > 0.0 else 1.0
        if t1 > t2:
            var tmp = t1; t1 = t2; t2 = tmp
        if t1 > tmin:
            tmin = t1; hit_n = Vec3f(0.0, 0.0, nz)
        if t2 < tmax:
            tmax = t2
        if tmin > tmax:
            return False

    out_t = tmin
    out_n = hit_n
    return True


def physics_sweep_sphere(
    w: PhysicsWorld,
    start: Vec3f,
    end: Vec3f,
    radius: Float32,
    ignore_body: UInt64 = INVALID_BODY,
) -> SweepHit:
    """Continuous sphere sweep (CCD) from start to end against all solid world bodies."""
    var best = SweepHit.none()
    var delta = end - start
    var d_len_sq = delta.length_sq()
    if d_len_sq <= Float32(1e-12):
        return best

    var flags_p = w.u32_col(w.off_flags)
    var shape_p = w.u32_col(w.off_shape)
    var gen_p = w.u32_col(w.off_gen)
    var px_p = w.f32_col(w.off_px)
    var py_p = w.f32_col(w.off_py)
    var pz_p = w.f32_col(w.off_pz)
    var hx_p = w.f32_col(w.off_hx)
    var hy_p = w.f32_col(w.off_hy)
    var hz_p = w.f32_col(w.off_hz)

    for i in range(w.high_water):
        var fl = flags_p[unsafe_offset=i]
        if (fl & BODY_FLAG_ALIVE) == 0 or (fl & BODY_FLAG_TRIGGER) != 0:
            continue
        var handle = body_handle_make(UInt32(i), gen_p[unsafe_offset=i])
        if handle == ignore_body:
            continue

        var kind = shape_p[unsafe_offset=i]
        var bp = Vec3f(px_p[unsafe_offset=i], py_p[unsafe_offset=i], pz_p[unsafe_offset=i])
        var hx = hx_p[unsafe_offset=i]
        var hy = hy_p[unsafe_offset=i]
        var hz = hz_p[unsafe_offset=i]

        if kind == SHAPE_PLANE:
            var pn = Vec3f(hx, hy, hz).normalized()
            var pd = bp.dot(pn)
            var d0 = start.dot(pn) - pd - radius
            var d1 = end.dot(pn) - pd - radius
            if d0 >= Float32(-1e-4) and d1 < Float32(0.0):
                var denom = d0 - d1
                if denom > Float32(1e-6):
                    var t = max(Float32(0.0), d0 / denom)
                    if t < best.toi:
                        var hp = start + delta * t - pn * radius
                        best = SweepHit(1, handle, t, hp, pn)
        elif kind == SHAPE_SPHERE or kind == SHAPE_CAPSULE:
            var r_sum = radius + hx
            var m = start - bp
            var b = m.dot(delta)
            var c = m.dot(m) - r_sum * r_sum
            if c > Float32(0.0) and b > Float32(0.0):
                continue
            var disc = b * b - d_len_sq * c
            if disc < Float32(0.0):
                continue
            var t = (-b - sqrt(disc)) / d_len_sq
            if t < Float32(0.0):
                t = Float32(0.0)
            if t < best.toi:
                var cp = start + delta * t
                var n = (cp - bp).normalized()
                best = SweepHit(1, handle, t, cp - n * radius, n)
        elif kind == SHAPE_BOX:
            var ex = Vec3f(hx + radius, hy + radius, hz + radius)
            var t_hit: Float32 = 1.0
            var n_hit = Vec3f(0.0, 1.0, 0.0)
            if _sweep_sphere_vs_aabb(start, delta, bp - ex, bp + ex, t_hit, n_hit):
                if t_hit < best.toi:
                    var cp = start + delta * t_hit
                    best = SweepHit(1, handle, t_hit, cp - n_hit * radius, n_hit)

    return best


def _sweep_capsule_approx(
    w: PhysicsWorld,
    cfg: CharacterConfig,
    start: Vec3f,
    end: Vec3f,
    ignore_body: UInt64,
) -> SweepHit:
    """Sweeps bottom & top hemisphere centers of a vertical capsule, returning earliest TOI."""
    var off = Vec3f(0.0, cfg.half_height, 0.0)
    var h_bot = physics_sweep_sphere(w, start - off, end - off, cfg.radius, ignore_body)
    var h_top = physics_sweep_sphere(w, start + off, end + off, cfg.radius, ignore_body)
    if h_bot.hit != 0 and (h_top.hit == 0 or h_bot.toi <= h_top.toi):
        return h_bot
    return h_top


def physics_move_character(
    w: PhysicsWorld,
    cfg: CharacterConfig,
    mut state: CharacterState,
    desired_move: Vec3f,
    ignore_body: UInt64 = INVALID_BODY,
):
    """Moves a kinematic 3D character with collide-and-slide, auto-step, and ground detection."""
    var pos = state.position
    var rem = desired_move
    var was_grounded = state.grounded != 0

    for _ in range(4):
        if rem.length_sq() <= Float32(1e-10):
            break
        var hit = _sweep_capsule_approx(w, cfg, pos, pos + rem, ignore_body)
        if hit.hit == 0:
            pos = pos + rem
            break

        # Auto-step over low obstacles when grounded and hitting a steep wall
        var is_wall = hit.normal.y < cfg.max_slope_cos
        if was_grounded and is_wall and cfg.step_height > Float32(0.01):
            var up_pos = pos + Vec3f(0.0, cfg.step_height, 0.0)
            var up_hit = _sweep_capsule_approx(w, cfg, pos, up_pos, ignore_body)
            if up_hit.hit == 0:
                var horiz_rem = Vec3f(rem.x, 0.0, rem.z)
                var fwd_hit = _sweep_capsule_approx(w, cfg, up_pos, up_pos + horiz_rem, ignore_body)
                if fwd_hit.hit == 0 or fwd_hit.toi > hit.toi + Float32(0.05):
                    var moved_up = up_pos + horiz_rem * (Float32(1.0) if fwd_hit.hit == 0 else max(Float32(0.0), fwd_hit.toi - Float32(0.01)))
                    var dn_hit = _sweep_capsule_approx(w, cfg, moved_up, moved_up - Vec3f(0.0, cfg.step_height + Float32(0.05), 0.0), ignore_body)
                    if dn_hit.hit != 0 and dn_hit.normal.y >= cfg.max_slope_cos:
                        pos = moved_up - Vec3f(0.0, (cfg.step_height + Float32(0.05)) * dn_hit.toi, 0.0) + dn_hit.normal * cfg.skin_width
                        break

        var safe_t = max(Float32(0.0), hit.toi - Float32(0.002))
        pos = pos + rem * safe_t + hit.normal * cfg.skin_width
        rem = rem * (Float32(1.0) - safe_t)
        var into = rem.dot(hit.normal)
        if into < Float32(0.0):
            rem = rem - hit.normal * into

    # Ground probe below feet
    var probe = _sweep_capsule_approx(w, cfg, pos, pos - Vec3f(0.0, cfg.skin_width * Float32(4.0) + Float32(0.04), 0.0), ignore_body)
    if probe.hit != 0 and probe.normal.y >= cfg.max_slope_cos:
        state.grounded = 1
        state.ground_normal = probe.normal
        state.ground_body = probe.body
    else:
        state.grounded = 0
        state.ground_normal = Vec3f(0.0, 1.0, 0.0)
        state.ground_body = INVALID_BODY
    state.position = pos
