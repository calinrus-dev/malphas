"""Full rotation and scale for the entities that ask for them.

A scene writes `LocalRotation`. `ecs_propagate_waves` derives `WorldBasis` from it, from the scale and from the parent.
An entity without `WorldBasis` keeps one yaw angle and takes only the position of its parent.
"""

from math.vec import TILE_WIDTH, TileF32, Vec3f
from ecs.archetype import Archetype, entity_index
from ecs.planar_meta import PersistedComponent, PlanarSchema, UiReadOnlyTag
from ecs.query import sincos_tile
from ecs.row_site import f32_column
from ecs.slab import (
    COL_SCALE_X, COL_YAW, slab_blob_col_addr, slab_col_entity_ids, slab_col_f32, slab_has_col, slab_header,
)
from ecs.slab_ops import slab_slot_changed_mask
from ecs.world_core import EcsWorld
from ecs.world_storage import ecs_find_component_by_hash


@fieldwise_init
struct LocalRotation(TrivialRegisterPassable, PersistedComponent):
    """Rotation in the parent as a quaternion, of any length. It replaces the yaw of the render component."""
    comptime COMPONENT_NAME: StaticString = "malphas.LocalRotation"
    var x: Float32
    var y: Float32
    var z: Float32
    var w: Float32


@__annotation(UiReadOnlyTag(1))
@fieldwise_init
struct WorldBasis(TrivialRegisterPassable, PersistedComponent):
    """Images of the local X, Y and Z axes in the world, scale included. A child inherits them if it has one too."""
    comptime COMPONENT_NAME: StaticString = "malphas.WorldBasis"
    var xx: Float32
    var xy: Float32
    var xz: Float32
    var yx: Float32
    var yy: Float32
    var yz: Float32
    var zx: Float32
    var zy: Float32
    var zz: Float32


struct KeepScale(TrivialRegisterPassable, PersistedComponent):
    """Tag of an entity that takes the rotation of its parent and not its scale."""
    comptime COMPONENT_NAME: StaticString = "malphas.KeepScale"
    def __init__(out self): pass


@always_inline
def ecs_basis_component(world: EcsWorld) -> Int:
    """Component of `WorldBasis` in this world, or -1."""
    return ecs_find_component_by_hash(world, PlanarSchema[WorldBasis].SCHEMA_HASH)


@fieldwise_init
struct BasisCols(TrivialRegisterPassable):
    """Columns that orient the rows of a slab. An address of 0 is a column that the slab does not have."""
    var basis: UInt64
    var rotation: UInt64
    var scale: UInt64
    var yaw: UInt64
    var stride: Int  # Bytes from one leaf to the next.
    var keeps_scale: Bool

    @staticmethod
    @always_inline
    def none() -> Self:
        return Self(0, 0, 0, 0, 0, False)

    @staticmethod
    def of(arch: Pointer[Archetype, MutUntrackedOrigin], slab: UInt64, basis_cid: Int, rotation_cid: Int) -> Self:
        """The columns of a slab of `arch`, or none if the archetype has no basis."""
        var slot = arch[].find_blob_slot(UInt8(basis_cid)) if basis_cid >= 0 else -1
        if slot < 0:
            return Self.none()
        var hdr = slab_header(slab)[]
        var out = Self.none()
        out.basis = slab_blob_col_addr(slab, hdr, slot, arch[].blob_elem_sizes, arch[].blob_planar_mask)
        out.stride = Int(hdr.col_stride_64) << 6
        slot = arch[].find_blob_slot(UInt8(rotation_cid)) if rotation_cid >= 0 else -1
        if slot >= 0:
            out.rotation = slab_blob_col_addr(slab, hdr, slot, arch[].blob_elem_sizes, arch[].blob_planar_mask)
        if slab_has_col(hdr, COL_SCALE_X):
            out.scale = UInt64(Int(slab_col_f32(slab, COL_SCALE_X)))
            out.yaw = UInt64(Int(slab_col_f32(slab, COL_YAW)))
        return out

    @always_inline
    def leaf(self, base: UInt64, k: Int) -> Pointer[Float32, MutUntrackedOrigin]:
        return f32_column(base, self.stride, k)

    @always_inline
    def tile(self, base: UInt64, k: Int, row: Int) -> TileF32:
        return self.leaf(base, k).unsafe_load[width=TILE_WIDTH](row)

    @always_inline
    def rotation_row(self, row: Int) -> Array[Float32, 9]:
        """The rotation of one row without its scale, or the identity if an axis has no length."""
        var m = self.row(row)
        var x = Vec3f(m[0], m[1], m[2])
        var y = Vec3f(m[3], m[4], m[5])
        var z = x.cross(y)
        if z.dot(z) <= 1e-10 * x.dot(x) * y.dot(y):
            return Self.none().row(0)
        x = x.normalized()
        z = z.normalized()
        y = z.cross(x)
        m[0] = x.x; m[1] = x.y; m[2] = x.z
        m[3] = y.x; m[4] = y.y; m[5] = y.z
        m[6] = z.x; m[7] = z.y; m[8] = z.z
        return m^

    @always_inline
    def row(self, row: Int) -> Array[Float32, 9]:
        """The nine leaves of one row, or the identity if the slab has no basis."""
        var out = Array[Float32, 9](fill=0.0)
        if self.basis == 0:
            out[0] = 1.0; out[4] = 1.0; out[8] = 1.0
            return out^
        comptime for k in range(9):
            out[k] = self.leaf(self.basis, k)[unsafe_offset=row]
        return out^


