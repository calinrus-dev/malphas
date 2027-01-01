"""Replaces the running scene of a project with another one, the same for Workbench Play and the Player."""

from std.benchmark import keep
from abi.host import FrameState
from anim_runtime.skin_runtime import SkinRuntime, skin_runtime_rewind, skin_runtime_sync
from audio import MalphasAudioWorld, audio_reset_playback, audio_tick_host
from ecs import World
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_memory import free_pages
from ecs.world_storage import ecs_move_session_resources
from input import InputActionMap
from math.vec import Vec3f
from physics import PhysicsWorld, physics_world_destroy
from scene.scene_state import scene_state_get
from sim_runtime.engine_state import sim_restore_clocks, sim_restore_world
from sim_runtime.frame_step import SimClock, sim_sync_skins
from sim_runtime.mesh_assets import sim_load_mesh_assets
from sim_runtime.project_manifest import project_file_path, running_scene_path, scene_name
from sim_runtime.project_runtime import sim_build_physics, sim_load_mscene, sim_read_mscene, sim_start_world, sim_world_destroy
from sim_runtime.savegame import name_text, sim_save_root
from sim_runtime.scene_ids import LogText
from sim_runtime.scene_request import sim_take_scene_request
from sim_runtime.swarm_resource import sim_release_voxels
from vfs.vfs import MSCENE_SIRIUS_GUIDING, MsceneCamera, MsceneView, VFS_OK


struct AuthoredScene(TrivialRegisterPassable):
    """Snapshot and camera of a scene as its file has them, for `sim_restart_authored`."""

    var ptr: UInt64
    var cap: UInt64
    var len: UInt64
    var cam: MsceneCamera
    var lacks_meshes: Bool  # The snapshot shows cubes for lack of memory.
    var world_lacks_meshes: Bool  # So does the world entered, which is another one for a saved game.

    def __init__(out self):
        self.ptr = 0
        self.cap = 0
        self.len = 0
        self.cam = MsceneCamera.default()
        self.lacks_meshes = False
        self.world_lacks_meshes = False


def sim_enter_scene(
    mut world: World, mut physics: PhysicsWorld, mut audio: MalphasAudioWorld, mut skin: SkinRuntime,
    mut keys: InputActionMap, mut clock: SimClock, mut frame: FrameState, root: Pointer[UInt8, ImmAnyOrigin],
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn, mut note: LogText, mut save_note: LogText,
) -> Optional[AuthoredScene]:
    """Loads the scene or the saved game that the last tick asked for and starts it at tick 0, or at the tick of the
    save. The host calls it when `sim_scene_requested`.

    The new world and its bodies are complete before the old ones go. Without them it returns None, `note` tells why, and
    the game is as it was. Keys that are down stay down, but their presses belong to the old scene. The caller owns the
    snapshot, which is the scene of its file also for a saved game. `root` is the folder of the project as a C string.
    `save_note` names the records of a saved game that do not fit. It is a line of its own, since a `LogText` cuts its end.
    If both the saved game and its scene have optional data, `note` only names the scene.
    """
    var request = sim_take_scene_request(world); var name = request[0]; var is_save = request[1]
    var next = World.empty(); var authored = AuthoredScene(); var sirius_flags = UInt32(0)
    var saved = World.empty(); var view = MsceneView.empty(); var pages = UInt64(0); var page_bytes = UInt64(0)
    var section: Optional[Pointer[UInt8, MutUntrackedOrigin]] = None  # In `pages`
    var msave_note = LogText()  # `sim_load_mscene` overwrites `note`.
    if is_save:
        var folder = sim_save_root(frame, note)
        if not folder: return None
        var file = project_file_path(folder.value(), name_text(name, ".msave").view().as_bytes())
        var rc = sim_read_mscene(
            saved, frame.io_table(), file.unsafe_ptr().as_imm(), True, alloc_fn, free_fn, view, pages, page_bytes, note)
        keep(file)
        if not note.view() and rc != VFS_OK: note = LogText("Out of memory for the saved game")
        if rc != VFS_OK: return None
        msave_note = note.copy(); note = LogText()
        section = Pointer(to=view.state_ptr).unsafe_bitcast[Pointer[UInt8, MutUntrackedOrigin]]()[]
        name = scene_name(Span(unsafe_ptr=section.value().unsafe_offset(16), length=32))  # The .glb files lie next to that scene.
    var text = name_text(name)
    var path = running_scene_path(frame.io_table_ptr, root, name)
    if not path:
        note.append(text.view())
        note.append(" is not one of the scenes of malphas.project")
        free_pages(free_fn, pages, page_bytes)
        return None

    var rc = sim_load_mscene(
        next, frame.io_table_ptr, path.value().unsafe_ptr().as_imm(), alloc_fn, free_fn, authored.cam, sirius_flags,
        authored.ptr, authored.cap, authored.len, note, authored.lacks_meshes,
    )
    authored.world_lacks_meshes = authored.lacks_meshes
    if rc == VFS_OK and is_save:  # The scene is only for a restart.
        if not note.view(): note = msave_note^
        next = saved^; sirius_flags = view.header.sirius_flags
        var meshes = sim_load_mesh_assets(next, frame.render_table(), path.value().unsafe_ptr().as_imm(), alloc_fn, free_fn)
        authored.world_lacks_meshes = meshes.lacks_memory
        sim_start_world(next, view.header.camera, scene_state_get(world).capture_pointer)  # The project may only ask in its first tick.
    var bodies = PhysicsWorld.empty(); var refused = LogText(); var built = rc == VFS_OK
    if built and section:
        built = sim_restore_world(section.value(), next, bodies, alloc_fn, free_fn, frame.render_table(), refused, note)
    elif built: built = sim_build_physics(bodies, next, alloc_fn, free_fn, frame.render_table())
    if not built:
        if rc == VFS_OK or not note.view():
            note = LogText("Out of memory for ")
            note.append(text.view())
        free_pages(free_fn, authored.ptr, authored.cap)
        free_pages(free_fn, pages, page_bytes)
        return None

    ecs_move_session_resources(world.raw_mut(), next.raw_mut())
    physics_world_destroy(physics, free_fn)
    audio_reset_playback(audio)
    _ = audio_tick_host(audio, frame, Vec3f(0.0, 0.0, 0.0), 0.0, 0.0, paused=True)  # Drops what the stream still has
    sim_release_voxels(world)
    sim_world_destroy(world, free_fn)
    world = next^
    physics = bodies^
    clock.enter_scene(keys, name)
    frame.sirius_guiding_enabled = 1 if (sirius_flags & MSCENE_SIRIUS_GUIDING) != 0 else 0
    _ = skin_runtime_sync(skin, frame, alloc_fn, free_fn)  # A .glb of the scene can have rebuilt the pools.
    skin_runtime_rewind(skin)
    if section:
        sim_restore_clocks(section.value(), world, skin, clock, refused)
        if refused.view():
            save_note = name_text(request[0], ".msave")
            save_note.append(" has records that do not fit and start anew:")
            save_note.append(refused.view())
        free_pages(free_fn, pages, page_bytes)
    # The host draws this frame without another tick.
    sim_sync_skins(world, skin, clock.blend, physics, take_triggers=False)
    return authored
