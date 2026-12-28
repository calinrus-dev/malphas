"""Contacts carried from one step to the next: lookup by body pair, impulse transfer, sleep."""

from math.vec import Vec3f
from .contact import PATCH_TOUCHING, ContactPatch, PatchPtr, tangent_basis
from .mesh_contact import PARALLEL_COSINE
from .types import BODY_FLAG_SLEEPING, SHAPE_MESH
from .world import PhysicsWorld, load_vec3

comptime TABLE_EMPTY: UInt32 = 0xFFFFFFFF
# A contact whose normal turned further than this (26 degrees) is another contact.
comptime CARRY_COS: Float32 = 0.9
# Two moving bodies that rest face to face keep the offset between their centers, or the load of a tall stack would
# bend its contacts further as they give way. They keep it up to this change in m and in inner radii of the smaller
# one, and up to this speed in m/s: bodies that slide past each other would lose angular momentum.
comptime HOLD_DISTANCE: Float32 = 0.01
comptime HOLD_SHARE: Float32 = 0.2
comptime HOLD_SPEED: Float32 = 0.05


@always_inline
def patches_at(world: PhysicsWorld, off: Int) -> PatchPtr:
    return PatchPtr(unsafe_from_address=world.storage_ptr + off)


@always_inline
def _pair_slot(a: UInt32, b: UInt32, mask: Int) -> Int:
    var key = (UInt64(a) << 32) | UInt64(b)
    return Int((key * UInt64(0x9E3779B97F4A7C15)) >> 40) & mask


def index_cache(world: PhysicsWorld) -> Int:
    """Fills the pair table with the patches of the last step and returns its index mask."""
    var count = world.arrays.patch_count
    var size = 64
    while size < count * 2:
        size <<= 1
    var mask = min(size - 1, world.arrays.table_mask)
    var table = world.u32_col(world.arrays.table)
    for i in range(mask + 1):
        table[unsafe_offset=i] = TABLE_EMPTY
    var cache = patches_at(world, world.arrays.cache_a)
    for i in range(count):
        var at = _pair_slot(cache[unsafe_offset=i].body_a, cache[unsafe_offset=i].body_b, mask)
        while table[unsafe_offset=at] != TABLE_EMPTY:
            at = (at + 1) & mask
        table[unsafe_offset=at] = UInt32(i)
    return mask


