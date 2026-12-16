"""SIMD integration, spatial-hash broadphase, narrowphase, Sequential Impulse solver, and 3D queries."""

from std.math import floor, sqrt
from math.vec import TILE_WIDTH, TileF32, Vec3f
from .types import (
    BODY_FLAG_ALIVE,
    BODY_FLAG_DIRTY_OUT,
    BODY_FLAG_DYNAMIC,
    BODY_FLAG_SLEEPING,
    HASH_TABLE_MASK,
    HASH_TABLE_SIZE,
    INVALID_BODY,
    SHAPE_BOX,
    SHAPE_CAPSULE,
    SHAPE_PLANE,
    SHAPE_SPHERE,
    ContactManifold,
    RaycastHit,
    body_handle_make,
)
from .world import PhysicsWorld

comptime BAUMGARTE_SLOP: Float32 = 0.004
comptime BAUMGARTE_BETA: Float32 = 0.35
comptime RESTITUTION_VEL_THRESHOLD: Float32 = 0.8


def _cell_hash(cx: Int32, cy: Int32, cz: Int32) -> Int:
    var h = UInt32(cx) * 73856093 ^ UInt32(cy) * 19349663 ^ UInt32(cz) * 83492791
    return Int(h) & HASH_TABLE_MASK


def _body_aabb_extents(shape: UInt32, hx: Float32, hy: Float32, hz: Float32) -> Vec3f:
    if shape == SHAPE_SPHERE:
        return Vec3f(hx, hx, hx)
    if shape == SHAPE_CAPSULE:
        return Vec3f(hx, hy + hx, hx)
    return Vec3f(hx, hy, hz)


def _collide_plane(
    world: PhysicsWorld,
    a: Int,
    plane_idx: Int,
    out_contacts: Pointer[ContactManifold, MutUntrackedOrigin],
    mut contact_count: Int,
):
    if contact_count >= world.contact_cap:
        return
    var px = world.f32_col(world.off_px)[unsafe_offset=a]
    var py = world.f32_col(world.off_py)[unsafe_offset=a]
    var pz = world.f32_col(world.off_pz)[unsafe_offset=a]
    var hx = world.f32_col(world.off_hx)[unsafe_offset=a]
    var hy = world.f32_col(world.off_hy)[unsafe_offset=a]
    var hz = world.f32_col(world.off_hz)[unsafe_offset=a]
    var shape = world.u32_col(world.off_shape)[unsafe_offset=a]

    var p0x = world.f32_col(world.off_px)[unsafe_offset=plane_idx]
    var p0y = world.f32_col(world.off_py)[unsafe_offset=plane_idx]
    var p0z = world.f32_col(world.off_pz)[unsafe_offset=plane_idx]
    var nx = world.f32_col(world.off_hx)[unsafe_offset=plane_idx]
    var ny = world.f32_col(world.off_hy)[unsafe_offset=plane_idx]
    var nz = world.f32_col(world.off_hz)[unsafe_offset=plane_idx]

    var dist = (px - p0x) * nx + (py - p0y) * ny + (pz - p0z) * nz
    var support: Float32 = hx
    if shape == SHAPE_BOX:
        support = abs(nx) * hx + abs(ny) * hy + abs(nz) * hz
    elif shape == SHAPE_CAPSULE:
        support = hx + abs(ny) * hy

    var pen = support - dist
    if pen <= 0.0:
        return

    var rest = min(
        world.f32_col(world.off_restitution)[unsafe_offset=a],
        world.f32_col(world.off_restitution)[unsafe_offset=plane_idx],
    )
    var fric = sqrt(
        world.f32_col(world.off_friction)[unsafe_offset=a]
        * world.f32_col(world.off_friction)[unsafe_offset=plane_idx]
    )
    # Normal points from A to B (into plane -> -n so impulse pushes A along +n)
    out_contacts[unsafe_offset=contact_count] = ContactManifold(
        UInt32(a),
        UInt32(plane_idx),
        -nx,
        -ny,
        -nz,
        pen,
        px - nx * support,
        py - ny * support,
        pz - nz * support,
        0.0,
        rest,
        fric,
    )
    contact_count += 1


