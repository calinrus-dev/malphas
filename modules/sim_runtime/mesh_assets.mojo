"""Loads the .glb files whose objects a scene shows."""

from std.memory import OpaquePointer
from std.sys import size_of
from abi.host import GlbImport, GlbInstance, HostRenderTable
from ecs import Entity, World
from ecs.archetype import DEFAULT_MAX_ENTITIES, make_entity_id
from ecs.planar_meta import schema_hash_of
from ecs.slab import COL_PACKED_META, pack_render_meta, slab_col_u32, slab_has_col, slab_header, unpack_material_id
from ecs.slab import COL_SCALE_X, unpack_mesh_asset_id
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_get_typed, ecs_propagate_waves, ecs_set_typed
from ecs.world_rotation import _own_turn, _vec3_at
from ecs.world_storage import ecs_find_component_by_hash
from input import fnv1a_64_mix_u32
from math.vec import Vec3f
from scene.scene_refs import MESH_ASSET_PATH_BYTES, MeshAssetRef, ecs_get_authored_mesh
from sim_runtime.level_colliders import sim_drop_mesh_geometries
from sim_runtime.project_api import _mark, set_scale, translate
from sim_runtime.scene_ids import LogText
from vfs.archive import vfs_fnv1a_64_span

comptime HOST_PATH_BYTES: Int = 304  # The folder of a project, at most 240 bytes, a slash, a path in it and a zero
comptime MESH_ASSET_PATH_MAX: Int = HOST_PATH_BYTES - 240 - 2
comptime RENDER_FLAGS: UInt32 = 0xF0000000  # Of COL_PACKED_META
comptime MESHES_OUT_OF_MEMORY: StaticString = "Out of memory for .glb files, whose objects show as cubes"


@fieldwise_init
struct MeshAssetLoad(Copyable, Movable):
    """What `sim_load_mesh_assets` did. An object without its mesh shows a cube of its size."""
    var shown: Int  # Objects of .glb files, with their mesh or not
    var lost: Optional[MeshAssetRef]  # The first one whose file or node in it is missing
    var lacks_memory: Bool  # Some objects have no mesh because `alloc_fn` failed. `lost` leaves them out.


def mesh_asset_path_valid(path: Span[UInt8, _]) -> Bool:
    """Whether a relative path leads to a .glb below the folder it starts from, on every host. It comes from a file."""
    comptime assert MESH_ASSET_PATH_MAX < MESH_ASSET_PATH_BYTES
    var n = len(path)
    if n < 5 or n > MESH_ASSET_PATH_MAX or path[n - 4] != 46:
        return False
    if path[n - 3] | 32 != 103 or path[n - 2] | 32 != 108 or path[n - 1] | 32 != 98:  # g, l, b
        return False
    var start = 0
    for i in range(n):
        var c = path[i]
        if c < 32 or c == 127:
            return False
        for reserved in StaticString('\\:*?"<>|').as_bytes():
            if c == reserved:
                return False
        if c == 47:
            # Windows ignores dots and spaces at the end of a name, so `.. ` leaves the folder as well.
            if i == start or path[i - 1] == 46 or path[i - 1] == 32:
                return False
            start = i + 1
    return n - start > 4


def _beside(scene: Pointer[UInt8, ImmAnyOrigin], file: Span[UInt8, _]) -> Array[UInt8, HOST_PATH_BYTES]:
    """C string path of a file in the folder of a scene, whose path is a C string too."""
    var path = Array[UInt8, HOST_PATH_BYTES](fill=0)
    var folder = 0
    for i in range(HOST_PATH_BYTES - len(file) - 1):
        path[i] = scene[unsafe_offset=i]
        if path[i] == 0:
            break
        if path[i] == 47 or path[i] == 92:
            folder = i + 1
    for i in range(folder, HOST_PATH_BYTES):
        path[i] = file[i - folder] if i - folder < len(file) else 0
    return path^


