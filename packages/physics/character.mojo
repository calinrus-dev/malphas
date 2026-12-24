"""Freestanding Continuous Collision Detection (CCD) sphere/capsule sweeps & 3D Kinematic Character Controller."""

from math.vec import Vec3f
from math.xform import Quat
from .distance import ConvexCore, Vec3d, _wide, core_distance, core_touch_time
from .types import (
    ALL_LAYERS,
    BODY_FLAG_ALIVE,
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
from .world import PhysicsWorld, body_quat, load_vec3
from .geometry import ray_vs_oriented_capsule, ray_vs_rounded_box, ray_vs_rounded_obb, ray_vs_sphere, ray_vs_vertical_capsule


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


def physics_sweep_capsule(
    w: PhysicsWorld,
    start: Vec3f,
    end: Vec3f,
    radius: Float32,
    half_height: Float32,
    ignore_body: UInt64 = INVALID_BODY,
    mask: UInt32 = ALL_LAYERS,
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
    var layers_p = w.u32_col(w.off_layers)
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
        if (fl & BODY_FLAG_ALIVE) == 0 or (fl & BODY_FLAG_TRIGGER) != 0 or (layers_p[unsafe_offset=i] & mask) == 0:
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
        # The touch lies off the point of the axis next to the body, which seldom is the center.
        var at = start + delta * best.toi
        var c = core_distance(
            _upright_core(r, ch),
            body_core(w, hit),
            _wide(load_vec3(w, w.off_px, w.off_py, w.off_pz, hit)) - _wide(at),
        )
        best.point = at + _narrow(c.on_a) - best.normal * r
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


def physics_move_character(
    w: PhysicsWorld,
    cfg: CharacterConfig,
    mut state: CharacterState,
    desired_move: Vec3f,
    ignore_body: UInt64 = INVALID_BODY,
    mask: UInt32 = ALL_LAYERS,
):
    """Moves a kinematic 3D character with exact full-capsule collide-and-slide, auto-step, and ground detection."""
    if (
        not (_vec3_finite(state.position) and _vec3_finite(desired_move))
        or not (
            _f32_finite(cfg.radius)
            and _f32_finite(cfg.half_height)
            and _f32_finite(cfg.step_height)
            and _f32_finite(cfg.max_slope_cos)
            and _f32_finite(cfg.skin_width)
        )
        or cfg.radius < Float32(0.0)
        or cfg.half_height < Float32(0.0)
    ):
        return
    var pos = state.position
    var rem = desired_move
    var was_grounded = state.grounded != 0

    for _ in range(4):
        if rem.length_sq() <= Float32(1e-10):
            break
        var hit = physics_sweep_capsule(w, pos, pos + rem, cfg.radius, cfg.half_height, ignore_body, mask)
        if hit.hit == 0:
            pos = pos + rem
            break

        # Auto-step over low obstacles when grounded and hitting a steep wall
        var is_wall = hit.normal.y < cfg.max_slope_cos
        if was_grounded and is_wall and cfg.step_height > Float32(0.01):
            var up_pos = pos + Vec3f(0.0, cfg.step_height, 0.0)
            var up_hit = physics_sweep_capsule(w, pos, up_pos, cfg.radius, cfg.half_height, ignore_body, mask)
            if up_hit.hit == 0:
                var horiz_rem = Vec3f(rem.x, 0.0, rem.z)
                var fwd_hit = physics_sweep_capsule(w, up_pos, up_pos + horiz_rem, cfg.radius, cfg.half_height, ignore_body, mask)
                if fwd_hit.hit == 0 or fwd_hit.toi > hit.toi + Float32(0.05):
                    var moved_up = up_pos + horiz_rem * (Float32(1.0) if fwd_hit.hit == 0 else max(Float32(0.0), fwd_hit.toi - Float32(0.01)))
                    var dn_hit = physics_sweep_capsule(w, moved_up, moved_up - Vec3f(0.0, cfg.step_height + Float32(0.05), 0.0), cfg.radius, cfg.half_height, ignore_body, mask)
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
    var probe = physics_sweep_capsule(
        w,
        pos,
        pos - Vec3f(0.0, cfg.skin_width * Float32(4.0) + Float32(0.04), 0.0),
        cfg.radius,
        cfg.half_height,
        ignore_body,
        mask,
    )
    if probe.hit != 0 and probe.normal.y >= cfg.max_slope_cos:
        state.grounded = 1
        state.ground_normal = probe.normal
        state.ground_body = probe.body
    else:
        state.grounded = 0
        state.ground_normal = Vec3f(0.0, 1.0, 0.0)
        state.ground_body = INVALID_BODY
    state.position = pos
