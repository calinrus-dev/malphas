"""SIMD integration, spatial-hash broadphase, narrowphase, Sequential Impulse solver, and 3D queries."""

from std.math import sqrt
from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import Quat, QuatTile, quat_normalize_tile
from .types import (
    BODY_FLAG_ALIVE,
    BODY_FLAG_DIRTY_OUT,
    BODY_FLAG_DYNAMIC,
    BODY_FLAG_SLEEPING,
    BODY_FLAG_TRIGGER,
    INVALID_BODY,
    SHAPE_BOX,
    SHAPE_CAPSULE,
    SHAPE_PLANE,
    SHAPE_SPHERE,
    ContactManifold,
    RaycastHit,
    _f32_finite,
    _vec3_finite,
    body_handle_make,
)
from .inertia import (
    body_world_aabb_extents,
    integrate_quat,
    world_inv_inertia_mul,
)
from .world import PhysicsWorld, _build_spatial_hash, _cell_hash, body_inv_inertia, body_quat
from .geometry import (
    ray_vs_oriented_box,
    ray_vs_oriented_capsule,
    ray_vs_sphere,
    sphere_overlaps_oriented_shape,
)
from .narrowphase import _aabb_overlap, _collide_pair, _collide_plane, _plane_contact

comptime BAUMGARTE_SLOP: Float32 = 0.004
comptime BAUMGARTE_BETA: Float32 = 0.35
comptime RESTITUTION_VEL_THRESHOLD: Float32 = 0.8


def _wake_idx(mut world: PhysicsWorld, idx: Int):
    var flg = world.u32_col(world.off_flags)[unsafe_offset=idx]
    if (flg & BODY_FLAG_DYNAMIC) != 0 and (flg & BODY_FLAG_SLEEPING) != 0:
        world.u32_col(world.off_flags)[unsafe_offset=idx] = flg & ~BODY_FLAG_SLEEPING
        world.f32_col(world.off_sleep_timer)[unsafe_offset=idx] = 0.0


@always_inline
def _test_pair(mut world: PhysicsWorld, idx: Int, other: Int, mut count: Int, mut pairs: UInt32):
    if other == idx:
        return
    var f = world.u32_col(world.off_flags)[unsafe_offset=other]
    if (f & BODY_FLAG_TRIGGER) != 0:
        return
    # Two awake dynamic bodies are tested by the lower index only.
    if other < idx and (f & BODY_FLAG_DYNAMIC) != 0 and (f & BODY_FLAG_SLEEPING) == 0:
        return
    pairs += 1
    var prev = count
    _collide_pair(world, idx, other, world.contacts_ptr(), count)
    if count > prev and (f & BODY_FLAG_SLEEPING) != 0:
        _wake_idx(world, other)


