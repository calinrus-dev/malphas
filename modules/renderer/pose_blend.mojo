"""What a frame shows between two ticks: the packets of each entity before and after the last one."""

from std.sys import size_of
from ecs.archetype import DEFAULT_MAX_ENTITIES, INVALID_ENTITY, entity_index
from ecs.slab import COL_GPU_SLOT, slab_col_u32, slab_has_col, slab_header
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_core import EcsWorld, ecs_is_alive
from math.vec import Vec3f, lerp_f32
from math.xform import Quat

comptime MAX_POSED_MESHES: Int = 64  # MALPHAS_SKIN_MAX_INSTANCES
comptime MAX_BLEND_METERS: Float32 = 4.0  # In one tick. What moves farther was put elsewhere


@fieldwise_init
struct DirtyXformPacket(TrivialRegisterPassable):
    """80-byte sequential write-only staging packet in UploadRing[frame_idx % 2]."""
    var c0x: Float32
    var c0y: Float32
    var c0z: Float32
    var c1x: Float32
    var c1y: Float32
    var c1z: Float32
    var c2x: Float32
    var c2y: Float32
    var c2z: Float32
    var c3x: Float32
    var c3y: Float32
    var c3z: Float32
    var sphere_x: Float32
    var sphere_y: Float32
    var sphere_z: Float32
    var sphere_r: Float32
    var gpu_slot: UInt32
    var mesh_asset_id: UInt32
    var material_id: UInt32
    var entity_id: UInt32


@fieldwise_init
struct PoseEntry(TrivialRegisterPassable):
    """176 bytes, one per entity index."""
    var before: DirtyXformPacket
    var after: DirtyXformPacket
    var entity: UInt64  # Handle with its generation, or 0 without a pose
    var tick: UInt32  # Of `after`
    var listed: UInt32


comptime _BLEND_BYTES: UInt64 = UInt64(DEFAULT_MAX_ENTITIES * (size_of[PoseEntry]() + 4))


def _blend_axis(turn: Quat, a: Vec3f, b: Vec3f, alpha: Float32) -> Vec3f:
    var length = b.length()
    return turn.rotate_vec3(b) * (lerp_f32(a.length(), length, alpha) / length)


def _between(a: DirtyXformPacket, b: DirtyXformPacket, alpha: Float32) -> DirtyXformPacket:
    """`b` with the place, turn and size at `alpha` on the way from `a`. Turning its own axes keeps their shear, and a lerp
    of the axes would shrink what spins. After a jump, or with a flat axis, which has no turn, it is `b` itself."""
    var a0 = Vec3f(a.c0x, a.c0y, a.c0z); var a1 = Vec3f(a.c1x, a.c1y, a.c1z); var a2 = Vec3f(a.c2x, a.c2y, a.c2z)
    var b0 = Vec3f(b.c0x, b.c0y, b.c0z); var b1 = Vec3f(b.c1x, b.c1y, b.c1z); var b2 = Vec3f(b.c2x, b.c2y, b.c2z)
    var start = Vec3f(a.c3x, a.c3y, a.c3z); var end = Vec3f(b.c3x, b.c3y, b.c3z)
    var thin = min(min(a0.length_sq(), a1.length_sq()), a2.length_sq())
    thin = min(min(min(b0.length_sq(), b1.length_sq()), b2.length_sq()), thin)
    if thin == 0.0 or start.distance(end) > MAX_BLEND_METERS:
        return b
    var at = start.lerp(end, alpha); var qb = Quat.from_axes(b0, b1)
    var turn = Quat.from_axes(a0, a1).slerp(qb, alpha).mul(qb.conjugate())
    b0 = _blend_axis(turn, a0, b0, alpha); b1 = _blend_axis(turn, a1, b1, alpha); b2 = _blend_axis(turn, a2, b2, alpha)
    return DirtyXformPacket(
        b0.x, b0.y, b0.z, b1.x, b1.y, b1.z, b2.x, b2.y, b2.z, at.x, at.y, at.z,
        at.x, at.y, at.z, lerp_f32(a.sphere_r, b.sphere_r, alpha), b.gpu_slot, b.mesh_asset_id, b.material_id, b.entity_id,
    )


def _owns_slot(world: EcsWorld, entry: PoseEntry) -> Bool:
    if not ecs_is_alive(world, entry.entity): return False
    var rec = world.entities()[unsafe_offset=Int(entity_index(entry.entity))]
    if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_GPU_SLOT): return False
    return slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=Int(rec.row_in_slab)] == entry.after.gpu_slot


