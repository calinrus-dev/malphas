from std.sys import size_of
from abi.host import HostTable, MALPHAS_ABI_VERSION, verify_abi_sizes
from animation import verify_anim_core_layouts, verify_cue_layouts, verify_curve_layouts
from audio import verify_audio_layouts
from ecs.world import verify_ecs_layouts
from hud_overlay import verify_hud_layouts
from input import verify_input_layouts, verify_replay_layouts as verify_input_replay_layouts
from math.mat4 import verify_mat4_layout
from math.xform import verify_xform_layouts
from physics import verify_constraint_layouts, verify_physics_layouts
from renderer.planner import verify_rhi_layouts
from anim_runtime.skin_runtime import skin_runtime_release, verify_skin_runtime_layouts
from scene.gpu_slots import verify_gpu_slot_layouts
from scene.scene_prefabs import verify_scene_prefab_layouts
from scene.scene_refs import verify_scene_ref_layouts
from scene.scene_runtime import scene_rebind_world_hooks
from scene.scene_state import verify_scene_state_layouts
from sim_runtime.replay import verify_replay_layouts
from sirius.light_guide import verify_sirius_layouts
from ui.ui import UI_ATLAS_H, UI_ATLAS_W, UIPrimitive, verify_all_ui_layouts
from vfs.vfs import verify_vfs_layouts
from workbench.recovery import recovery_save_on_shutdown
from workbench.state import WORKBENCH_SCHEMA_HASH, EditorWorldState
from workbench.app import (
    build_editor_schemas,
    editor_world_destroy,
    editor_world_init,
    step_workbench_world,
)

# Each history entry retains the project root and settings for cross-project Undo.
comptime WORLD_PAGE_BYTES: UInt64 = 131072
comptime DEFAULT_UI_MAX_PRIMS: Int = 16384


def _editor_state(world_addr: UInt64) -> Pointer[EditorWorldState, MutUntrackedOrigin]:
    """The Workbench state in the pages that `malphas_init` allocated and the host keeps across reloads."""
    return Pointer[EditorWorldState, MutUntrackedOrigin](unsafe_from_address=Int(world_addr))


def _register_schemas(host: Pointer[HostTable, MutUntrackedOrigin]) -> Int32:
    var table = build_editor_schemas()
    return host[].register_schema_fn(table.unsafe_ptr().as_imm().unsafe_bitcast[NoneType](), UInt32(len(table)))


@export("malphas_init")
def malphas_init(host: Optional[Pointer[HostTable, MutUntrackedOrigin]]) abi("C") -> Int32:
    verify_abi_sizes()
    verify_mat4_layout()
    verify_xform_layouts()
    verify_input_layouts()
    comptime assert verify_input_replay_layouts(), "Input replay records changed size"
    verify_audio_layouts()
    verify_physics_layouts()
    verify_constraint_layouts()
    verify_anim_core_layouts()
    verify_curve_layouts()
    verify_cue_layouts()
    verify_hud_layouts()
    verify_ecs_layouts()
    verify_rhi_layouts()
    verify_scene_ref_layouts()
    verify_scene_state_layouts()
    verify_scene_prefab_layouts()
    verify_gpu_slot_layouts()
    verify_skin_runtime_layouts()
    verify_replay_layouts()
    verify_sirius_layouts()
    verify_vfs_layouts()
    verify_all_ui_layouts()
    comptime assert size_of[EditorWorldState]() <= Int(WORLD_PAGE_BYTES), "EditorWorldState must fit in WORLD_PAGE_BYTES"

    if not host:
        return -1
    var h = host.value()
    if h[].abi_version != MALPHAS_ABI_VERSION:
        return -1

    if _register_schemas(h) < 0:
        return -2

    var mem = h[].alloc_pages_fn(WORLD_PAGE_BYTES, 64)
    if not mem:
        return -3

    var state_ptr = mem.value().unsafe_bitcast[EditorWorldState]()
    state_ptr.unsafe_write(EditorWorldState())  # `editor_world_init` destroys the state that it replaces.
    var rc = editor_world_init(state_ptr[], h[].alloc_pages_fn, h[].free_pages_fn, 8)
    if rc != 0:
        h[].free_pages_fn(mem.value(), WORLD_PAGE_BYTES)
        return rc

    h[].frame_state[].world_state_ptr = UInt64(Int(state_ptr))
    h[].frame_state[].sirius_guiding_enabled = 1
    h[].frame_state[].ui_atlas_rgba_ptr = state_ptr[].ui_atlas_ptr
    h[].frame_state[].ui_atlas_dirty = (UInt32(UI_ATLAS_H) << 16) | UInt32(UI_ATLAS_W)
    h[].frame_state[].request_idle_wait = 0
    return 0


