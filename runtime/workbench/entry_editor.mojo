from std.memory import OpaquePointer
from std.sys import size_of
from abi.host import ComponentSchema, HostTable, MALPHAS_ABI_VERSION, verify_abi_sizes
from audio import verify_audio_layouts
from ecs.world import verify_ecs_layouts
from input import verify_input_layouts
from physics import verify_physics_layouts
from renderer.planner import verify_rhi_layouts
from anim_runtime.skin_runtime import skin_runtime_release
from scene.scene_runtime import scene_rebind_world_hooks
from sirius.light_guide import verify_sirius_layouts
from ui.ui import UI_ATLAS_H, UI_ATLAS_W, UIPrimitive, verify_all_ui_layouts
from vfs.vfs import verify_vfs_layouts
from workbench.state import WORKBENCH_SCHEMA_HASH, EditorWorldState
from workbench.app import (
    build_editor_schemas,
    editor_world_destroy,
    editor_world_init,
    step_workbench_world,
)

# Each history entry retains the project root and settings for cross-project Undo.
comptime WORLD_PAGE_BYTES: UInt64 = 65536
comptime DEFAULT_UI_MAX_PRIMS: Int = 16384


@fieldwise_init
struct SchemaTable3(TrivialRegisterPassable):
    var s0: ComponentSchema
    var s1: ComponentSchema
    var s2: ComponentSchema


def _register_schemas(host: Pointer[HostTable, MutUntrackedOrigin]) -> Int32:
    comptime assert size_of[SchemaTable3]() == 96, "SchemaTable3 must be 3x32 bytes"
    var zero = ComponentSchema(0, 0, 0, 0, 0, 0)
    var table = SchemaTable3(zero, zero, zero)
    var table_ref = Pointer(to=table)
    var ptr = Pointer[ComponentSchema, MutUntrackedOrigin](unsafe_from_address=Int(table_ref))
    var count = build_editor_schemas(ptr)
    var opaque = OpaquePointer[ImmAnyOrigin](unsafe_from_address=Int(table_ref))
    var rc = host[].register_schema_fn(opaque, count)
    if table_ref[].s0.schema_hash == 0:
        return -4
    return rc


@export("malphas_init")
def malphas_init(host: Optional[Pointer[HostTable, MutUntrackedOrigin]]) abi("C") -> Int32:
    verify_abi_sizes()
    verify_input_layouts()
    verify_audio_layouts()
    verify_physics_layouts()
    verify_ecs_layouts()
    verify_rhi_layouts()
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

    var state_ptr = Pointer[EditorWorldState, MutUntrackedOrigin](unsafe_from_address=Int(mem.value()))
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

    var state_ptr = Pointer[EditorWorldState, MutUntrackedOrigin](
        unsafe_from_address=Int(frame_ptr[].world_state_ptr)
    )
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
        var state_ptr = Pointer[EditorWorldState, MutUntrackedOrigin](unsafe_from_address=Int(prev_world_ptr))
        if state_ptr[].schema_hash != WORKBENCH_SCHEMA_HASH:
            return -3
        scene_rebind_world_hooks(state_ptr[].ecs)
        # Play keeps the authored world aside until Stop.
        if state_ptr[].pie_authored.entities_ptr != 0:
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
        var state_ptr = Pointer[EditorWorldState, MutUntrackedOrigin](unsafe_from_address=Int(ptr))
        skin_runtime_release(state_ptr[].skin, h[].frame_state[], h[].free_pages_fn)
        editor_world_destroy(state_ptr[], h[].free_pages_fn)
        var opaque = OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ptr))
        h[].free_pages_fn(opaque, WORLD_PAGE_BYTES)
        h[].frame_state[].world_state_ptr = 0
