"""One value per project that outlives its sessions, in the file `settings.mset` beside its saved games.

The code of the project reads and writes the file itself, through the file table that the host binds before each tick.
"""

from std.benchmark import keep
from std.sys import size_of
from abi.host import FileEntry, HostIoTable
from ecs import SavedState, StateReader, StateWriter, World
from ecs.planar_meta import saved_name_hash
from ecs.saved_state import state_name_valid
from ecs.world import ecs_register_resource
from scene.gpu_slots import scene_resource
from sim_runtime.project_manifest import project_file_path
from vfs.vfs import vfs_fnv1a_64_bytes, vfs_rd_u64_span, vfs_wr_u64_span

comptime RESOURCE_SETTINGS_HASH: UInt64 = 0x4D4C504853455454  # "MLPHSETT"
comptime SETTINGS_MAGIC: UInt64 = 0x3130474E5445534D  # "MSETNG01"
comptime SETTINGS_VERSION: UInt32 = 1
comptime SETTINGS_MAX_BYTES: UInt64 = 65536  # Of the file
comptime _FILE: StaticString = "settings.mset"
comptime _TEMPORARY: StaticString = "settings.mset.new"
comptime _HEADER: Int = 32
comptime _CHECKSUM: Int = 8  # FNV-1a of all before it, at the end


@fieldwise_init
struct SettingsHeader(TrivialRegisterPassable):
    var magic: UInt64
    var version: UInt32
    var flags: UInt32  # None yet
    var name_hash: UInt64  # Of `STATE_NAME`
    var size: UInt32  # Of the value, which follows
    var reserved: UInt32


enum SettingsFault(TrivialRegisterPassable, Equatable):
    case none
    case damaged
    case too_large
    case newer
    case other_type
    case no_memory
    case unreadable


@fieldwise_init
struct SettingsLink(TrivialRegisterPassable):
    var io: HostIoTable
    var fault: SettingsFault  # Of a load, until the host logs it


def sim_bind_settings(mut world: World, io: HostIoTable):
    """Gives the next project tick the files of the host."""
    if not _link(world) and ecs_register_resource(world.raw_mut(), RESOURCE_SETTINGS_HASH, size_of[SettingsLink]()) < 0:
        return
    _link(world).value()[].io = io


def sim_store_settings[T: SavedState & Deinitable](world: World, value: T) -> Bool:
    """Writes `value` at once, in place of the settings that the project had. False, and the old file stays, if the host has
    no folder for saved games, the file would exceed 64 KiB, or the disk or the memory is full."""
    comptime assert state_name_valid(T.STATE_NAME), "STATE_NAME takes 1 to 31 bytes of printable ASCII and not malphas.*"
    comptime assert size_of[SettingsHeader]() == _HEADER, "SettingsHeader must be 32 bytes"
    var folder = _folder(world)
    if not folder: return False
    var pages = world._alloc(SETTINGS_MAX_BYTES, 64)
    if not pages: return False
    var bytes = pages.value().unsafe_bitcast[UInt8]()
    var data = StateWriter(bytes.unsafe_offset(_HEADER), Int(SETTINGS_MAX_BYTES) - _HEADER - _CHECKSUM, 0)
    value.save(data)
    var done = data.size <= data.capacity
    if done:
        bytes.unsafe_bitcast[SettingsHeader]()[] = SettingsHeader(
            SETTINGS_MAGIC, SETTINGS_VERSION, 0, saved_name_hash(T.STATE_NAME.as_bytes()), UInt32(data.size), 0,
        )
        var end = _HEADER + data.size
        var file = Span(unsafe_ptr=bytes, length=end + _CHECKSUM)
        _ = vfs_wr_u64_span(file, end, vfs_fnv1a_64_bytes(bytes, end))
        done = _replace_file(_link(world).value()[].io, folder.value(), file)
    world._free(pages.value(), SETTINGS_MAX_BYTES)
    return done


def sim_load_settings[T: SavedState & Deinitable](mut world: World) -> Optional[T]:
    """The value that `sim_store_settings` wrote in this session or an earlier one. None without a file. Also None, with a
    line in the log, for a file that cannot be read, is damaged, over 64 KiB, of a newer Malphas or of another type."""
    comptime assert state_name_valid(T.STATE_NAME), "STATE_NAME takes 1 to 31 bytes of printable ASCII and not malphas.*"
    var folder = _folder(world)
    if not folder: return None
    var pages = world._alloc(SETTINGS_MAX_BYTES, 64)
    if not pages:
        _link(world).value()[].fault = SettingsFault.no_memory
        return None
    var bytes = pages.value().unsafe_bitcast[UInt8]()
    var file = Span(unsafe_ptr=bytes, length=Int(SETTINGS_MAX_BYTES))
    var path = project_file_path(folder.value(), _FILE.as_bytes())
    var size = UInt64(0)
    var rc = _link(world).value()[].io.read_file(path.unsafe_ptr().as_imm(), file, size)
    keep(path)
    var found: Optional[T] = None
    var fault = SettingsFault.none
    if rc == -2:
        fault = SettingsFault.too_large
    elif rc != 0:
        # A host gives no size for a file that is missing or that it may not open. Only the folder tells them apart.
        if size != 0 or _listed(_link(world).value()[].io, folder.value(), bytes): fault = SettingsFault.unreadable
    else:
        fault = _check(bytes, Int(size), saved_name_hash(T.STATE_NAME.as_bytes()))
        if fault == SettingsFault.none:
            var data = StateReader(bytes.unsafe_offset(_HEADER), Int(size) - _HEADER - _CHECKSUM, True)
            found = T(data)
            if not data.ok or data.remaining != 0:
                found = None
                fault = SettingsFault.other_type
    if fault != SettingsFault.none: _link(world).value()[].fault = fault
    world._free(pages.value(), SETTINGS_MAX_BYTES)
    return found^