def _packed_slots(world: World, idx: Int) -> Optional[Pointer[UInt32, MutUntrackedOrigin]]:
    var rec = world.raw().entities()[unsafe_offset=idx]
    if rec.slab_ptr == 0 or not slab_has_col(slab_header(rec.slab_ptr)[], COL_PACKED_META):
        return None
    return slab_col_u32(rec.slab_ptr, COL_PACKED_META).unsafe_offset(Int(rec.row_in_slab))


def _shown_asset(world: World, idx: Int, cid: Int) -> Optional[MeshAssetRef]:
    """The object of a file that an entity slot shows. A mesh that the user chose instead has an AuthoredMeshRef."""
    var asset = MeshAssetRef.empty()
    var eid = make_entity_id(UInt32(idx), world.raw().generation_of(idx))
    if not ecs_get_typed[MeshAssetRef](world.raw(), eid, cid, asset) or asset.path[0] == 0:
        return None
    return asset if ecs_get_authored_mesh(world, eid) == 0 and _packed_slots(world, idx) else None


def _same_file(a: MeshAssetRef, b: MeshAssetRef) -> Bool:
    for i in range(MESH_ASSET_PATH_BYTES):
        if a.path[i] != b.path[i]:
            return False
    return True


def _shown_before(world: World, idx: Int, asset: MeshAssetRef, cid: Int) -> Bool:
    """Whether an earlier entity slot shows the same file. The objects of an import follow each other."""
    for i in reversed(range(1, idx)):
        var other = _shown_asset(world, i, cid)
        if other and _same_file(other.value(), asset):
            return True
    return False