def physics_step(mut world: PhysicsWorld, dt_raw: Float32):
    """Steps SoA rigid-body dynamics: SIMD integrate -> spatial hash -> narrowphase -> impulse solver -> sleep."""
    if world.storage_ptr == 0 or world.body_count == 0 or not _f32_finite(dt_raw) or dt_raw <= Float32(0.0):
        return
    var dt = min(max(dt_raw, Float32(1e-4)), Float32(0.05))
    var n = world.high_water

    var px = world.f32_col(world.off_px)
    var py = world.f32_col(world.off_py)
    var pz = world.f32_col(world.off_pz)
    var qx = world.f32_col(world.off_qx)
    var qy = world.f32_col(world.off_qy)
    var qz = world.f32_col(world.off_qz)
    var qw = world.f32_col(world.off_qw)
    var vx = world.f32_col(world.off_vx)
    var vy = world.f32_col(world.off_vy)
    var vz = world.f32_col(world.off_vz)
    var wx = world.f32_col(world.off_wx)
    var wy = world.f32_col(world.off_wy)
    var wz = world.f32_col(world.off_wz)
    var hx = world.f32_col(world.off_hx)
    var hy = world.f32_col(world.off_hy)
    var hz = world.f32_col(world.off_hz)
    var inv_m = world.f32_col(world.off_inv_mass)
    var lin_d = world.f32_col(world.off_lin_damp)
    var ang_d = world.f32_col(world.off_ang_damp)
    var slp_t = world.f32_col(world.off_sleep_timer)
    var min_x = world.f32_col(world.off_min_x)
    var min_y = world.f32_col(world.off_min_y)
    var min_z = world.f32_col(world.off_min_z)
    var max_x = world.f32_col(world.off_max_x)
    var max_y = world.f32_col(world.off_max_y)
    var max_z = world.f32_col(world.off_max_z)
    var flags = world.u32_col(world.off_flags)
    var shape = world.u32_col(world.off_shape)

    # Pass 1: Semi-implicit Euler linear + quaternion integration (W=8 SIMD fast path for awake chunks)
    var gx_dt = TileF32(world.gravity_x * dt)
    var gy_dt = TileF32(world.gravity_y * dt)
    var gz_dt = TileF32(world.gravity_z * dt)
    var dt_v = TileF32(dt)
    var half_dt_v = TileF32(Float32(0.5) * dt)
    var one_v = TileF32(1.0)
    var zero_v = TileF32(0.0)

    var active_dyn: UInt32 = 0
    var sleeping_cnt: UInt32 = 0
    var i = 0
    while i + TILE_WIDTH <= n:
        var all_awake_dyn = True
        for k in range(TILE_WIDTH):
            var f = flags[unsafe_offset=i + k]
            if (f & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_SLEEPING)) != (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC):
                all_awake_dyn = False
                break
        if all_awake_dyn:
            var lscale = max(one_v - lin_d.unsafe_load[width=TILE_WIDTH](i) * dt_v, zero_v)
            var ascale = max(one_v - ang_d.unsafe_load[width=TILE_WIDTH](i) * dt_v, zero_v)
            var nvx = (vx.unsafe_load[width=TILE_WIDTH](i) + gx_dt) * lscale
            var nvy = (vy.unsafe_load[width=TILE_WIDTH](i) + gy_dt) * lscale
            var nvz = (vz.unsafe_load[width=TILE_WIDTH](i) + gz_dt) * lscale
            var nwx = wx.unsafe_load[width=TILE_WIDTH](i) * ascale
            var nwy = wy.unsafe_load[width=TILE_WIDTH](i) * ascale
            var nwz = wz.unsafe_load[width=TILE_WIDTH](i) * ascale
            vx.unsafe_store[width=TILE_WIDTH](i, nvx)
            vy.unsafe_store[width=TILE_WIDTH](i, nvy)
            vz.unsafe_store[width=TILE_WIDTH](i, nvz)
            wx.unsafe_store[width=TILE_WIDTH](i, nwx)
            wy.unsafe_store[width=TILE_WIDTH](i, nwy)
            wz.unsafe_store[width=TILE_WIDTH](i, nwz)
            px.unsafe_store[width=TILE_WIDTH](i, px.unsafe_load[width=TILE_WIDTH](i) + nvx * dt_v)
            py.unsafe_store[width=TILE_WIDTH](i, py.unsafe_load[width=TILE_WIDTH](i) + nvy * dt_v)
            pz.unsafe_store[width=TILE_WIDTH](i, pz.unsafe_load[width=TILE_WIDTH](i) + nvz * dt_v)
            var qxv = qx.unsafe_load[width=TILE_WIDTH](i)
            var qyv = qy.unsafe_load[width=TILE_WIDTH](i)
            var qzv = qz.unsafe_load[width=TILE_WIDTH](i)
            var qwv = qw.unsafe_load[width=TILE_WIDTH](i)
            var dqx = nwx * qwv + nwy * qzv - nwz * qyv
            var dqy = nwy * qwv + nwz * qxv - nwx * qzv
            var dqz = nwz * qwv + nwx * qyv - nwy * qxv
            var dqw = -(nwx * qxv + nwy * qyv + nwz * qzv)
            var qn = quat_normalize_tile(
                QuatTile(
                    qxv + dqx * half_dt_v,
                    qyv + dqy * half_dt_v,
                    qzv + dqz * half_dt_v,
                    qwv + dqw * half_dt_v,
                )
            )
            qx.unsafe_store[width=TILE_WIDTH](i, qn.x)
            qy.unsafe_store[width=TILE_WIDTH](i, qn.y)
            qz.unsafe_store[width=TILE_WIDTH](i, qn.z)
            qw.unsafe_store[width=TILE_WIDTH](i, qn.w)
            active_dyn += UInt32(TILE_WIDTH)
            for k in range(TILE_WIDTH):
                var idx = i + k
                flags[unsafe_offset=idx] |= BODY_FLAG_DIRTY_OUT
                var ext = body_world_aabb_extents(
                    shape[unsafe_offset=idx],
                    hx[unsafe_offset=idx], hy[unsafe_offset=idx], hz[unsafe_offset=idx],
                    Quat(qx[unsafe_offset=idx], qy[unsafe_offset=idx], qz[unsafe_offset=idx], qw[unsafe_offset=idx]),
                )
                min_x[unsafe_offset=idx] = px[unsafe_offset=idx] - ext.x
                min_y[unsafe_offset=idx] = py[unsafe_offset=idx] - ext.y
                min_z[unsafe_offset=idx] = pz[unsafe_offset=idx] - ext.z
                max_x[unsafe_offset=idx] = px[unsafe_offset=idx] + ext.x
                max_y[unsafe_offset=idx] = py[unsafe_offset=idx] + ext.y
                max_z[unsafe_offset=idx] = pz[unsafe_offset=idx] + ext.z
            i += TILE_WIDTH
            continue

        for k in range(TILE_WIDTH):
            var idx = i + k
            var f = flags[unsafe_offset=idx]
            if (f & BODY_FLAG_ALIVE) == 0:
                continue
            if (f & BODY_FLAG_DYNAMIC) != 0:
                if (f & BODY_FLAG_SLEEPING) != 0:
                    sleeping_cnt += 1
                else:
                    active_dyn += 1
                    var ls = max(Float32(1.0) - lin_d[unsafe_offset=idx] * dt, Float32(0.0))
                    var as_ = max(Float32(1.0) - ang_d[unsafe_offset=idx] * dt, Float32(0.0))
                    vx[unsafe_offset=idx] = (vx[unsafe_offset=idx] + world.gravity_x * dt) * ls
                    vy[unsafe_offset=idx] = (vy[unsafe_offset=idx] + world.gravity_y * dt) * ls
                    vz[unsafe_offset=idx] = (vz[unsafe_offset=idx] + world.gravity_z * dt) * ls
                    wx[unsafe_offset=idx] *= as_
                    wy[unsafe_offset=idx] *= as_
                    wz[unsafe_offset=idx] *= as_
                    px[unsafe_offset=idx] += vx[unsafe_offset=idx] * dt
                    py[unsafe_offset=idx] += vy[unsafe_offset=idx] * dt
                    pz[unsafe_offset=idx] += vz[unsafe_offset=idx] * dt
                    var q_new = integrate_quat(
                        Quat(qx[unsafe_offset=idx], qy[unsafe_offset=idx], qz[unsafe_offset=idx], qw[unsafe_offset=idx]),
                        Vec3f(wx[unsafe_offset=idx], wy[unsafe_offset=idx], wz[unsafe_offset=idx]),
                        dt,
                    )
                    qx[unsafe_offset=idx] = q_new.x; qy[unsafe_offset=idx] = q_new.y
                    qz[unsafe_offset=idx] = q_new.z; qw[unsafe_offset=idx] = q_new.w
                    flags[unsafe_offset=idx] = f | BODY_FLAG_DIRTY_OUT
            if shape[unsafe_offset=idx] != SHAPE_PLANE:
                var ext = body_world_aabb_extents(
                    shape[unsafe_offset=idx],
                    hx[unsafe_offset=idx], hy[unsafe_offset=idx], hz[unsafe_offset=idx],
                    Quat(qx[unsafe_offset=idx], qy[unsafe_offset=idx], qz[unsafe_offset=idx], qw[unsafe_offset=idx]),
                )
                min_x[unsafe_offset=idx] = px[unsafe_offset=idx] - ext.x
                min_y[unsafe_offset=idx] = py[unsafe_offset=idx] - ext.y
                min_z[unsafe_offset=idx] = pz[unsafe_offset=idx] - ext.z
                max_x[unsafe_offset=idx] = px[unsafe_offset=idx] + ext.x
                max_y[unsafe_offset=idx] = py[unsafe_offset=idx] + ext.y
                max_z[unsafe_offset=idx] = pz[unsafe_offset=idx] + ext.z
        i += TILE_WIDTH

    while i < n:
        var f = flags[unsafe_offset=i]
        if (f & BODY_FLAG_ALIVE) != 0:
            if (f & BODY_FLAG_DYNAMIC) != 0:
                if (f & BODY_FLAG_SLEEPING) != 0:
                    sleeping_cnt += 1
                else:
                    active_dyn += 1
                    var ls = max(Float32(1.0) - lin_d[unsafe_offset=i] * dt, Float32(0.0))
                    var as_ = max(Float32(1.0) - ang_d[unsafe_offset=i] * dt, Float32(0.0))
                    vx[unsafe_offset=i] = (vx[unsafe_offset=i] + world.gravity_x * dt) * ls
                    vy[unsafe_offset=i] = (vy[unsafe_offset=i] + world.gravity_y * dt) * ls
                    vz[unsafe_offset=i] = (vz[unsafe_offset=i] + world.gravity_z * dt) * ls
                    wx[unsafe_offset=i] *= as_
                    wy[unsafe_offset=i] *= as_
                    wz[unsafe_offset=i] *= as_
                    px[unsafe_offset=i] += vx[unsafe_offset=i] * dt
                    py[unsafe_offset=i] += vy[unsafe_offset=i] * dt
                    pz[unsafe_offset=i] += vz[unsafe_offset=i] * dt
                    var q_new = integrate_quat(
                        Quat(qx[unsafe_offset=i], qy[unsafe_offset=i], qz[unsafe_offset=i], qw[unsafe_offset=i]),
                        Vec3f(wx[unsafe_offset=i], wy[unsafe_offset=i], wz[unsafe_offset=i]),
                        dt,
                    )
                    qx[unsafe_offset=i] = q_new.x; qy[unsafe_offset=i] = q_new.y
                    qz[unsafe_offset=i] = q_new.z; qw[unsafe_offset=i] = q_new.w
                    flags[unsafe_offset=i] = f | BODY_FLAG_DIRTY_OUT
            if shape[unsafe_offset=i] != SHAPE_PLANE:
                var ext = body_world_aabb_extents(
                    shape[unsafe_offset=i],
                    hx[unsafe_offset=i], hy[unsafe_offset=i], hz[unsafe_offset=i],
                    Quat(qx[unsafe_offset=i], qy[unsafe_offset=i], qz[unsafe_offset=i], qw[unsafe_offset=i]),
                )
                min_x[unsafe_offset=i] = px[unsafe_offset=i] - ext.x
                min_y[unsafe_offset=i] = py[unsafe_offset=i] - ext.y
                min_z[unsafe_offset=i] = pz[unsafe_offset=i] - ext.z
                max_x[unsafe_offset=i] = px[unsafe_offset=i] + ext.x
                max_y[unsafe_offset=i] = py[unsafe_offset=i] + ext.y
                max_z[unsafe_offset=i] = pz[unsafe_offset=i] + ext.z
        i += 1

    # Early exit when 0 dynamic bodies are awake (100% sleeping worlds cost ~0 collision work!)
    if active_dyn == 0:
        world.stats.body_count = UInt32(world.body_count)
        world.stats.active_dynamic = 0
        world.stats.sleeping_count = sleeping_cnt
        world.stats.broadphase_pairs = 0
        world.stats.contact_count = 0
        return

    # Pass 2: Flat spatial hash insertion
    var hash_head = world.i32_col(world.off_hash_head)
    var hash_next = world.i32_col(world.off_hash_next)
    var hash_body = world.u32_col(world.off_hash_body)
    var pair_stamp = world.u32_col(world.off_pair_stamp)
    var first_overflow = _build_spatial_hash(world)
    var next_overflow = first_overflow

    # Pass 3: Narrowphase contact generation (planes, overflow and grid pairs)
    var contacts = world.contacts_ptr()
    var contact_count = 0
    var pairs_tested: UInt32 = 0
    var planes = world.u32_col(world.off_planes)

    for idx in range(n):
        var outside_grid = idx == next_overflow
        if outside_grid:
            next_overflow = Int(pair_stamp[unsafe_offset=idx])
        var f = flags[unsafe_offset=idx]
        if (f & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC)) != (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC):
            continue
        if (f & (BODY_FLAG_SLEEPING | BODY_FLAG_TRIGGER)) != 0:
            continue

        # Against static planes
        for p in range(world.plane_count):
            var plane = Int(planes[unsafe_offset=p])
            if (flags[unsafe_offset=plane] & BODY_FLAG_TRIGGER) == 0:
                _collide_plane(world, idx, plane, contacts, contact_count)

        # An overflow query visits all live non-planes. A grid query only
        # needs the overflow list in addition to its regular neighbors.
        if outside_grid:
            for other in range(n):
                if (flags[unsafe_offset=other] & BODY_FLAG_ALIVE) != 0 and shape[unsafe_offset=other] != SHAPE_PLANE:
                    _test_pair(world, idx, other, contact_count, pairs_tested)
            continue
        var overflow = first_overflow
        while overflow < n:
            _test_pair(world, idx, overflow, contact_count, pairs_tested)
            overflow = Int(pair_stamp[unsafe_offset=overflow])

        var stamp_val = UInt32(idx + 1)
        var x0, y0, z0, x1, y1, z1 = world._grid_bounds(idx)
        for cy in range(y0, y1 + 1):
            for cz in range(z0, z1 + 1):
                for cx in range(x0, x1 + 1):
                    var node = Int(hash_head[unsafe_offset=_cell_hash(cx, cy, cz)])
                    while node >= 0:
                        var other = Int(hash_body[unsafe_offset=node])
                        node = Int(hash_next[unsafe_offset=node])
                        if pair_stamp[unsafe_offset=other] == stamp_val:
                            continue
                        pair_stamp[unsafe_offset=other] = stamp_val
                        _test_pair(world, idx, other, contact_count, pairs_tested)

    # Pass 4: Full 6-DOF Sequential Impulse velocity solver (linear + angular + Coulomb friction)
    for _ in range(world.solver_iterations):
        var any_impulse = False
        for ci in range(contact_count):
            var c = contacts[unsafe_offset=ci]
            var a = Int(c.body_a)
            var b = Int(c.body_b)
            var ima = inv_m[unsafe_offset=a]
            var imb = inv_m[unsafe_offset=b]
            var inv_sum = ima + imb
            if inv_sum <= Float32(0.0):
                continue

            var qa = body_quat(world, a)
            var qb = body_quat(world, b)
            var inv_ia = body_inv_inertia(world, a)
            var inv_ib = body_inv_inertia(world, b)
            var cp = Vec3f(c.px, c.py, c.pz)
            var ra = cp - Vec3f(px[unsafe_offset=a], py[unsafe_offset=a], pz[unsafe_offset=a])
            var rb = cp - Vec3f(px[unsafe_offset=b], py[unsafe_offset=b], pz[unsafe_offset=b])
            var n = Vec3f(c.nx, c.ny, c.nz)
            var va = Vec3f(vx[unsafe_offset=a], vy[unsafe_offset=a], vz[unsafe_offset=a])
            var vb = Vec3f(vx[unsafe_offset=b], vy[unsafe_offset=b], vz[unsafe_offset=b])
            var wa = Vec3f(wx[unsafe_offset=a], wy[unsafe_offset=a], wz[unsafe_offset=a])
            var wb = Vec3f(wx[unsafe_offset=b], wy[unsafe_offset=b], wz[unsafe_offset=b])

            var vrel = (vb + wb.cross(rb)) - (va + wa.cross(ra))
            var vel_n = vrel.dot(n)
            var old_imp = c.normal_impulse
            if vel_n >= Float32(-1e-6) and old_imp <= Float32(0.0):
                continue

            var ra_x_n = ra.cross(n)
            var rb_x_n = rb.cross(n)
            var ia_rn = world_inv_inertia_mul(qa, inv_ia, ra_x_n)
            var ib_rn = world_inv_inertia_mul(qb, inv_ib, rb_x_n)
            var inv_m_n = inv_sum + ia_rn.cross(ra).dot(n) + ib_rn.cross(rb).dot(n)
            if inv_m_n <= Float32(1e-10):
                continue

            var e = c.restitution if (-vel_n > RESTITUTION_VEL_THRESHOLD) else Float32(0.0)
            var j = -(Float32(1.0) + e) * vel_n / inv_m_n
            var new_imp = max(old_imp + j, Float32(0.0))
            var dj = new_imp - old_imp
            if abs(dj) <= Float32(1e-7):
                continue
            any_impulse = True
            contacts[unsafe_offset=ci].normal_impulse = new_imp

            var jn_vec = n * dj
            va = va - jn_vec * ima
            vb = vb + jn_vec * imb
            wa = wa - ia_rn * dj
            wb = wb + ib_rn * dj

            # Coulomb tangential friction (6-DOF linear + angular impulse)
            vrel = (vb + wb.cross(rb)) - (va + wa.cross(ra))
            var t_raw = vrel - n * vrel.dot(n)
            var t2 = t_raw.length_sq()
            if t2 > Float32(1e-10) and new_imp > Float32(0.0):
                var t = t_raw * (Float32(1.0) / sqrt(t2))
                var ra_x_t = ra.cross(t)
                var rb_x_t = rb.cross(t)
                var ia_rt = world_inv_inertia_mul(qa, inv_ia, ra_x_t)
                var ib_rt = world_inv_inertia_mul(qb, inv_ib, rb_x_t)
                var inv_m_t = inv_sum + ia_rt.cross(ra).dot(t) + ib_rt.cross(rb).dot(t)
                if inv_m_t > Float32(1e-10):
                    var jt = -vrel.dot(t) / inv_m_t
                    var max_f = new_imp * c.friction
                    jt = min(max(jt, -max_f), max_f)
                    var jt_vec = t * jt
                    va = va - jt_vec * ima
                    vb = vb + jt_vec * imb
                    wa = wa - ia_rt * jt
                    wb = wb + ib_rt * jt

            vx[unsafe_offset=a] = va.x; vy[unsafe_offset=a] = va.y; vz[unsafe_offset=a] = va.z
            vx[unsafe_offset=b] = vb.x; vy[unsafe_offset=b] = vb.y; vz[unsafe_offset=b] = vb.z
            wx[unsafe_offset=a] = wa.x; wy[unsafe_offset=a] = wa.y; wz[unsafe_offset=a] = wa.z
            wx[unsafe_offset=b] = wb.x; wy[unsafe_offset=b] = wb.y; wz[unsafe_offset=b] = wb.z
        if not any_impulse:
            break

    # Baumgarte positional projection (deduplicated per body pair so multi-corner OBBs never overcorrect)
    var ci_pos = 0
    while ci_pos < contact_count:
        var c = contacts[unsafe_offset=ci_pos]
        var max_pen = c.penetration
        var cj = ci_pos + 1
        while (
            cj < contact_count
            and contacts[unsafe_offset=cj].body_a == c.body_a
            and contacts[unsafe_offset=cj].body_b == c.body_b
        ):
            if contacts[unsafe_offset=cj].penetration > max_pen:
                max_pen = contacts[unsafe_offset=cj].penetration
            cj += 1
        ci_pos = cj
        var corr_mag = max(max_pen - BAUMGARTE_SLOP, Float32(0.0)) * BAUMGARTE_BETA
        if corr_mag <= Float32(0.0):
            continue
        var a = Int(c.body_a)
        var b = Int(c.body_b)
        var ima = inv_m[unsafe_offset=a]
        var imb = inv_m[unsafe_offset=b]
        var inv_sum = ima + imb
        if inv_sum <= Float32(0.0):
            continue
        var scale = corr_mag / inv_sum
        px[unsafe_offset=a] -= c.nx * scale * ima
        py[unsafe_offset=a] -= c.ny * scale * ima
        pz[unsafe_offset=a] -= c.nz * scale * ima
        px[unsafe_offset=b] += c.nx * scale * imb
        py[unsafe_offset=b] += c.ny * scale * imb
        pz[unsafe_offset=b] += c.nz * scale * imb

    # Pass 5: Sleep timer evaluation (transitions resting bodies cleanly to BODY_FLAG_SLEEPING)
    for idx in range(n):
        var f = flags[unsafe_offset=idx]
        if (f & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC)) != (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC):
            continue
        if (f & BODY_FLAG_SLEEPING) != 0:
            continue
        var v2 = vx[unsafe_offset=idx] * vx[unsafe_offset=idx] + vy[unsafe_offset=idx] * vy[unsafe_offset=idx] + vz[unsafe_offset=idx] * vz[unsafe_offset=idx]
        var w2 = wx[unsafe_offset=idx] * wx[unsafe_offset=idx] + wy[unsafe_offset=idx] * wy[unsafe_offset=idx] + wz[unsafe_offset=idx] * wz[unsafe_offset=idx]
        if v2 < world.sleep_lin_vel2 and w2 < world.sleep_ang_vel2:
            var t = slp_t[unsafe_offset=idx] + dt
            slp_t[unsafe_offset=idx] = t
            if t >= world.sleep_delay_sec:
                vx[unsafe_offset=idx] = 0.0; vy[unsafe_offset=idx] = 0.0; vz[unsafe_offset=idx] = 0.0
                wx[unsafe_offset=idx] = 0.0; wy[unsafe_offset=idx] = 0.0; wz[unsafe_offset=idx] = 0.0
                flags[unsafe_offset=idx] = (f | BODY_FLAG_SLEEPING) & ~BODY_FLAG_DIRTY_OUT
                sleeping_cnt += 1
                active_dyn -= 1
        else:
            slp_t[unsafe_offset=idx] = 0.0

    world.stats.body_count = UInt32(world.body_count)
    world.stats.active_dynamic = active_dyn
    world.stats.sleeping_count = sleeping_cnt
    world.stats.broadphase_pairs = pairs_tested
    world.stats.contact_count = UInt32(contact_count)