@always_inline
def orient_rows(cols: BasisCols, up: Array[Float32, 9], row: Int, count: Int = 1):
    """Stores the bases of `count` rows of one tile, in a parent with the basis `up`."""
    var o = row & ~(TILE_WIDTH - 1)
    var m = Array[TileF32, 9](fill=TileF32(0.0))
    if cols.rotation != 0:
        var x = cols.tile(cols.rotation, 0, o)
        var y = cols.tile(cols.rotation, 1, o)
        var z = cols.tile(cols.rotation, 2, o)
        var w = cols.tile(cols.rotation, 3, o)
        # Dividing by the length lets a scene store any quaternion. Zero gives the identity.
        var k = TileF32(2.0) / max(x * x + y * y + z * z + w * w, TileF32(1e-30))
        m[0] = TileF32(1.0) - k * (y * y + z * z); m[1] = k * (x * y + z * w); m[2] = k * (x * z - y * w)
        m[3] = k * (x * y - z * w); m[4] = TileF32(1.0) - k * (x * x + z * z); m[5] = k * (y * z + x * w)
        m[6] = k * (x * z + y * w); m[7] = k * (y * z - x * w); m[8] = TileF32(1.0) - k * (x * x + y * y)
    else:
        var turn = sincos_tile(cols.tile(cols.yaw, 0, o) if cols.yaw != 0 else TileF32(0.0))
        m[0] = turn[1]; m[2] = -turn[0]
        m[4] = TileF32(1.0)
        m[6] = turn[0]; m[8] = turn[1]
    comptime for axis in range(3):
        var x = m[axis * 3]; var y = m[axis * 3 + 1]; var z = m[axis * 3 + 2]
        if cols.scale != 0:
            var size = cols.tile(cols.scale, axis, o)
            x *= size; y *= size; z *= size
        comptime for k in range(3):
            var v = x * TileF32(up[k]) + y * TileF32(up[3 + k]) + z * TileF32(up[6 + k])
            var out = cols.leaf(cols.basis, axis * 3 + k)
            if count == TILE_WIDTH:
                out.unsafe_store(o, v)
            else:
                for r in range(row, row + count):
                    out[unsafe_offset=r] = v[r - o]


@fieldwise_init
struct BasisPass(TrivialRegisterPassable):
    """Components that one propagation reads and writes. `basis` is -1 while no entity has one."""
    var basis: Int
    var rotation: Int
    var keep_scale: Int

    @staticmethod
    def begin(mut world: EcsWorld) -> Self:
        """Finds the components and marks the tiles whose rotation was written since the last pass."""
        var basis = ecs_basis_component(world)
        if basis < 0:
            return Self(-1, -1, -1)
        var rotation = ecs_find_component_by_hash(world, PlanarSchema[LocalRotation].SCHEMA_HASH)
        var since = world.rotation_epoch if world.rotation_epoch < world.change_epoch else 0
        var found = False
        for a in range(Int(world.archetype_count)):
            var arch = world.archetypes().unsafe_offset(a)
            if arch[].entity_count == 0 or not arch[].mask256().has(basis):
                continue
            found = True
            var slot = arch[].find_blob_slot(UInt8(rotation)) if rotation >= 0 else -1
            var cur = arch[].head_slab_ptr
            while cur != 0 and slot >= 0:
                var hdr = slab_header(cur)
                hdr[].dirty_pos.changed_sim_mask |= slab_slot_changed_mask(cur, hdr[], slot, since)
                cur = hdr[].next_slab_ptr
        return Self(basis if found else -1, rotation, ecs_find_component_by_hash(world, PlanarSchema[KeepScale].SCHEMA_HASH))

    @always_inline
    def cols(self, world: EcsWorld, slab: UInt64) -> BasisCols:
        """The columns of any slab of the world, or none if its entities have no basis."""
        if self.basis < 0:
            return BasisCols.none()
        var first = slab_col_entity_ids(slab)[]
        var arch = world.entities()[unsafe_offset=Int(entity_index(first))].archetype_idx
        var arch_p = world.archetypes().unsafe_offset(Int(arch))
        var out = BasisCols.of(arch_p, slab, self.basis, self.rotation)
        out.keeps_scale = self.keep_scale >= 0 and arch_p[].mask256().has(self.keep_scale)
        return out

    def end(self, mut world: EcsWorld):
        """Closes the epoch. A later write in it would carry a stamp that this pass has already seen."""
        if self.basis >= 0:
            world.rotation_epoch = world.change_epoch
            world.change_epoch += 1