def glb_object_keys(file: GlbImport, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Optional[Span[UInt64, MutUntrackedOrigin]]:
    """A key per object of a file that survives a new order of its nodes, in pages that the caller frees.

    It is the FNV-1a 64 of the node name and of how many objects before it have that name, as a little-endian `uint32`.
    An object without a name gets 0. None if there are no objects or no memory.
    """
    var count = len(file.instances())
    var pages = alloc_fn(UInt64(count * 8), 64) if count != 0 else None
    if not pages:
        return None
    var table_bytes = UInt64(_key_slots(count) * 16)
    var table = alloc_fn(table_bytes, 64)
    if not table:
        free_fn(pages.value(), UInt64(count * 8))
        return None
    var keys = Span(unsafe_ptr=pages.value().unsafe_bitcast[UInt64](), length=count)
    _fill_object_keys(file, keys, table.value().unsafe_bitcast[UInt64]())
    free_fn(table.value(), table_bytes)
    return keys


def _key_slots(objects: Int) -> Int:
    """Slots of 16 bytes in the table of `_fill_object_keys`, a power of two."""
    var slots = 2
    while slots < 2 * objects: slots *= 2
    return slots


def _fill_object_keys(file: GlbImport, keys: Span[UInt64, MutUntrackedOrigin], table: Pointer[UInt64, MutUntrackedOrigin]):
    """Writes what `glb_object_keys` returns. `table` has room for the `_key_slots` of the objects."""
    var objects = file.instances()
    # The hash of each name and how many objects have had it, by open addressing. No name hashes to 0.
    var seen = Span(unsafe_ptr=table, length=2 * _key_slots(len(objects)))
    seen.fill(0)
    for i in range(len(objects)):
        var name = file.name_of(objects[i])
        keys[i] = vfs_fnv1a_64_span(name) if len(name) != 0 else 0
        if keys[i] == 0:
            continue
        var at = _key_slot(seen, keys[i])
        seen[2 * at] = keys[i]
        keys[i] = max(fnv1a_64_mix_u32(keys[i], UInt32(seen[2 * at + 1])), 1)
        seen[2 * at + 1] += 1


def _key_slot(table: Span[UInt64, _], key: UInt64) -> Int:
    """The slot of a key in a table of `_key_slots`, or the free one where it goes. At least half of them are free."""
    var last = len(table) // 2 - 1
    var at = Int(key) & last
    while table[2 * at] != 0 and table[2 * at] != key:
        at = (at + 1) & last
    return at


def _index_places(keys: Span[UInt64, _], table: Pointer[UInt64, MutUntrackedOrigin]) -> Span[UInt64, MutUntrackedOrigin]:
    """Writes the first place of each key over the table of `_fill_object_keys`, which has the same size."""
    var places = Span(unsafe_ptr=table, length=2 * _key_slots(len(keys)))
    places.fill(0)
    for i in range(len(keys)):
        if keys[i] == 0: continue
        var at = _key_slot(places, keys[i])
        if places[2 * at] == 0:
            places[2 * at] = keys[i]
            places[2 * at + 1] = UInt64(i)
    return places


def _object_place(asset: MeshAssetRef, keys: Span[UInt64, _], places: Span[UInt64, _]) -> Int:
    """The index of an object in its file, or -1 if the file no longer has it. `places` comes from `_index_places`."""
    var place = Int(asset.object)
    if place < len(keys) and (asset.node == 0 or keys[place] == asset.node):
        return place
    if len(keys) == 0 or asset.node == 0:
        return -1
    var at = _key_slot(places, asset.node)
    return Int(places[2 * at + 1]) if places[2 * at] != 0 else -1


@fieldwise_init
struct _FileSlots(TrivialRegisterPassable):
    """Where the host put a file, whose objects keep their address until the renderer is destroyed. Zeros if it did not."""
    var objects: UInt64
    var first_mesh: UInt32
    var first_material: UInt32


def _take_files(
    world: World, host: HostRenderTable, scene: Pointer[UInt8, ImmAnyOrigin], cid: Int,
    files: Span[_FileSlots, MutUntrackedOrigin], attempt: Int,
):
    """Hands each file to the host, and keeps its slots at the first entity slot that shows it.

    Attempt 0 stages the files for one rebuild of the pools. Attempt 1 loads them one by one, and each rebuild can move
    those before it. Attempt 2 asks again for those that loaded, which need no rebuild unless a file changed on disk.
    `_live_file` checks the slots again before an object gets them.
    """
    for first in range(1, len(files)):
        if attempt == 2 and files[first].objects == 0:
            continue
        files[first] = _FileSlots(0, 0, 0)
        var found = _shown_asset(world, first, cid)
        if not found or _shown_before(world, first, found.value(), cid):
            continue
        var asset = found.value()
        if not mesh_asset_path_valid(asset.file()):
            continue
        var path = _beside(scene, asset.file())
        var c_path = path.unsafe_ptr().as_imm()
        var taken = host.stage_glb(c_path) if attempt == 0 else host.load_glb(c_path)
        _ = path[0]
        if taken[0] == 0:
            files[first] = _FileSlots(taken[1].instances_ptr, taken[1].first_mesh_id, taken[1].first_material_id)


def _live_file(host: HostRenderTable, slots: _FileSlots) -> Optional[GlbImport]:
    """The file if the live pools have it in these slots. The first call rebuilds them with the staged files.

    A rebuild can succeed and still leave out a new file, or move the files because the pack has another size. A
    recorded slot can then belong to another file.
    """
    if slots.objects == 0:
        return None
    var found = host.glb_of(slots.first_mesh)
    if not found or found.value().instances_ptr != slots.objects:
        return None
    if found.value().first_mesh_id != slots.first_mesh or found.value().first_material_id != slots.first_material:
        return None
    return found


def _files_live(host: HostRenderTable, files: Span[_FileSlots, _]) -> Bool:
    for slots in files:
        if slots.objects != 0 and not _live_file(host, slots):
            return False
    return True


def _bind_mesh_assets(
    mut world: World, host: HostRenderTable, cid: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    files: Span[_FileSlots, _],
) -> MeshAssetLoad:
    """The results of `sim_load_mesh_assets`. `files` is empty if there was no memory for it."""
    var shown = 0
    var lost = Optional[MeshAssetRef](None)
    var lacks_memory = False
    var limit = Int(world.raw().next_entity_index)
    for first in range(1, limit):
        var found = _shown_asset(world, first, cid)
        if not found or _shown_before(world, first, found.value(), cid):
            continue
        var asset = found.value()
        var file = (_live_file(host, files[first]) if len(files) != 0 else None).or_else(GlbImport.empty())
        var pages = glb_object_keys(file, alloc_fn, free_fn)
        var table_bytes = UInt64(_key_slots(len(file.instances())) * 16)
        var table = alloc_fn(table_bytes, 64) if pages else None
        var keys = Span[UInt64, MutUntrackedOrigin]()
        var places = Span[UInt64, MutUntrackedOrigin]()
        if table:
            keys = pages.value()
            places = _index_places(keys, table.value().unsafe_bitcast[UInt64]())
        var starved = len(files) == 0 or (not table and len(file.instances()) != 0)
        lacks_memory = lacks_memory or starved
        for idx in range(first, limit):
            var other = _shown_asset(world, idx, cid)
            if not other or not _same_file(other.value(), asset):
                continue
            var one = other.value()
            var mesh = UInt32(0)
            var material = UInt32(1)
            var place = _object_place(one, keys, places)
            if place >= 0:
                var object = file.instances()[place]
                one.object = UInt32(place)
                one.node = keys[place]
                mesh = file.first_mesh_id + object.mesh
                material = file.first_material_id + object.material
            elif not starved and not lost:
                lost = one
            var packed = _packed_slots(world, idx).value()
            var chosen = unpack_material_id(packed[])
            packed[] = (packed[] & RENDER_FLAGS) | pack_render_meta(material if chosen == one.material else chosen, mesh)
            # No material has slot 0. It keeps a choice of slot 1 apart from the default of a missing object.
            one.material = material if place >= 0 or chosen == one.material else 0
            var eid = make_entity_id(UInt32(idx), world.raw().generation_of(idx))
            _ = ecs_set_typed(world.raw_mut(), alloc_fn, free_fn, eid, cid, one)
            shown += 1
        if pages:
            free_fn(pages.value().unsafe_ptr().unsafe_bitcast[NoneType](), UInt64(len(file.instances()) * 8))
        if table:
            free_fn(table.value(), table_bytes)
    return MeshAssetLoad(shown, lost, lacks_memory)


def sim_load_mesh_assets(
    mut world: World, host: Optional[HostRenderTable], scene: Pointer[UInt8, ImmAnyOrigin],
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> MeshAssetLoad:
    """Gives the objects of a world just read from the file `scene` the meshes and materials of their .glb files.

    An object whose file or node in it is missing finds its mesh again once the file has it.
    """
    var cid = ecs_find_component_by_hash(world.raw(), schema_hash_of[MeshAssetRef]())
    guard host and cid >= 0 else:
        return MeshAssetLoad(0, None, False)
    var limit = Int(world.raw().next_entity_index)
    var bytes = UInt64(limit * size_of[_FileSlots]())
    var pages = alloc_fn(bytes, 64)
    var files = Span[_FileSlots, MutUntrackedOrigin]()
    if pages:
        files = Span(unsafe_ptr=pages.value().unsafe_bitcast[_FileSlots](), length=limit)
        for attempt in range(3):
            _take_files(world, host.value(), scene, cid, files, attempt)
            if _files_live(host.value(), files[1:]):
                break
    # The slots that the user chose are told apart by the saved ones, so the world is written only once.
    var bound = _bind_mesh_assets(world, host.value(), cid, alloc_fn, free_fn, files)
    if pages:
        free_fn(pages.value(), bytes)
    return bound^


def _follow_place(mut world: World, eid: UInt64, was: GlbInstance, now: GlbInstance) -> Bool:
    """Gives an entity the new size and center of its node, on top of what the user did to it. The host fits each mesh in
    a unit cube, so both are in the entity. Returns whether they changed."""
    var step = Vec3f(now.position[0] - was.position[0], now.position[1] - was.position[1], now.position[2] - was.position[2])
    if now.size == was.size and step.dot(step) == 0.0: return False
    var unit = _vec3_at(world.raw(), eid, COL_SCALE_X, 1.0) / was.size  # The scale of the entity for a meter of the file
    step = _own_turn(world.raw(), eid).rotate_vec3(Vec3f(step.x * unit.x, step.y * unit.y, step.z * unit.z))
    translate(world, Entity.from_raw(eid), step)
    set_scale(world, Entity.from_raw(eid), unit * now.size)
    return True


def _material_end(file: GlbImport) -> UInt32:
    """The slot after the materials of a file. Each of them has an object."""
    var end = file.first_material_id
    for item in file.instances():
        end = max(end, file.first_material_id + item.material + 1)
    return end


def _find_version(world: World, host: HostRenderTable, asset: MeshAssetRef, mut old: GlbImport, mut shared: Bool):
    """Finds the import that the objects of a file show, and whether an entity of another file, or of none, shows it too."""
    var cid = ecs_find_component_by_hash(world.raw(), schema_hash_of[MeshAssetRef]())
    for idx in range(1, Int(world.raw().next_entity_index)):
        if not world.raw().entities()[unsafe_offset=idx].is_alive() or not _packed_slots(world, idx): continue
        var mesh = unpack_mesh_asset_id(_packed_slots(world, idx).value()[])
        var shown = _shown_asset(world, idx, cid)
        var ours = Bool(shown) and _same_file(shown.value(), asset)
        if ours and old.mesh_count == 0: old = host.glb_of(mesh).or_else(old)
        shared = shared or (not ours and mesh - old.first_mesh_id < old.mesh_count)


def sim_load_mesh_swap(
    mut world: World, authored: World, host: HostRenderTable, path: Pointer[UInt8, ImmAnyOrigin], asset: MeshAssetRef,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn, mut problem: LogText,
) -> Optional[MeshSwap]:
    """Puts the new version of a file at a C string path in the pool. Without a result the pool is as it was, and
    `problem` is empty if the file has the bytes of the last version. `authored` is the scene behind Play, or empty.

    If every object of the file shows a cube, no mesh leads to the last version. The new one then joins the pool as
    another file, and `apply` gives the objects their nodes in it."""
    var old = GlbImport.empty(); var shared = False
    for _ in range(2):  # What comes before the first object of the file can share it as well.
        _find_version(world, host, asset, old, shared); _find_version(authored, host, asset, old, shared)
    var replaces = old.mesh_count != 0 and not shared
    # A staged file cannot be taken back, and only then is its number of objects known. So this reserves the keys of the
    # largest file that the host takes, which has an object for each entity.
    comptime TABLE_WORDS = 2 * _key_slots(DEFAULT_MAX_ENTITIES)
    comptime KEY_BYTES = (TABLE_WORDS + DEFAULT_MAX_ENTITIES) * 8
    var bytes = UInt64(KEY_BYTES + Int(old.instance_count) * size_of[GlbInstance]())
    var pages = alloc_fn(bytes, 64)
    if not pages: problem = LogText("Out of memory"); return None
    var table = pages.value().unsafe_bitcast[UInt64]()
    var copy = table.unsafe_offset(KEY_BYTES // 8).unsafe_bitcast[GlbInstance]()
    for i in range(Int(old.instance_count)): copy[unsafe_offset=i] = old.instances()[i]

    var staged = host.replace_glb(path, old.first_mesh_id if replaces else 1)
    if staged[0] == 0 and staged[1].instances_ptr != old.instances_ptr:
        sim_drop_mesh_geometries(world, old)  # The rebuild frees the triangles that they came from.
        var found = host.glb_of(staged[1].first_mesh_id)
        if found and found.value().instances_ptr == staged[1].instances_ptr:
            # A file with the bytes of another import takes that one, and an older host adds the new version at the end.
            replaces = replaces and found.value().first_mesh_id == old.first_mesh_id
            old.instances_ptr = UInt64(Int(copy))
            var keys = Span(unsafe_ptr=table.unsafe_offset(TABLE_WORDS), length=len(found.value().instances()))
            _fill_object_keys(found.value(), keys, table)
            var places = _index_places(keys, table)
            return MeshSwap(asset, old, found.value(), keys, places, pages.value(), bytes, replaces, False, False)
        problem = LogText("The mesh pool could not be rebuilt")
    elif staged[0] != 0:
        var length = 0
        while length < len(staged[1].message) - 1 and staged[1].message[length] != 0: length += 1
        var text = Span(unsafe_ptr=Pointer(to=staged[1].message).unsafe_bitcast[UInt8](), length=length)
        problem = LogText(StringSpan(unsafe_from_utf8=text))
    free_fn(pages.value(), bytes); return None


@fieldwise_init
struct MeshSwap(Copyable, Movable):
    """The new version of a .glb and the last one. Every world and snapshot that is kept has to go through `apply`."""

    var asset: MeshAssetRef  # Only its path counts
    var old: GlbImport  # The host may have freed it, so its objects are a copy
    var file: GlbImport
    var keys: Span[UInt64, MutUntrackedOrigin]  # Of the objects of `file`
    var places: Span[UInt64, MutUntrackedOrigin]  # Of `keys`, from `_index_places`
    var pages: OpaquePointer[MutUntrackedOrigin]  # Of `keys`, `places` and the objects of `old`
    var page_bytes: UInt64
    var replaced: Bool  # The new version has the slots of the last one, and later files moved
    var lost: Bool  # The node of an object is missing, so that it shows a cube
    var changed: Bool  # So did the size or the place of an object

    def apply(mut self, mut world: World, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
        """Takes a world to the slots of the live pool, and its objects of the file to their nodes in the new version."""
        var cid = ecs_find_component_by_hash(world.raw(), schema_hash_of[MeshAssetRef]())
        var objects = self.old.instances()
        var mesh_end = self.old.first_mesh_id + self.old.mesh_count
        var material_end = _material_end(self.old)
        # A file that got smaller moves the later ones down, which wraps around.
        var mesh_step = self.file.first_mesh_id + self.file.mesh_count - mesh_end if self.replaced else 0
        var material_step = _material_end(self.file) - material_end if self.replaced else 0
        for idx in range(1, Int(world.raw().next_entity_index)):
            var slots = _packed_slots(world, idx) if world.raw().entities()[unsafe_offset=idx].is_alive() else None
            if not slots: continue
            var meta = slots.value()[]
            var mesh = unpack_mesh_asset_id(meta); var chosen = unpack_material_id(meta)
            var moved = mesh + mesh_step if mesh >= mesh_end else mesh
            var material = chosen + material_step if chosen >= material_end else chosen
            var eid = make_entity_id(UInt32(idx), world.raw().generation_of(idx))
            var asset = MeshAssetRef.empty()
            var from_file = ecs_get_typed[MeshAssetRef](world.raw(), eid, cid, asset)
            var inside = mesh - self.old.first_mesh_id < self.old.mesh_count
            var follows = (self.replaced and inside) or (_same_file(asset, self.asset) and (inside or mesh == 0))
            if from_file and follows and ecs_get_authored_mesh(world, eid) == 0:
                var place = _object_place(asset, self.keys, self.places)
                self.lost = self.lost or place < 0
                var own = chosen == asset.material
                asset.material = 1 if own else 0; moved = 0  # As when a scene loads without the object
                if place >= 0:
                    var now = self.file.instances()[place]
                    var before = Int(asset.object)
                    if inside and before < len(objects) and self.old.first_mesh_id + objects[before].mesh == mesh:
                        self.changed = _follow_place(world, eid, objects[before], now) or self.changed
                    asset.object = UInt32(place); asset.node = self.keys[place]
                    asset.material = self.file.first_material_id + now.material
                    moved = self.file.first_mesh_id + now.mesh
                if own: material = asset.material
            elif moved == mesh and material == chosen: continue
            elif asset.material >= material_end: asset.material += material_step
            _packed_slots(world, idx).value()[] = (meta & RENDER_FLAGS) | pack_render_meta(material, moved)
            if from_file: _ = ecs_set_typed(world.raw_mut(), alloc_fn, free_fn, eid, cid, asset)
            _mark(world, world.raw().entities()[unsafe_offset=idx])
        _ = ecs_propagate_waves(world.raw_mut(), True)

    def release(self, free_fn: FreePagesFn):
        free_fn(self.pages, self.page_bytes)