@export("malphas_tick")
def malphas_tick(host: Optional[Pointer[HostTable, MutUntrackedOrigin]]) abi("C") -> Int32:
    if not host:
        return -1
    var h = host.value()
    var frame_ptr = h[].frame_state
    var caps_ptr = h[].vk_caps

    if frame_ptr[].world_state_ptr == 0:
        return -2

    var state_ptr = _editor_state(frame_ptr[].world_state_ptr)
    if frame_ptr[].ui_primitives_ptr != 0:
        var prims = Pointer[UIPrimitive, MutUntrackedOrigin](
            unsafe_from_address=Int(frame_ptr[].ui_primitives_ptr)
        )
        var cap = Int(frame_ptr[].ui_primitive_capacity) if frame_ptr[].ui_primitive_capacity > 0 else DEFAULT_UI_MAX_PRIMS
        frame_ptr[].ui_primitive_count = step_workbench_world(
            state_ptr[],
            frame_ptr[],
            caps_ptr[],
            prims,
            cap,
            h[].alloc_pages_fn,
            h[].free_pages_fn,
            h[].dispatch_jobs_fn,
            True,
            h[].log_msg_fn,
        )
    return 0


@export("malphas_reload")
def malphas_reload(host: Optional[Pointer[HostTable, MutUntrackedOrigin]], prev_world_ptr: UInt64) abi("C") -> Int32:
    if not host:
        return -1
    var h = host.value()
    if h[].abi_version != MALPHAS_ABI_VERSION:
        return -1

    if _register_schemas(h) < 0:
        return -2

    if prev_world_ptr != 0:
        var state_ptr = _editor_state(prev_world_ptr)
        if state_ptr[].schema_hash != WORKBENCH_SCHEMA_HASH:
            return -3
        scene_rebind_world_hooks(state_ptr[].ecs)
        # Play keeps the authored world aside until Stop.
        if state_ptr[].pie_authored.raw().entities_ptr != 0:
            scene_rebind_world_hooks(state_ptr[].pie_authored)
        state_ptr[].reload_count += 1
        state_ptr[].layout_dirty = 1
        state_ptr[].atlas_uploaded = 0
        h[].frame_state[].world_state_ptr = prev_world_ptr
        h[].frame_state[].request_idle_wait = 0
        return 0

    return malphas_init(host)


@export("malphas_shutdown")
def malphas_shutdown(host: Optional[Pointer[HostTable, MutUntrackedOrigin]]) abi("C"):
    if not host:
        return
    var h = host.value()
    var ptr = h[].frame_state[].world_state_ptr
    if ptr != 0:
        var state_ptr = _editor_state(ptr)
        recovery_save_on_shutdown(state_ptr[], h[].frame_state[], h[].alloc_pages_fn, h[].free_pages_fn)
        skin_runtime_release(state_ptr[].skin, h[].frame_state[], h[].free_pages_fn)
        editor_world_destroy(state_ptr[], h[].free_pages_fn)
        h[].free_pages_fn(state_ptr.unsafe_bitcast[NoneType](), WORLD_PAGE_BYTES)
        h[].frame_state[].world_state_ptr = 0
