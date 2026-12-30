"""Writes a running game to a file, which is a scene with the state of the project. `sim_enter_scene` reads it."""

from std.benchmark import keep
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from anim_runtime.skin_runtime import SkinRuntime
from ecs import StateWriter, World
from ecs.registry import CompMask256
from ecs.world import ecs_world_snapshot_save
from ecs.world_storage import ecs_save_resources
from physics import PhysicsWorld
from scene.scene_state import scene_state_get
from sim_runtime.engine_state import sim_save_engine_state
from sim_runtime.frame_step import SimClock
from sim_runtime.project_manifest import project_file_path, running_scene_path
from sim_runtime.project_runtime import SIM_MAX_PROJECT_STATE_BYTES, SIM_MAX_SNAP_BYTES, SIM_MAX_STATE_BYTES
from sim_runtime.scene_ids import SCENE_SCHEMA_BYTES, LogText, scene_schema_table
from sim_runtime.scene_request import sim_answer_save, sim_save_requested
from vfs.vfs import (
    MSCENE_ENV_SKY_ENABLED, MSCENE_FLAG_STATE, MSCENE_SIRIUS_GUIDING, MSCENE_STATE_MAGIC, VFS_ERR_ALLOC, VFS_ERR_IO,
    VFS_ERR_OVERFLOW, VFS_OK, MsceneCamera, MsceneSchemaEntry, mscene_save_io,
)


def name_text(name: SIMD[DType.uint8, 32], tail: StringSpan = "") -> LogText:
    var size = 0
    while name[size] != 0: size += 1
    var text = LogText(StringSpan(unsafe_from_utf8=Span(unsafe_ptr=Pointer(to=name).unsafe_bitcast[UInt8](), length=size)))
    text.append(tail)
    return text^


def sim_save_root(frame: FrameState, mut note: LogText) -> Optional[Pointer[UInt8, ImmAnyOrigin]]:
    var io = frame.io_table(); var files = io.value().file_table() if io else None
    if files and files.value().save_root != 0:
        return Pointer(to=files.value().save_root).unsafe_bitcast[Pointer[UInt8, ImmAnyOrigin]]()[]
    note = LogText("This host has no folder for saved games")
    return None


def sim_write_save(
    mut world: World, physics: PhysicsWorld, skin: SkinRuntime, clock: SimClock, frame: FrameState,
    root: Pointer[UInt8, ImmAnyOrigin], alloc_fn: AllocPagesFn, free_fn: FreePagesFn, mut note: LogText,
) -> Bool:
    """Writes the game that the last tick asked to save, before the host looks for a quit or another scene. False if it
    cannot, and `note` tells why: the file that was there stays as it was."""
    var slot = sim_save_requested(world)
    if slot[0] == 0: return True
    var leaf = name_text(slot, ".msave"); var folder = sim_save_root(frame, note); var rc = VFS_ERR_IO
    if folder and not running_scene_path(frame.io_table_ptr, root, clock.scene):
        note = LogText("Cannot save: the running scene is not one of the scenes of malphas.project")
    elif folder:
        rc = _write(world, physics, skin, clock, frame, folder.value(), leaf, alloc_fn, free_fn)
        note = LogText("" if rc == VFS_OK or rc == VFS_ERR_OVERFLOW else "Out of memory for " if rc == VFS_ERR_ALLOC else "Cannot write ")
        if rc != VFS_OK: note.append(leaf.view())
        if rc == VFS_ERR_OVERFLOW: note.append(" is too large")
    sim_answer_save(world, rc == VFS_OK)
    return rc == VFS_OK


def _write(
    world: World, physics: PhysicsWorld, skin: SkinRuntime, clock: SimClock, frame: FrameState,
    folder: Pointer[UInt8, ImmAnyOrigin], leaf: LogText, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Int32:
    comptime BYTES = SCENE_SCHEMA_BYTES + SIM_MAX_STATE_BYTES + SIM_MAX_SNAP_BYTES
    var pages = alloc_fn(BYTES, 64)
    if not pages: return VFS_ERR_ALLOC
    var entries = pages.value().unsafe_bitcast[MsceneSchemaEntry]()
    var payload = pages.value().unsafe_bitcast[UInt8]().unsafe_offset(Int(SCENE_SCHEMA_BYTES))
    var state = StateWriter(payload, Int(SIM_MAX_STATE_BYTES), 0)
    state.write(MSCENE_STATE_MAGIC); state.write(UInt64(0)); state.write(clock.scene)
    var count = ecs_save_resources(world.raw(), state)
    var project_fits = state.size <= Int(SIM_MAX_PROJECT_STATE_BYTES)
    count += sim_save_engine_state(world, physics, skin, clock, state)
    state.pad(16)
    var totals = payload.unsafe_bitcast[UInt32]()
    totals[unsafe_offset=2] = UInt32(state.size); totals[unsafe_offset=3] = count
    var snapshot = UInt64(0); var rc = VFS_ERR_OVERFLOW
    if project_fits and state.size <= state.capacity:
        snapshot = ecs_world_snapshot_save(world.raw(), UInt64(Int(payload) + state.size), SIM_MAX_SNAP_BYTES, True)
    if snapshot != 0:
        var table = scene_schema_table(world, CompMask256.zero(), entries); var st = scene_state_get(world)
        # A load takes no eye: it follows from the rest.
        var cam = MsceneCamera(0, 0, 0, st.cam_target_x, st.cam_target_y, st.cam_target_z, st.cam_yaw, st.cam_pitch, st.cam_dist, 45)
        var temporary = leaf.copy(); temporary.append(".new")
        var path = project_file_path(folder, temporary.view().as_bytes()); var target = project_file_path(folder, leaf.view().as_bytes())
        var start = 1  # Of the file name in both paths
        while start <= 240 and folder[unsafe_offset=start - 1] != 0: start += 1
        var io = frame.io_table().value(); var files = io.file_table().value()
        rc = mscene_save_io(
            io.write_file_fn, alloc_fn, free_fn, path.unsafe_ptr().as_imm(), cam,
            MSCENE_SIRIUS_GUIDING if frame.sirius_guiding_enabled != 0 else 0, MSCENE_ENV_SKY_ENABLED,
            entries.as_imm().unsafe_origin_cast[ImmAnyOrigin](), table[0], payload.as_imm().unsafe_origin_cast[ImmAnyOrigin](),
            UInt64(state.size) + snapshot, fields=table[1], flags=MSCENE_FLAG_STATE,
        )
        var source = path.unsafe_ptr().unsafe_offset(start).as_imm(); comptime REPLACE: UInt32 = 1  # MALPHAS_RENAME_REPLACE
        if rc == VFS_OK and files.rename_file_fn(folder, source, target.unsafe_ptr().unsafe_offset(start).as_imm(), REPLACE) != 0: rc = VFS_ERR_IO
        if rc != VFS_OK: _ = files.remove_file_fn(folder, source)
        keep(path); keep(target)
    free_fn(pages.value(), BYTES)
    return rc