def _collide_pair(
    world: PhysicsWorld,
    a: Int,
    b: Int,
    out_contacts: Pointer[ContactManifold, MutUntrackedOrigin],
    mut contact_count: Int,
):
    if contact_count >= world.contact_cap:
        return
    # Fast AABB overlap reject
    if (
        world.f32_col(world.off_max_x)[unsafe_offset=a] < world.f32_col(world.off_min_x)[unsafe_offset=b]
        or world.f32_col(world.off_min_x)[unsafe_offset=a] > world.f32_col(world.off_max_x)[unsafe_offset=b]
        or world.f32_col(world.off_max_y)[unsafe_offset=a] < world.f32_col(world.off_min_y)[unsafe_offset=b]
        or world.f32_col(world.off_min_y)[unsafe_offset=a] > world.f32_col(world.off_max_y)[unsafe_offset=b]
        or world.f32_col(world.off_max_z)[unsafe_offset=a] < world.f32_col(world.off_min_z)[unsafe_offset=b]
        or world.f32_col(world.off_min_z)[unsafe_offset=a] > world.f32_col(world.off_max_z)[unsafe_offset=b]
    ):
        return

    var sa = world.u32_col(world.off_shape)[unsafe_offset=a]
    var sb = world.u32_col(world.off_shape)[unsafe_offset=b]
    var ax = world.f32_col(world.off_px)[unsafe_offset=a]
    var ay = world.f32_col(world.off_py)[unsafe_offset=a]
    var az = world.f32_col(world.off_pz)[unsafe_offset=a]
    var bx = world.f32_col(world.off_px)[unsafe_offset=b]
    var by = world.f32_col(world.off_py)[unsafe_offset=b]
    var bz = world.f32_col(world.off_pz)[unsafe_offset=b]
    var ahx = world.f32_col(world.off_hx)[unsafe_offset=a]
    var ahy = world.f32_col(world.off_hy)[unsafe_offset=a]
    var ahz = world.f32_col(world.off_hz)[unsafe_offset=a]
    var bhx = world.f32_col(world.off_hx)[unsafe_offset=b]
    var bhy = world.f32_col(world.off_hy)[unsafe_offset=b]
    var bhz = world.f32_col(world.off_hz)[unsafe_offset=b]

    var nx: Float32 = 0.0
    var ny: Float32 = 1.0
    var nz: Float32 = 0.0
    var pen: Float32
    var cx: Float32 = (ax + bx) * 0.5
    var cy: Float32 = (ay + by) * 0.5
    var cz: Float32 = (az + bz) * 0.5

    if sa == SHAPE_SPHERE and sb == SHAPE_SPHERE:
        var dx = bx - ax; var dy = by - ay; var dz = bz - az
        var rsum = ahx + bhx
        var d2 = dx * dx + dy * dy + dz * dz
        if d2 >= rsum * rsum:
            return
        var d = sqrt(max(d2, Float32(1e-12)))
        if d > 1e-5:
            var inv_d = Float32(1.0) / d
            nx = dx * inv_d; ny = dy * inv_d; nz = dz * inv_d
        pen = rsum - d
        cx = ax + nx * ahx; cy = ay + ny * ahx; cz = az + nz * ahx
    elif (sa == SHAPE_SPHERE and sb == SHAPE_BOX) or (sa == SHAPE_BOX and sb == SHAPE_SPHERE):
        var sp_is_a = sa == SHAPE_SPHERE
        var sx = ax if sp_is_a else bx
        var sy = ay if sp_is_a else by
        var sz = az if sp_is_a else bz
        var sr = ahx if sp_is_a else bhx
        var box_x = bx if sp_is_a else ax
        var box_y = by if sp_is_a else ay
        var box_z = bz if sp_is_a else az
        var ex = bhx if sp_is_a else ahx
        var ey = bhy if sp_is_a else ahy
        var ez = bhz if sp_is_a else ahz

        var lx = sx - box_x; var ly = sy - box_y; var lz = sz - box_z
        var clx = min(max(lx, -ex), ex)
        var cly = min(max(ly, -ey), ey)
        var clz = min(max(lz, -ez), ez)
        var dx = lx - clx; var dy = ly - cly; var dz = lz - clz
        var d2 = dx * dx + dy * dy + dz * dz
        if d2 >= sr * sr:
            return
        var s2b_x: Float32
        var s2b_y: Float32
        var s2b_z: Float32
        if d2 > 1e-10:
            var d = sqrt(d2)
            var inv_d = Float32(1.0) / d
            # Vector from sphere to box closest point is (-dx, -dy, -dz)
            s2b_x = -dx * inv_d; s2b_y = -dy * inv_d; s2b_z = -dz * inv_d
            pen = sr - d
        else:
            var ox = ex - abs(lx); var oy = ey - abs(ly); var oz = ez - abs(lz)
            if ox <= oy and ox <= oz:
                s2b_x = Float32(-1.0) if lx >= 0.0 else Float32(1.0)
                s2b_y = 0.0; s2b_z = 0.0; pen = ox + sr
            elif oy <= oz:
                s2b_x = 0.0; s2b_y = Float32(-1.0) if ly >= 0.0 else Float32(1.0)
                s2b_z = 0.0; pen = oy + sr
            else:
                s2b_x = 0.0; s2b_y = 0.0
                s2b_z = Float32(-1.0) if lz >= 0.0 else Float32(1.0); pen = oz + sr
        var sign: Float32 = 1.0 if sp_is_a else -1.0
        nx = s2b_x * sign; ny = s2b_y * sign; nz = s2b_z * sign
        cx = box_x + clx; cy = box_y + cly; cz = box_z + clz
    elif sa == SHAPE_CAPSULE or sb == SHAPE_CAPSULE:
        # Closest point on vertical capsule segment vs sphere/box/capsule
        var ca_is_a = sa == SHAPE_CAPSULE
        var cpx = ax if ca_is_a else bx
        var cpy = ay if ca_is_a else by
        var cpz = az if ca_is_a else bz
        var cr = ahx if ca_is_a else bhx
        var ch = ahy if ca_is_a else bhy
        var opx = bx if ca_is_a else ax
        var opy = by if ca_is_a else ay
        var opz = bz if ca_is_a else az
        var oshape = sb if ca_is_a else sa
        var ohx = bhx if ca_is_a else ahx
        var ohy = bhy if ca_is_a else ahy
        var ohz = bhz if ca_is_a else ahz

        var seg_y = min(max(opy, cpy - ch), cpy + ch)
        var other_y = opy
        if oshape == SHAPE_CAPSULE:
            other_y = min(max(seg_y, opy - ohy), opy + ohy)
            seg_y = min(max(other_y, cpy - ch), cpy + ch)
        elif oshape == SHAPE_BOX:
            var clx = min(max(cpx - opx, -ohx), ohx)
            var cly = min(max(seg_y - opy, -ohy), ohy)
            var clz = min(max(cpz - opz, -ohz), ohz)
            var dx = (opx + clx) - cpx
            var dy = (opy + cly) - seg_y
            var dz = (opz + clz) - cpz
            var d2 = dx * dx + dy * dy + dz * dz
            if d2 >= cr * cr:
                return
            var d = sqrt(max(d2, Float32(1e-12)))
            var sign: Float32 = 1.0 if ca_is_a else -1.0
            if d > 1e-5:
                nx = (dx / d) * sign; ny = (dy / d) * sign; nz = (dz / d) * sign
            pen = cr - d
            cx = opx + clx; cy = opy + cly; cz = opz + clz
            out_contacts[unsafe_offset=contact_count] = ContactManifold(
                UInt32(a), UInt32(b), nx, ny, nz, pen, cx, cy, cz, 0.0,
                min(world.f32_col(world.off_restitution)[unsafe_offset=a], world.f32_col(world.off_restitution)[unsafe_offset=b]),
                sqrt(world.f32_col(world.off_friction)[unsafe_offset=a] * world.f32_col(world.off_friction)[unsafe_offset=b]),
            )
            contact_count += 1
            return

        var dx = opx - cpx; var dy = other_y - seg_y; var dz = opz - cpz
        var rsum = cr + ohx
        var d2 = dx * dx + dy * dy + dz * dz
        if d2 >= rsum * rsum:
            return
        var d = sqrt(max(d2, Float32(1e-12)))
        var sign: Float32 = 1.0 if ca_is_a else -1.0
        if d > 1e-5:
            nx = (dx / d) * sign; ny = (dy / d) * sign; nz = (dz / d) * sign
        pen = rsum - d
    else:
        # Box-Box minimum penetration axis (3-axis SAT)
        var dx = bx - ax; var dy = by - ay; var dz = bz - az
        var ox = (ahx + bhx) - abs(dx)
        var oy = (ahy + bhy) - abs(dy)
        var oz = (ahz + bhz) - abs(dz)
        if ox <= 0.0 or oy <= 0.0 or oz <= 0.0:
            return
        if oy <= ox and oy <= oz:
            nx = 0.0; ny = Float32(1.0) if dy >= 0.0 else Float32(-1.0); nz = 0.0; pen = oy
        elif ox <= oz:
            nx = Float32(1.0) if dx >= 0.0 else Float32(-1.0); ny = 0.0; nz = 0.0; pen = ox
        else:
            nx = 0.0; ny = 0.0; nz = Float32(1.0) if dz >= 0.0 else Float32(-1.0); pen = oz

    if pen <= 0.0:
        return
    var rest = min(
        world.f32_col(world.off_restitution)[unsafe_offset=a],
        world.f32_col(world.off_restitution)[unsafe_offset=b],
    )
    var fric = sqrt(
        world.f32_col(world.off_friction)[unsafe_offset=a]
        * world.f32_col(world.off_friction)[unsafe_offset=b]
    )
    out_contacts[unsafe_offset=contact_count] = ContactManifold(
        UInt32(a), UInt32(b), nx, ny, nz, pen, cx, cy, cz, 0.0, rest, fric
    )
    contact_count += 1


