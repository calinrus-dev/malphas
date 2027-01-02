"""Collision and trigger events."""
from std.bit import count_trailing_zeros
from std.memory import pack_bits

from math.vec import TILE_WIDTH, TileF32
from math.xform import AabbTile, aabb_overlap_tile
from .contact import ContactSet
from .joint_bank import PhysicsJointBank
from .narrowphase import collide_bodies
from .types import BODY_FLAG_ALIVE, BODY_FLAG_TRIGGER, SHAPE_PLANE, PhysicsEvent, body_handle_index
from .world import (
    PhysicsWorld, _wake_index, _wake_neighbors, body_bounds_tile, layers_meet, physics_contact_began,
    physics_is_alive,
)

comptime PHYS_EVENT_COLLISION: UInt32 = 1
comptime PHYS_EVENT_TRIGGER: UInt32 = 2


def physics_set_trigger(mut world: PhysicsWorld, handle: UInt64, is_trigger: Bool) -> Bool:
    """Marks or clears BODY_FLAG_TRIGGER on a live body (trigger volumes emit events without solid bounce).

    A change wakes the body and the ones next to it, which gain or lose a support.
    """
    if not physics_is_alive(world, handle):
        return False
    var idx = body_handle_index(handle)
    var fl = world.u32_col(world.off_flags)
    if ((fl[unsafe_offset=idx] & BODY_FLAG_TRIGGER) != 0) != is_trigger:
        fl[unsafe_offset=idx] ^= BODY_FLAG_TRIGGER
        _wake_neighbors(world, idx)
        _wake_index(world, idx)
    return True


def physics_collect_events(world: PhysicsWorld, mut bank: PhysicsJointBank) -> Int:
    """Collects one event per overlapping trigger pair, and then the solid collision manifolds that still fit."""
    bank.event_count = 0
    if world.storage_ptr == 0:
        return 0
    var ent = world.u64_col(world.off_entity)
    var out = bank.events()

    # Triggers never enter the solver. For two triggers only the lower index emits.
    var fl = world.u32_col(world.off_flags)
    var shape = world.u32_col(world.off_shape)
    var px = world.f32_col(world.off_px); var py = world.f32_col(world.off_py); var pz = world.f32_col(world.off_pz)
    var min_x = world.f32_col(world.off_min_x); var max_x = world.f32_col(world.off_max_x)
    var contact = ContactSet.empty()
    for t in range(world.high_water):
        if (fl[unsafe_offset=t] & (BODY_FLAG_ALIVE | BODY_FLAG_TRIGGER)) != (BODY_FLAG_ALIVE | BODY_FLAG_TRIGGER):
            continue
        var plane = shape[unsafe_offset=t] == SHAPE_PLANE
        var box = AabbTile(
            TileF32(min_x[unsafe_offset=t]), TileF32(world.f32_col(world.off_min_y)[unsafe_offset=t]),
            TileF32(world.f32_col(world.off_min_z)[unsafe_offset=t]), TileF32(max_x[unsafe_offset=t]),
            TileF32(world.f32_col(world.off_max_y)[unsafe_offset=t]), TileF32(world.f32_col(world.off_max_z)[unsafe_offset=t]),
        )
        for base in range(0, world.high_water, TILE_WIDTH):
            var kind = shape.unsafe_load[width=TILE_WIDTH](base)
            # Most tiles are apart on x alone
            var level = min_x.unsafe_load[width=TILE_WIDTH](base).le(box.max_x)
            level = level & max_x.unsafe_load[width=TILE_WIDTH](base).ge(box.min_x)
            if not plane and not (level | kind.eq(SHAPE_PLANE)).reduce_or():
                continue
            var near = (fl.unsafe_load[width=TILE_WIDTH](base) & BODY_FLAG_ALIVE).ne(0)
            # Bounds only filter bounded shapes: a plane has none.
            near = near & (kind.ne(SHAPE_PLANE) if plane else (kind.eq(SHAPE_PLANE) | aabb_overlap_tile(box, body_bounds_tile(world, base))))
            var bits = pack_bits(near)
            while bits != 0:
                var o = base + Int(count_trailing_zeros(bits))
                bits &= bits - 1
                if o == t or (o < t and (fl[unsafe_offset=o] & BODY_FLAG_TRIGGER) != 0) or not layers_meet(world, t, o):
                    continue
                if not collide_bodies(world, o if plane else t, t if plane else o, Float32(0.0), contact):
                    continue
                if bank.event_count >= bank.event_cap:
                    return bank.event_count
                out[unsafe_offset=bank.event_count] = PhysicsEvent(
                    PHYS_EVENT_TRIGGER, 0, ent[unsafe_offset=t], ent[unsafe_offset=o],
                    px[unsafe_offset=o], py[unsafe_offset=o], pz[unsafe_offset=o],
                    0.0, 1.0, 0.0, 0.0, 0.0, UInt32(t), UInt32(o),
                )
                bank.event_count += 1

    var met = world.u64_col(world.off_contact_entity)
    var contacts = world.contacts_ptr()
    for i in range(min(Int(world.stats.contact_count), bank.event_cap - bank.event_count)):
        var c = contacts[unsafe_offset=i]
        out[unsafe_offset=bank.event_count] = PhysicsEvent(
            PHYS_EVENT_COLLISION, UInt32(1) if physics_contact_began(world, i) else UInt32(0),
            met[unsafe_offset=Int(c.body_a)], met[unsafe_offset=Int(c.body_b)],
            c.px, c.py, c.pz, c.nx, c.ny, c.nz, c.normal_impulse, c.penetration, c.body_a, c.body_b,
        )
        bank.event_count += 1
    return bank.event_count