def physics_raycast(
    world: PhysicsWorld,
    origin: Vec3f,
    dir: Vec3f,
    max_dist: Float32,
) -> RaycastHit:
    """Exact 3D raycast against all alive Sphere, Box, Capsule, and Plane bodies."""
    var best = RaycastHit.miss()
    if (
        world.storage_ptr == 0
        or not (_vec3_finite(origin) and _vec3_finite(dir) and _f32_finite(max_dist))
        or max_dist <= 0.0
        or dir.length_sq() <= Float32(1e-12)
    ):
        return best
    var d = dir.normalized()
    var best_t = max_dist
    var flags = world.u32_col(world.off_flags)
    var shape = world.u32_col(world.off_shape)
    var gen = world.u32_col(world.off_gen)
    var ent = world.u64_col(world.off_entity)
    var px = world.f32_col(world.off_px)
    var py = world.f32_col(world.off_py)
    var pz = world.f32_col(world.off_pz)
    var hx = world.f32_col(world.off_hx)
    var hy = world.f32_col(world.off_hy)
    var hz = world.f32_col(world.off_hz)

    for idx in range(world.high_water):
        if (flags[unsafe_offset=idx] & BODY_FLAG_ALIVE) == 0:
            continue
        var sk = shape[unsafe_offset=idx]
        var c = Vec3f(px[unsafe_offset=idx], py[unsafe_offset=idx], pz[unsafe_offset=idx])
        var hit_t: Float32 = -1.0
        var hit_n = Vec3f(0.0, 1.0, 0.0)

        if sk == SHAPE_PLANE:
            var n = Vec3f(hx[unsafe_offset=idx], hy[unsafe_offset=idx], hz[unsafe_offset=idx])
            var denom = d.dot(n)
            if abs(denom) > 1e-6:
                var diff = Vec3f(c.x - origin.x, c.y - origin.y, c.z - origin.z)
                var t = diff.dot(n) / denom
                if t >= 0.0 and t < best_t:
                    hit_t = t
                    hit_n = n if denom < 0.0 else Vec3f(-n.x, -n.y, -n.z)
        elif sk == SHAPE_SPHERE:
            var t_tmp = Float32(0.0)
            var n_tmp = Vec3f(0.0, 1.0, 0.0)
            if ray_vs_sphere(origin, d, best_t, c, hx[unsafe_offset=idx], False, t_tmp, n_tmp):
                hit_t = t_tmp
                hit_n = n_tmp
        elif sk == SHAPE_CAPSULE:
            var t_tmp = Float32(0.0)
            var n_tmp = Vec3f(0.0, 1.0, 0.0)
            if ray_vs_oriented_capsule(
                origin, d, best_t, c, body_quat(world, idx), hx[unsafe_offset=idx], hy[unsafe_offset=idx], False, t_tmp, n_tmp
            ):
                hit_t = t_tmp
                hit_n = n_tmp
        else:
            var t_tmp = Float32(0.0)
            var n_tmp = Vec3f(0.0, 1.0, 0.0)
            if ray_vs_oriented_box(
                origin,
                d,
                best_t,
                c,
                body_quat(world, idx),
                hx[unsafe_offset=idx],
                hy[unsafe_offset=idx],
                hz[unsafe_offset=idx],
                False,
                t_tmp,
                n_tmp,
            ):
                hit_t = t_tmp
                hit_n = n_tmp

        if hit_t >= 0.0 and hit_t < best_t:
            best_t = hit_t
            best = RaycastHit(
                body_handle_make(UInt32(idx), gen[unsafe_offset=idx]),
                ent[unsafe_offset=idx],
                Vec3f(origin.x + d.x * hit_t, origin.y + d.y * hit_t, origin.z + d.z * hit_t),
                hit_n,
                hit_t,
                1,
            )
    return best