def _wake_idx(mut world: PhysicsWorld, idx: Int):
    var flg = world.u32_col(world.off_flags)[unsafe_offset=idx]
    if (flg & BODY_FLAG_DYNAMIC) != 0 and (flg & BODY_FLAG_SLEEPING) != 0:
        world.u32_col(world.off_flags)[unsafe_offset=idx] = flg & ~BODY_FLAG_SLEEPING
        world.f32_col(world.off_sleep_timer)[unsafe_offset=idx] = 0.0


def physics_step(mut world: PhysicsWorld, dt_raw: Float32):
    """Steps SoA rigid-body dynamics: SIMD integrate -> spatial hash -> narrowphase -> impulse solver -> sleep."""
    if world.storage_ptr == 0 or world.body_count == 0:
        return
    var dt = min(max(dt_raw, Float32(1e-4)), Float32(0.05))
    var n = world.high_water

    var px = world.f32_col(world.off_px)
    var py = world.f32_col(world.off_py)
    var pz = world.f32_col(world.off_pz)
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

    # Pass 1: Semi-implicit Euler gravity + damping + position update (W=8 SIMD fast path for awake chunks)
    var gx_dt = TileF32(world.gravity_x * dt)
    var gy_dt = TileF32(world.gravity_y * dt)
    var gz_dt = TileF32(world.gravity_z * dt)
    var dt_v = TileF32(dt)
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
            vx.unsafe_store[width=TILE_WIDTH](i, nvx)
            vy.unsafe_store[width=TILE_WIDTH](i, nvy)
            vz.unsafe_store[width=TILE_WIDTH](i, nvz)
            wx.unsafe_store[width=TILE_WIDTH](i, wx.unsafe_load[width=TILE_WIDTH](i) * ascale)
            wy.unsafe_store[width=TILE_WIDTH](i, wy.unsafe_load[width=TILE_WIDTH](i) * ascale)
            wz.unsafe_store[width=TILE_WIDTH](i, wz.unsafe_load[width=TILE_WIDTH](i) * ascale)
            px.unsafe_store[width=TILE_WIDTH](i, px.unsafe_load[width=TILE_WIDTH](i) + nvx * dt_v)
            py.unsafe_store[width=TILE_WIDTH](i, py.unsafe_load[width=TILE_WIDTH](i) + nvy * dt_v)
            pz.unsafe_store[width=TILE_WIDTH](i, pz.unsafe_load[width=TILE_WIDTH](i) + nvz * dt_v)
            active_dyn += UInt32(TILE_WIDTH)
            for k in range(TILE_WIDTH):
                var idx = i + k
                flags[unsafe_offset=idx] |= BODY_FLAG_DIRTY_OUT
                var ext = _body_aabb_extents(shape[unsafe_offset=idx], hx[unsafe_offset=idx], hy[unsafe_offset=idx], hz[unsafe_offset=idx])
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
                    flags[unsafe_offset=idx] = f | BODY_FLAG_DIRTY_OUT
            if shape[unsafe_offset=idx] != SHAPE_PLANE:
                var ext = _body_aabb_extents(shape[unsafe_offset=idx], hx[unsafe_offset=idx], hy[unsafe_offset=idx], hz[unsafe_offset=idx])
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
                    vx[unsafe_offset=i] = (vx[unsafe_offset=i] + world.gravity_x * dt) * ls
                    vy[unsafe_offset=i] = (vy[unsafe_offset=i] + world.gravity_y * dt) * ls
                    vz[unsafe_offset=i] = (vz[unsafe_offset=i] + world.gravity_z * dt) * ls
                    px[unsafe_offset=i] += vx[unsafe_offset=i] * dt
                    py[unsafe_offset=i] += vy[unsafe_offset=i] * dt
                    pz[unsafe_offset=i] += vz[unsafe_offset=i] * dt
                    flags[unsafe_offset=i] = f | BODY_FLAG_DIRTY_OUT
            if shape[unsafe_offset=i] != SHAPE_PLANE:
                var ext = _body_aabb_extents(shape[unsafe_offset=i], hx[unsafe_offset=i], hy[unsafe_offset=i], hz[unsafe_offset=i])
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
    for b in range(HASH_TABLE_SIZE):
        hash_head[unsafe_offset=b] = -1

    var node_count = 0
    var inv_c = world.inv_cell_size
    for idx in range(n):
        var f = flags[unsafe_offset=idx]
        if (f & BODY_FLAG_ALIVE) == 0 or shape[unsafe_offset=idx] == SHAPE_PLANE:
            continue
        var x0 = Int32(floor(min_x[unsafe_offset=idx] * inv_c))
        var y0 = Int32(floor(min_y[unsafe_offset=idx] * inv_c))
        var z0 = Int32(floor(min_z[unsafe_offset=idx] * inv_c))
        var x1 = min(Int32(floor(max_x[unsafe_offset=idx] * inv_c)), x0 + 3)
        var y1 = min(Int32(floor(max_y[unsafe_offset=idx] * inv_c)), y0 + 3)
        var z1 = min(Int32(floor(max_z[unsafe_offset=idx] * inv_c)), z0 + 3)
        var cy = y0
        while cy <= y1:
            var cz = z0
            while cz <= z1:
                var cx = x0
                while cx <= x1:
                    if node_count < world.hash_node_cap:
                        var bucket = _cell_hash(cx, cy, cz)
                        hash_body[unsafe_offset=node_count] = UInt32(idx)
                        hash_next[unsafe_offset=node_count] = hash_head[unsafe_offset=bucket]
                        hash_head[unsafe_offset=bucket] = Int32(node_count)
                        node_count += 1
                    cx += 1
                cz += 1
            cy += 1

    # Pass 3: Narrowphase contact generation (planes + spatial hash pairs)
    var contacts = world.contacts_ptr()
    var contact_count = 0
    var pairs_tested: UInt32 = 0
    var planes = world.u32_col(world.off_planes)

    for idx in range(n):
        pair_stamp[unsafe_offset=idx] = 0

    for idx in range(n):
        var f = flags[unsafe_offset=idx]
        if (f & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC)) != (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC):
            continue
        if (f & BODY_FLAG_SLEEPING) != 0:
            continue

        # Against static planes
        for p in range(world.plane_count):
            _collide_plane(world, idx, Int(planes[unsafe_offset=p]), contacts, contact_count)

        # Against spatial-hash neighbors
        var stamp_val = UInt32(idx + 1)
        var x0 = Int32(floor(min_x[unsafe_offset=idx] * inv_c))
        var y0 = Int32(floor(min_y[unsafe_offset=idx] * inv_c))
        var z0 = Int32(floor(min_z[unsafe_offset=idx] * inv_c))
        var x1 = min(Int32(floor(max_x[unsafe_offset=idx] * inv_c)), x0 + 3)
        var y1 = min(Int32(floor(max_y[unsafe_offset=idx] * inv_c)), y0 + 3)
        var z1 = min(Int32(floor(max_z[unsafe_offset=idx] * inv_c)), z0 + 3)

        var cy = y0
        while cy <= y1:
            var cz = z0
            while cz <= z1:
                var cx = x0
                while cx <= x1:
                    var node = Int(hash_head[unsafe_offset=_cell_hash(cx, cy, cz)])
                    while node >= 0:
                        var other = Int(hash_body[unsafe_offset=node])
                        node = Int(hash_next[unsafe_offset=node])
                        if other == idx:
                            continue
                        var oflg = flags[unsafe_offset=other]
                        # For two awake dynamic bodies, test only once (idx < other)
                        if (oflg & BODY_FLAG_DYNAMIC) != 0 and (oflg & BODY_FLAG_SLEEPING) == 0 and other < idx:
                            continue
                        if pair_stamp[unsafe_offset=other] == stamp_val:
                            continue
                        pair_stamp[unsafe_offset=other] = stamp_val
                        pairs_tested += 1
                        var prev_c = contact_count
                        _collide_pair(world, idx, other, contacts, contact_count)
                        if contact_count > prev_c and (oflg & BODY_FLAG_SLEEPING) != 0:
                            _wake_idx(world, other)
                    cx += 1
                cz += 1
            cy += 1

    # Pass 4: Sequential Impulse velocity solver + Coulomb friction + Baumgarte position stabilization
    for _ in range(world.solver_iterations):
        var any_impulse = False
        for ci in range(contact_count):
            var c = contacts[unsafe_offset=ci]
            var a = Int(c.body_a)
            var b = Int(c.body_b)
            var ima = inv_m[unsafe_offset=a]
            var imb = inv_m[unsafe_offset=b]
            var inv_sum = ima + imb
            if inv_sum <= 0.0:
                continue

            var vax = vx[unsafe_offset=a]; var vay = vy[unsafe_offset=a]; var vaz = vz[unsafe_offset=a]
            var vbx = vx[unsafe_offset=b]; var vby = vy[unsafe_offset=b]; var vbz = vz[unsafe_offset=b]
            var rvx = vbx - vax
            var rvy = vby - vay
            var rvz = vbz - vaz
            var vel_n = rvx * c.nx + rvy * c.ny + rvz * c.nz
            if vel_n >= -1e-6:
                continue

            var e = c.restitution if (-vel_n > RESTITUTION_VEL_THRESHOLD) else Float32(0.0)
            var j = -(Float32(1.0) + e) * vel_n / inv_sum
            var old_imp = c.normal_impulse
            var new_imp = max(old_imp + j, Float32(0.0))
            var dj = new_imp - old_imp
            if dj <= 1e-7:
                continue
            any_impulse = True
            contacts[unsafe_offset=ci].normal_impulse = new_imp

            var jx = dj * c.nx; var jy = dj * c.ny; var jz = dj * c.nz
            vax -= jx * ima; vay -= jy * ima; vaz -= jz * ima
            vbx += jx * imb; vby += jy * imb; vbz += jz * imb

            # Coulomb tangential friction
            rvx = vbx - vax; rvy = vby - vay; rvz = vbz - vaz
            var vn2 = rvx * c.nx + rvy * c.ny + rvz * c.nz
            var tx = rvx - vn2 * c.nx
            var ty = rvy - vn2 * c.ny
            var tz = rvz - vn2 * c.nz
            var t2 = tx * tx + ty * ty + tz * tz
            if t2 > 1e-10:
                var inv_t = Float32(1.0) / sqrt(t2)
                tx *= inv_t; ty *= inv_t; tz *= inv_t
                var jt = -(rvx * tx + rvy * ty + rvz * tz) / inv_sum
                var max_f = new_imp * c.friction
                jt = min(max(jt, -max_f), max_f)
                vax -= jt * tx * ima; vay -= jt * ty * ima; vaz -= jt * tz * ima
                vbx += jt * tx * imb; vby += jt * ty * imb; vbz += jt * tz * imb

            vx[unsafe_offset=a] = vax; vy[unsafe_offset=a] = vay; vz[unsafe_offset=a] = vaz
            vx[unsafe_offset=b] = vbx; vy[unsafe_offset=b] = vby; vz[unsafe_offset=b] = vbz
        if not any_impulse:
            break

    # Baumgarte positional projection (prevents sinking without injecting bounce energy)
    for ci in range(contact_count):
        var c = contacts[unsafe_offset=ci]
        var corr_mag = max(c.penetration - BAUMGARTE_SLOP, Float32(0.0)) * BAUMGARTE_BETA
        if corr_mag <= 0.0:
            continue
        var a = Int(c.body_a)
        var b = Int(c.body_b)
        var ima = inv_m[unsafe_offset=a]
        var imb = inv_m[unsafe_offset=b]
        var inv_sum = ima + imb
        if inv_sum <= 0.0:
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
    if world.storage_ptr == 0 or max_dist <= 0.0:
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
            var r = hx[unsafe_offset=idx]
            var oc = Vec3f(origin.x - c.x, origin.y - c.y, origin.z - c.z)
            var b = oc.dot(d)
            var disc = b * b - (oc.dot(oc) - r * r)
            if disc >= 0.0:
                var t = -b - sqrt(disc)
                if t >= 0.0 and t < best_t:
                    hit_t = t
                    var hp = Vec3f(origin.x + d.x * t - c.x, origin.y + d.y * t - c.y, origin.z + d.z * t - c.z)
                    hit_n = hp.normalized()
        else:
            # AABB slab ray test (exact for Box, tight bounding volume for Capsule)
            var ex = hx[unsafe_offset=idx]
            var ey = (hy[unsafe_offset=idx] + hx[unsafe_offset=idx]) if sk == SHAPE_CAPSULE else hy[unsafe_offset=idx]
            var ez = hx[unsafe_offset=idx] if sk == SHAPE_CAPSULE else hz[unsafe_offset=idx]
            var tmin: Float32 = 0.0
            var tmax: Float32 = best_t
            var axis = -1
            var sign: Float32 = 1.0

            var mins = InlineTuple3(c.x - ex, c.y - ey, c.z - ez)
            var maxs = InlineTuple3(c.x + ex, c.y + ey, c.z + ez)
            var ok = True
            for a in range(3):
                var ro = origin.x if a == 0 else (origin.y if a == 1 else origin.z)
                var rd = d.x if a == 0 else (d.y if a == 1 else d.z)
                var lo = mins.get(a)
                var hi = maxs.get(a)
                if abs(rd) < 1e-7:
                    if ro < lo or ro > hi:
                        ok = False
                        break
                else:
                    var inv_d = Float32(1.0) / rd
                    var t1 = (lo - ro) * inv_d
                    var t2 = (hi - ro) * inv_d
                    var s: Float32 = -1.0
                    if t1 > t2:
                        var tmp = t1; t1 = t2; t2 = tmp; s = 1.0
                    if t1 > tmin:
                        tmin = t1; axis = a; sign = s
                    if t2 < tmax:
                        tmax = t2
                    if tmin > tmax:
                        ok = False
                        break
            if ok and tmin >= 0.0 and tmin < best_t:
                hit_t = tmin
                if axis == 0:
                    hit_n = Vec3f(sign, 0.0, 0.0)
                elif axis == 1:
                    hit_n = Vec3f(0.0, sign, 0.0)
                elif axis == 2:
                    hit_n = Vec3f(0.0, 0.0, sign)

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


