"""Imports a .glb as one group of objects and one history step. An open project keeps the file among its assets."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn, GlbImport, GlbInstance, HostIoTable
from ecs import Entity
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.planar_typed import ecs_set_typed
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD
from ecs.world import ecs_propagate_waves, ecs_spawn_archetype
from scene.scene_components import MaterialCoverage, PbrMaterial, SceneCompIds, rhi_register_scene_components
from scene.scene_refs import MESH_ASSET_PATH_BYTES, MeshAssetRef, ecs_ensure_mesh_asset_cid
from scene.scene_state import scene_root
from sim_runtime import glb_object_keys, mesh_asset_path_valid
from vfs.vfs import VFS_ERR_DUPLICATE
from workbench.command_types import CMD_ERR_HISTORY, CMD_IMPORT_GLB, CommandResult
from workbench.project import ProjectSpec, valid_scene_name
from workbench.state import IMPORT_PATH_BYTES, LOG_ERR, LOG_INFO, LOG_WARN, EditorWorldState, editor_set_expanded, editor_set_status
from workbench.state_fmt import LabelText, text_ptr, text_span
from workbench.undo import record_edit

comptime GROUP_MASK = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
comptime AssetPath = LabelText[MESH_ASSET_PATH_BYTES]


def _read_file(
    io: HostIoTable, path: Pointer[UInt8, ImmAnyOrigin], alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Optional[Span[UInt8, MutUntrackedOrigin]]:
    """A whole file in pages that the caller frees. None if it is empty or cannot be read."""
    var size = io.file_size(path)
    var pages = alloc_fn(size, 64) if size != 0 else None
    if not pages:
        return None
    var data = Span(unsafe_ptr=pages.value().unsafe_bitcast[UInt8](), length=Int(size))
    var length = UInt64(0)
    if io.read_file(path, data, length) != 0 or length != size:
        free_fn(pages.value(), size)
        return None
    return data


def _free_file(data: Span[UInt8, MutUntrackedOrigin], free_fn: FreePagesFn):
    free_fn(data.unsafe_ptr().unsafe_bitcast[NoneType](), UInt64(len(data)))


def _holds(
    io: HostIoTable, path: Pointer[UInt8, ImmAnyOrigin], data: Span[UInt8, _], alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> Bool:
    """Whether a file has the bytes of `data`."""
    var other = _read_file(io, path, alloc_fn, free_fn) if io.file_size(path) == UInt64(len(data)) else None
    if not other:
        return False
    var same = len(other.value()) == len(data)
    for i in range(len(data) if same else 0):
        if other.value()[i] != data[i]:
            same = False
            break
    _free_file(other.value(), free_fn)
    return same


def _file_in_assets(project: ProjectSpec, assets: AssetPath, path: Span[UInt8, _]) -> AssetPath:
    """The path from the project folder of a file that lies in the assets folder, which `assets` names with its slash.
    Empty for any other file."""
    var file = AssetPath()
    var folder = LabelText[304]()
    folder.text(text_span(project.root, Int(project.length)))
    folder.text("/")
    var root = folder.length
    folder.text(assets.span())
    if len(path) <= folder.length or len(path) - root >= MESH_ASSET_PATH_BYTES:
        return file^
    for i in range(len(path)):
        var c = UInt8(47) if path[i] == 92 else path[i]
        if i < folder.length and c != (47 if folder.bytes[i] == 92 else folder.bytes[i]):
            return AssetPath()
        if i >= root:
            file.bytes[i - root] = c
    file.length = len(path) - root
    return file^ if mesh_asset_path_valid(file.span()) else AssetPath()


def _portable_stem(path: Span[UInt8, _]) -> LabelText[23]:
    """The name of a file without its extension, in ASCII letters, digits, `-` and `_`. With a number, the longest
    assets folder and `.glb` it is still a path that `mesh_asset_path_valid` accepts."""
    var first = 0
    var end = len(path)
    for i in range(len(path)):
        if path[i] == 47 or path[i] == 92:
            first = i + 1
            end = len(path)
        elif path[i] == 46:
            end = i
    var stem = LabelText[23]()
    for i in range(first, end):
        var c = path[i]
        var letter = c | 32
        if (letter >= 97 and letter <= 122) or (c >= 48 and c <= 57) or c == 45:
            stem.text(path[i : i + 1])
        elif (c & 0xC0) != 0x80:  # One for each character of UTF-8
            stem.text("_")
    if not valid_scene_name(stem.ptr(), stem.length):
        stem.length = 0
        stem.text("mesh")
    return stem^


def _keep_in_project(
    project: ProjectSpec, io: HostIoTable, dropped: Pointer[UInt8, ImmAnyOrigin], alloc_fn: AllocPagesFn, free_fn: FreePagesFn
) -> AssetPath:
    """Copies a file to the assets of a project, unless they have it. Returns its path from the project folder, or an
    empty one if it cannot be copied."""
    var length = 0
    while length < len(project.assets) and project.assets[length] != 0:
        length += 1
    var assets = AssetPath()
    assets.text(text_span(project.assets, length))
    assets.text("/")
    length = 0
    while length < IMPORT_PATH_BYTES and dropped[unsafe_offset=length] != 0:  # Unbounded, -O3 emits a call to strlen
        length += 1
    var path = Span(unsafe_ptr=dropped, length=length)
    var file = _file_in_assets(project, assets, path)
    var full = project.path(file.ptr(), file.length)
    if file.length > 0 and io.file_size(full.unsafe_ptr().as_imm()) == io.file_size(dropped):
        return file^
    var data = _read_file(io, dropped, alloc_fn, free_fn)
    if not data:
        return AssetPath()
    var stem = _portable_stem(path)
    var rc = VFS_ERR_DUPLICATE
    for copy in range(1, 100):
        file = AssetPath()
        file.text(assets.span())
        file.text(stem.span())
        if copy > 1:
            file.text("-")
            file.u64(UInt64(copy))
        file.text(".glb")
        full = project.path(file.ptr(), file.length)
        if _holds(io, full.unsafe_ptr().as_imm(), data.value(), alloc_fn, free_fn):
            rc = 0
        else:
            rc = io.write_file(full.unsafe_ptr().as_imm(), data.value(), create_only=True)
        if rc != VFS_ERR_DUPLICATE:
            break
    _ = full[0]
    _free_file(data.value(), free_fn)
    return file^ if rc == 0 else AssetPath()


def _spawn_object(
    mut state: EditorWorldState, cids: SceneCompIds, group: UInt64, item: GlbInstance, res: GlbImport, asset: MeshAssetRef,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var at = item.position
    var eid = ecs_spawn_archetype(
        state.ecs.raw_mut(), alloc_fn, free_fn, GROUP_MASK | COMP_RENDER, 0, group, at[0], at[1], at[2], 0, 0, 0,
        item.size, item.size, item.size, 0, asset.material, 0, res.first_mesh_id + item.mesh,
    )
    if eid == INVALID_ENTITY or state.ecs.raw().wave_slot_of(Int(entity_index(eid))) == 0:
        return False
    var c = item.base_color
    var e = item.emissive
    var surface = PbrMaterial(c[0], c[1], c[2], item.roughness, item.metallic, 1, e[0], e[1], e[2], item.emissive_strength, 0, 1)
    if not ecs_set_typed[PbrMaterial](state.ecs.raw_mut(), alloc_fn, free_fn, eid, cids.material_cid, surface):
        return False
    var asset_cid = ecs_ensure_mesh_asset_cid(state.ecs, alloc_fn, free_fn)
    if not ecs_set_typed[MeshAssetRef](state.ecs.raw_mut(), alloc_fn, free_fn, eid, asset_cid, asset):
        return False
    var coverage = MaterialCoverage(item.alpha_mode, c[3], item.alpha_cutoff, 0)
    return item.alpha_mode == 0 or ecs_set_typed[MaterialCoverage](state.ecs.raw_mut(), alloc_fn, free_fn, eid, cids.coverage_cid, coverage)


def import_glb(mut state: EditorWorldState, frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> CommandResult:
    """Imports the file at `import_path`. A failure leaves the scene as it was."""
    var host = frame.render_table()
    if not host or state.import_path[0] == 0:
        return CommandResult.fail()
    var imported = host.value().load_glb(text_ptr(state.import_path))
    var res = imported[1]
    var length = 0
    while length < len(res.message) - 1 and res.message[length] != 0:
        length += 1
    var message = text_span(res.message, length)
    if imported[0] != 0:
        editor_set_status(state, StringSpan(unsafe_from_utf8=message), LOG_ERR)
        return CommandResult.fail()

    var file = AssetPath()
    var saved = state.document.project.length > 0
    if saved:
        var io = frame.io_table().value()  # It has the render table
        file = _keep_in_project(state.document.project, io, text_ptr(state.import_path), alloc_fn, free_fn)
        if file.length == 0:
            editor_set_status(state, "Import failed: cannot copy the file to the assets of the project", LOG_ERR)
            return CommandResult.fail()
    var text = LabelText[192]()
    if saved:
        text.text(file.span())
        text.text(": ")
    else:
        text.text("The scene will not keep these meshes without a project. ")
    text.text(message)
    editor_set_status(state, StringSpan(unsafe_from_utf8=text.span()), LOG_INFO if saved else LOG_WARN)

    var cids = rhi_register_scene_components(state.ecs, alloc_fn, free_fn)
    var group = ecs_spawn_archetype(state.ecs.raw_mut(), alloc_fn, free_fn, GROUP_MASK, 0, scene_root(state.ecs), 0, 0, 0)
    var ok = group != INVALID_ENTITY
    var asset = MeshAssetRef.empty()
    for i in range(file.length):
        asset.path[i] = file.bytes[i]
    var keys = glb_object_keys(res, alloc_fn, free_fn)
    ok = ok and Bool(keys)
    for item in res.instances():
        asset.material = res.first_material_id + item.material
        asset.node = keys.value()[Int(asset.object)] if keys else 0
        ok = ok and _spawn_object(state, cids, group, item, res, asset, alloc_fn, free_fn)
        asset.object += 1
    if keys:
        free_fn(keys.value().unsafe_ptr().unsafe_bitcast[NoneType](), UInt64(len(keys.value()) * 8))
    if not ok:
        _ = state.ecs.despawn_recursive(Entity.from_raw(group))
        editor_set_status(state, "Import failed: the scene has no room for its objects", LOG_ERR)
        return CommandResult.fail()
    _ = ecs_propagate_waves(state.ecs.raw_mut(), True)
    state.editor_ids.reconcile(state.ecs)
    state.tree_selection.clear()
    state.selected_entity_id = group
    editor_set_expanded(state, group, res.instance_count <= 16)
    state.layout_dirty = 1; state.live_files.woken = True
    guard record_edit(state, group, alloc_fn, free_fn, 0, CMD_IMPORT_GLB) else:
        return CommandResult.fail(CMD_ERR_HISTORY)
    return CommandResult.success(group, res.instance_count)