def physics_overlap_sphere(
    world: PhysicsWorld,
    center: Vec3f,
    radius: Float32,
    out_handles: Pointer[UInt64, MutUntrackedOrigin],
    max_out: Int,
) -> Int:
    """Returns up to `max_out` body handles overlapping the query sphere (exact narrowphase)."""
    if world.storage_ptr == 0 or not (_vec3_finite(center) and _f32_finite(radius)) or radius < 0.0 or max_out <= 0:
        return 0
    var count = 0
    var flags = world.u32_col(world.off_flags)
    var shape = world.u32_col(world.off_shape)
    var gen = world.u32_col(world.off_gen)
    var px = world.f32_col(world.off_px)
    var py = world.f32_col(world.off_py)
    var pz = world.f32_col(world.off_pz)
    var hx = world.f32_col(world.off_hx)
    var hy = world.f32_col(world.off_hy)
    var hz = world.f32_col(world.off_hz)

    for idx in range(world.high_water):
        if count >= max_out:
            break
        if (flags[unsafe_offset=idx] & BODY_FLAG_ALIVE) == 0:
            continue
        var sk = shape[unsafe_offset=idx]
        var bp = Vec3f(px[unsafe_offset=idx], py[unsafe_offset=idx], pz[unsafe_offset=idx])
        if sphere_overlaps_oriented_shape(
            center,
            radius,
            sk,
            bp,
            body_quat(world, idx),
            hx[unsafe_offset=idx],
            hy[unsafe_offset=idx],
            hz[unsafe_offset=idx],
        ):
            out_handles[unsafe_offset=count] = body_handle_make(UInt32(idx), gen[unsafe_offset=idx])
            count += 1
    return count