@fieldwise_init
struct InlineTuple3(Copyable, Movable, TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32

    def get(self, idx: Int) -> Float32:
        return self.x if idx == 0 else (self.y if idx == 1 else self.z)


def physics_overlap_sphere(
    world: PhysicsWorld,
    center: Vec3f,
    radius: Float32,
    out_handles: Pointer[UInt64, MutUntrackedOrigin],
    max_out: Int,
) -> Int:
    """Returns up to `max_out` body handles overlapping the query sphere."""
    if world.storage_ptr == 0 or radius < 0.0 or max_out <= 0:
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
        if sk == SHAPE_PLANE:
            continue
        var ext = _body_aabb_extents(sk, hx[unsafe_offset=idx], hy[unsafe_offset=idx], hz[unsafe_offset=idx])
        var dx = max(abs(center.x - px[unsafe_offset=idx]) - ext.x, Float32(0.0))
        var dy = max(abs(center.y - py[unsafe_offset=idx]) - ext.y, Float32(0.0))
        var dz = max(abs(center.z - pz[unsafe_offset=idx]) - ext.z, Float32(0.0))
        if dx * dx + dy * dy + dz * dz <= radius * radius:
            out_handles[unsafe_offset=count] = body_handle_make(UInt32(idx), gen[unsafe_offset=idx])
            count += 1
    return count