struct PoseBlend(Movable):
    """The last two poses of each entity index, in pages of the host. Index 0, which no entity has, is the game camera."""

    var entries: Optional[Pointer[PoseEntry, MutUntrackedOrigin]]  # Then the indices of the `moving` ones to upload
    var moving: Int
    var tick: UInt32  # 0 after `forget`, until poses are kept again
    var posed: Array[UInt64, MAX_POSED_MESHES]  # Entity that shows mesh `posed_first` + i instead of its own, or INVALID_ENTITY
    var kept: Array[UInt64, MAX_POSED_MESHES]  # `posed` and `posed_first` in the last tick
    var posed_first: UInt32
    var kept_first: UInt32

    def __init__(out self):
        self.entries = None; self.moving = 0; self.tick = 0
        self.posed = Array[UInt64, MAX_POSED_MESHES](fill=INVALID_ENTITY); self.kept = self.posed.copy()
        self.posed_first = 0; self.kept_first = 0

    def reserve(mut self, alloc_fn: AllocPagesFn) -> Bool:
        comptime assert size_of[DirtyXformPacket]() == 80, "DirtyXformPacket must be 80 bytes"
        comptime assert size_of[PoseEntry]() == 176, "PoseEntry must be 176 bytes"
        var pages = alloc_fn(_BLEND_BYTES, 64)
        if not pages: return False
        self.entries = pages.value().unsafe_bitcast[PoseEntry]()
        self.forget()
        return True

    def release(mut self, free_fn: FreePagesFn):
        if self.entries: free_fn(self.entries.value().unsafe_bitcast[NoneType](), _BLEND_BYTES)
        self.entries = None

    def _entry(self, index: Int) -> Pointer[PoseEntry, MutUntrackedOrigin]:
        return self.entries.value().unsafe_offset(index)

    def _list(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self._entry(DEFAULT_MAX_ENTITIES).unsafe_bitcast[UInt32]()

    def forget(mut self):
        for i in range(DEFAULT_MAX_ENTITIES):
            self._entry(i)[].entity = 0; self._entry(i)[].listed = 0
        self.moving = 0; self.tick = 0
        self.posed = Array[UInt64, MAX_POSED_MESHES](fill=INVALID_ENTITY); self.kept = self.posed.copy()

    def keep(mut self, packet: DirtyXformPacket, entity: UInt64):
        """Takes a pose of tick `tick`. A handle that is new at its index starts without an earlier pose."""
        var index = Int(packet.entity_id)
        ref e = self._entry(index)[]
        e.before = e.after if e.entity == entity else packet
        e.after = packet
        e.entity = entity
        e.tick = self.tick
        if e.listed == 0 and index != 0:
            e.listed = 1
            self._list()[unsafe_offset=self.moving] = UInt32(index)
            self.moving += 1

    def pose(mut self, entity: UInt64, mesh: UInt32):
        """Shows the last pose of `entity` with another mesh."""
        ref e = self._entry(Int(entity_index(entity)))[]
        if e.entity == entity: e.after.mesh_asset_id = mesh

    def show[o: MutOrigin, //](mut self, world: EcsWorld, ring: Span[DirtyXformPacket, o], alpha: Float32) -> UInt32:
        """Writes the listed poses at `alpha` and returns how many. Those that rest there leave the list."""
        var sent = 0
        var left = 0
        var list = self._list()
        for i in range(self.moving):
            var index = list[unsafe_offset=i]
            ref e = self._entry(Int(index))[]
            var moved = e.tick == self.tick
            var rests = not moved or alpha >= 1.0
            # Since an older tick, the slot may have gone to another entity.
            if moved or _owns_slot(world, e):
                if sent == len(ring): rests = False
                else:  # Stored once and never read: the ring is write-combined memory.
                    ring[sent] = e.after if rests else _between(e.before, e.after, alpha)
                    sent += 1
            if rests: e.listed = 0
            else:
                list[unsafe_offset=left] = index
                left += 1
        self.moving = left
        return UInt32(sent)

    def camera(self, now: DirtyXformPacket, alpha: Float32) -> DirtyXformPacket:
        """The camera `now` at `alpha` of the last tick, or as it is if something moved it since."""
        ref e = self._entry(0)[]
        var a = Pointer(to=now).unsafe_bitcast[Float32]().unsafe_load[width=16](0)
        var b = Pointer(to=e.after).unsafe_bitcast[Float32]().unsafe_load[width=16](0)
        return _between(e.before, e.after, alpha) if e.tick == self.tick and a.eq(b).reduce_and() else now
