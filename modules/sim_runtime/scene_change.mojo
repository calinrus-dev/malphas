"""Replaces the running scene of a project with another one, the same for Workbench Play and the Player."""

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
from sim_runtime.frame_step import SimClock
from sim_runtime.project_manifest import ProjectManifest, project_scene_path, read_project_manifest
from sim_runtime.project_runtime import sim_build_physics, sim_load_mscene, sim_world_destroy
from sim_runtime.scene_ids import LogText
from sim_runtime.scene_request import sim_take_scene_request
from vfs.vfs import MSCENE_SIRIUS_GUIDING, MsceneCamera, VFS_OK


struct AuthoredScene(TrivialRegisterPassable):
    """Snapshot and camera of a scene as its file has them, for `sim_restart_authored`."""

    var ptr: UInt64
    var cap: UInt64
    var len: UInt64
    var cam: MsceneCamera

    def __init__(out self):
        self.ptr = 0
        self.cap = 0
        self.len = 0
        self.cam = MsceneCamera.default()


def sim_enter_scene(
    mut world: World, mut physics: PhysicsWorld, mut audio: MalphasAudioWorld, mut skin: SkinRuntime,
    mut keys: InputActionMap, mut clock: SimClock, mut frame: FrameState, root: Pointer[UInt8, ImmAnyOrigin],
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn, mut note: LogText,
) -> Optional[AuthoredScene]:
    """Loads the scene that the last tick asked for and starts it at tick 0. The host calls it when `sim_scene_requested`.

    The new world and its bodies are complete before the old ones go. Without them it returns None, `note` tells why, and
    the game is as it was. Keys that are down stay down, but their presses belong to the old scene. The caller owns the
    snapshot. `root` is the folder of the project as a C string.
    """
    var name = sim_take_scene_request(world)
    var size = 0
    while name[size] != 0:
        size += 1
    var text = StringSpan(unsafe_from_utf8=Span(unsafe_ptr=Pointer(to=name).unsafe_bitcast[UInt8](), length=size))
    var length = 0
    while length <= 240 and root[unsafe_offset=length] != 0:
        length += 1
    var spec = ProjectManifest.empty()
    var path = Optional[Array[UInt8, 304]](None)
    if read_project_manifest(spec, frame.io_table_ptr, root, length):
        path = project_scene_path(spec, text.as_bytes())
    if not path:
        note.append(text)
        note.append(" is not one of the scenes of malphas.project")
        return None

    var next = World.empty()
    var authored = AuthoredScene()
    var sirius_flags = UInt32(0)
    var rc = sim_load_mscene(
        next, frame.io_table_ptr, path.value().unsafe_ptr().as_imm(), alloc_fn, free_fn, authored.cam, sirius_flags,
        authored.ptr, authored.cap, authored.len, note,
    )
    var bodies = PhysicsWorld.empty()
    if rc != VFS_OK or not sim_build_physics(bodies, next, alloc_fn, free_fn, frame.render_table()):
        if rc == VFS_OK or not note.view():
            note = LogText("Out of memory for ")
            note.append(text)
        free_pages(free_fn, authored.ptr, authored.cap)
        return None

    ecs_move_session_resources(world.raw_mut(), next.raw_mut())
    physics_world_destroy(physics, free_fn)
    audio_reset_playback(audio)
    _ = audio_tick_host(audio, frame, Vec3f(0.0, 0.0, 0.0), 0.0, 0.0, paused=True)  # Drops what the stream still has
    sim_world_destroy(world, free_fn)
    world = next^
    physics = bodies^
    clock.enter_scene(keys)
    frame.sirius_guiding_enabled = 1 if (sirius_flags & MSCENE_SIRIUS_GUIDING) != 0 else 0
    _ = skin_runtime_sync(skin, frame, alloc_fn, free_fn)  # A .glb of the scene can have rebuilt the pools.
    skin_runtime_rewind(skin)
    return authored