@always_inline
def carry_impulses(world: PhysicsWorld, mask: Int, mut patch: ContactPatch, scale: Float32, several: Bool):
    """Starts a patch from the impulses its pair ended the last step with, times `scale`.

    A pair with a mesh can have had several patches, and the one with the closest normal counts. If it has
    `several` now, one with another normal is new, or the old load would count twice. Points match by feature
    id. Points whose feature changed share what the lost ones carried, so a face contact that swaps corners
    keeps its total load. A contact of three or four points also keeps `apart` (see HOLD_DISTANCE).
    """
    var table = world.u32_col(world.arrays.table)
    var cache = patches_at(world, world.arrays.cache_a)
    var one_patch = world.u32_col(world.off_shape)[unsafe_offset=Int(patch.body_b)] != SHAPE_MESH
    var at = _pair_slot(patch.body_a, patch.body_b, mask)
    var best = -1
    var alike = PARALLEL_COSINE if several else CARRY_COS
    while True:
        var i = table[unsafe_offset=at]
        if i == TABLE_EMPTY:
            break
        ref known = cache[unsafe_offset=Int(i)]
        if (
            known.body_a == patch.body_a and known.body_b == patch.body_b
            and known.gen_a == patch.gen_a and known.gen_b == patch.gen_b
        ):
            patch.flags |= known.flags & PATCH_TOUCHING
            if known.normal.dot(patch.normal) >= alike:
                alike = known.normal.dot(patch.normal)
                best = Int(i)
            if one_patch:
                break
        at = (at + 1) & mask
    if best < 0:
        return
    var old = cache[unsafe_offset=best]
    var a = Int(patch.body_a)
    var b = Int(patch.body_b)
    if old.count > 2 and patch.count > 2 and world.f32_col(world.off_inv_mass)[unsafe_offset=b] > Float32(0.0):
        var inner = world.f32_col(world.off_inner)
        var most = min(HOLD_DISTANCE, HOLD_SHARE * min(inner[unsafe_offset=a], inner[unsafe_offset=b]))
        var v = load_vec3(world, world.off_vx, world.off_vy, world.off_vz, b) - load_vec3(
            world, world.off_vx, world.off_vy, world.off_vz, a
        )
        if (patch.apart - old.apart).length_sq() <= most * most and v.length_sq() <= HOLD_SPEED * HOLD_SPEED:
            patch.apart = old.apart
    var from_t, from_u = tangent_basis(old.normal)
    var to_t, to_u = tangent_basis(patch.normal)
    var lost_n = Float32(0.0)
    var lost = Vec3f(0.0, 0.0, 0.0)
    var fresh = patch.count
    var matched = UInt32(0)
    for k in range(Int(old.count)):
        var drag = from_t * old.jt[k] + from_u * old.ju[k]
        var j = 0
        while j < Int(patch.count) and (patch.id[j] != old.id[k] or (matched >> UInt32(j)) & 1 != 0):
            j += 1
        if j == Int(patch.count):
            lost_n += old.jn[k]
            lost = lost + drag
            continue
        matched |= UInt32(1) << UInt32(j)
        fresh -= 1
        patch.jn[j] = old.jn[k] * scale
        patch.jt[j] = drag.dot(to_t) * scale
        patch.ju[j] = drag.dot(to_u) * scale
    if fresh == 0 or lost_n == Float32(0.0):
        return
    var share = scale / Float32(fresh)
    for j in range(Int(patch.count)):
        if (matched >> UInt32(j)) & 1 == 0:
            patch.jn[j] = lost_n * share
            patch.jt[j] = lost.dot(to_t) * share
            patch.ju[j] = lost.dot(to_u) * share


def was_pressed(world: PhysicsWorld, mask: Int, a: Int, b: Int) -> Bool:
    """Whether a pair without a mesh ended the last step with an impulse along the normal."""
    var table = world.u32_col(world.arrays.table)
    var cache = patches_at(world, world.arrays.cache_a)
    var at = _pair_slot(UInt32(a), UInt32(b), mask)
    while table[unsafe_offset=at] != TABLE_EMPTY:
        ref known = cache[unsafe_offset=Int(table[unsafe_offset=at])]
        if known.body_a == UInt32(a) and known.body_b == UInt32(b):
            return known.jn.reduce_max() > Float32(0.0)
        at = (at + 1) & mask
    return False


def thaw_patches(mut world: PhysicsWorld):
    """Returns the patches of woken islands to the cache of the last step."""
    var flags = world.u32_col(world.off_flags)
    var cache = patches_at(world, world.arrays.cache_a)
    var frozen = patches_at(world, world.arrays.frozen)
    var kept = 0
    for i in range(world.arrays.frozen_count):
        var p = frozen[unsafe_offset=i]
        if (flags[unsafe_offset=Int(p.body_a)] & BODY_FLAG_SLEEPING) != 0:
            frozen[unsafe_offset=kept] = p
            kept += 1
        elif world.arrays.patch_count < world.arrays.patch_cap:
            cache[unsafe_offset=world.arrays.patch_count] = p
            world.arrays.patch_count += 1
    world.arrays.frozen_count = kept
    world.arrays.thaw = False


def freeze_patches(mut world: PhysicsWorld):
    """Sets the patches of sleeping islands aside, for the step in which they wake."""
    var flags = world.u32_col(world.off_flags)
    var cache = patches_at(world, world.arrays.cache_a)
    var frozen = patches_at(world, world.arrays.frozen)
    var kept = 0
    for i in range(world.arrays.patch_count):
        var p = cache[unsafe_offset=i]
        if (flags[unsafe_offset=Int(p.body_a)] & BODY_FLAG_SLEEPING) == 0:
            cache[unsafe_offset=kept] = p
            kept += 1
        elif world.arrays.frozen_count < world.arrays.patch_cap:
            frozen[unsafe_offset=world.arrays.frozen_count] = p
            world.arrays.frozen_count += 1
    world.arrays.patch_count = kept