def sim_settings_note(mut world: World) -> StaticString:
    """What to log, once, after settings that could not be read. Empty if there is nothing to say."""
    var link = _link(world)
    if not link: return ""
    var fault = link.value()[].fault
    link.value()[].fault = SettingsFault.none
    match fault:
        case SettingsFault.none: return ""
        case SettingsFault.damaged: return "settings.mset is damaged, so the project starts with its default settings"
        case SettingsFault.too_large: return "settings.mset is over 64 KiB, so the project starts with its default settings"
        case SettingsFault.newer: return "settings.mset needs a newer Malphas, so the project starts with its default settings"
        case SettingsFault.other_type: return "settings.mset does not fit its type, so the project starts with its default settings"
        case SettingsFault.no_memory: return "Out of memory for settings.mset"
        case SettingsFault.unreadable: return "Cannot read settings.mset, so the project starts with its default settings"


def _link(ref world: World) -> Optional[Pointer[SettingsLink, origin_of(world)]]:
    return scene_resource[SettingsLink](world, RESOURCE_SETTINGS_HASH)


def _folder(world: World) -> Optional[Pointer[UInt8, ImmAnyOrigin]]:
    """The folder of the saved games. None on a host without one, such as Android, and before the first project tick."""
    var link = _link(world)
    var files = link.value()[].io.file_table() if link else None
    if not files or files.value().save_root == 0: return None
    return Pointer(to=files.value().save_root).unsafe_bitcast[Pointer[UInt8, ImmAnyOrigin]]()[]


def _listed(io: HostIoTable, folder: Pointer[UInt8, ImmAnyOrigin], scratch: Pointer[UInt8, MutUntrackedOrigin]) -> Bool:
    """Whether the folder has settings. `scratch` holds `SETTINGS_MAX_BYTES`."""
    var entries = Span(unsafe_ptr=scratch.unsafe_bitcast[FileEntry](), length=Int(SETTINGS_MAX_BYTES) // size_of[FileEntry]())
    var found = io.file_table().value().list(folder, StaticString("\0").unsafe_ptr(), entries)
    var name = _FILE.as_bytes()
    for entry in entries[: min(max(found, 0), len(entries))]:
        var i = 0
        while i < len(name) and entry.name[i] == name[i]: i += 1
        if i == len(name) and entry.name[i] == 0: return True
    return False


def _check(bytes: Pointer[UInt8, MutUntrackedOrigin], size: Int, name_hash: UInt64) -> SettingsFault:
    """A newer version or flag comes before the checksum, which a later format may place elsewhere."""
    if size < _HEADER + _CHECKSUM: return SettingsFault.damaged
    var head = bytes.unsafe_bitcast[SettingsHeader]()[]
    if head.magic != SETTINGS_MAGIC or head.version == 0: return SettingsFault.damaged
    if head.version > SETTINGS_VERSION or head.flags != 0: return SettingsFault.newer
    var end = size - _CHECKSUM
    var checksum = vfs_rd_u64_span(Span(unsafe_ptr=bytes, length=size).as_imm(), end).value()
    if Int(head.size) != end - _HEADER or checksum != vfs_fnv1a_64_bytes(bytes, end):
        return SettingsFault.damaged
    return SettingsFault.none if head.name_hash == name_hash else SettingsFault.other_type


def _replace_file(io: HostIoTable, folder: Pointer[UInt8, ImmAnyOrigin], file: Span[UInt8, _]) -> Bool:
    """Writes beside the old file and renames, as a saved game does."""
    var files = io.file_table().value()
    var path = project_file_path(folder, _TEMPORARY.as_bytes())
    var target = project_file_path(folder, _FILE.as_bytes())
    var start = 1  # Of the file name in both paths
    while start <= 240 and folder[unsafe_offset=start - 1] != 0: start += 1
    var source = path.unsafe_ptr().unsafe_offset(start).as_imm()
    comptime REPLACE: UInt32 = 1  # MALPHAS_RENAME_REPLACE
    var done = io.write_file(path.unsafe_ptr().as_imm(), file) == 0
    done = done and files.rename_file_fn(folder, source, target.unsafe_ptr().unsafe_offset(start).as_imm(), REPLACE) == 0
    if not done: _ = files.remove_file_fn(folder, source)
    keep(path); keep(target)
    return done
