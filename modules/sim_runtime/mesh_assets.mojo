"""Loads the .glb files whose objects a scene shows."""

from std.sys import size_of
from abi.host import GlbImport, HostRenderTable
from ecs import World
from ecs.archetype import make_entity_id
from ecs.planar_meta import schema_hash_of
from ecs.slab import COL_PACKED_META, pack_render_meta, slab_col_u32, slab_has_col, slab_header, unpack_material_id
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_get_typed, ecs_set_typed
from ecs.world_storage import ecs_find_component_by_hash
from input import fnv1a_64_mix_u32
from scene.scene_refs import MESH_ASSET_PATH_BYTES, MeshAssetRef, ecs_get_authored_mesh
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

    def add_to(self, mut note: LogText):
        """Adds the lack of memory to what the host logs, once."""
        if self.lacks_memory and not note.view().endswith(MESHES_OUT_OF_MEMORY):
            if note.view(): note.append("; ")
            note.append(MESHES_OUT_OF_MEMORY)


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


def glb_object_keys(file: GlbImport, alloc_fn: AllocPagesFn) -> Optional[Span[UInt64, MutUntrackedOrigin]]:
    """A key per object of a file that survives a new order of its nodes, in pages that the caller frees.

    It is the FNV-1a 64 of the node name and of how many objects before it have that name, as a little-endian `uint32`.
    An object without a name gets 0. None if there are no objects or no memory.
    """
    var objects = file.instances()
    var pages = alloc_fn(UInt64(len(objects) * 8), 64) if len(objects) != 0 else None
    if not pages:
        return None
    var keys = Span(unsafe_ptr=pages.value().unsafe_bitcast[UInt64](), length=len(objects))
    for i in range(len(objects)):
        var name = file.name_of(objects[i])
        keys[i] = vfs_fnv1a_64_span(name) if len(name) != 0 else 0
    for i in reversed(range(len(objects))):  # Those before it still hold the hash of their name alone.
        if keys[i] == 0:
            continue
        var same = UInt32(0)
        for k in range(i):
            same += UInt32(keys[k] == keys[i])
        keys[i] = max(fnv1a_64_mix_u32(keys[i], same), 1)
    return keys


def _object_place(asset: MeshAssetRef, keys: Span[UInt64, _]) -> Int:
    """The index of an object in its file, or -1 if the file no longer has it."""
    var place = Int(asset.object)
    if place < len(keys) and (asset.node == 0 or keys[place] == asset.node):
        return place
    for i in range(len(keys) if asset.node != 0 else 0):
        if keys[i] == asset.node:
            return i
    return -1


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
        var pages = glb_object_keys(file, alloc_fn)
        var keys = pages.or_else(Span[UInt64, MutUntrackedOrigin]())
        var starved = len(files) == 0 or (not pages and len(file.instances()) != 0)
        lacks_memory = lacks_memory or starved
        for idx in range(first, limit):
            var other = _shown_asset(world, idx, cid)
            if not other or not _same_file(other.value(), asset):
                continue
            var one = other.value()
            var mesh = UInt32(0)
            var material = UInt32(1)
            var place = _object_place(one, keys)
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
            free_fn(keys.unsafe_ptr().unsafe_bitcast[NoneType](), UInt64(len(keys) * 8))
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
