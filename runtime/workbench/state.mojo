from std.utils import StaticTuple
from vfs.vfs import (
    MsceneCamera,
    MsceneOverrideTable,
    MSCENE_SIRIUS_GUIDING,
    MSCENE_SIRIUS_SHOW_LOBES,
    mscene_open_overrides_span,
)
from abi.host import AiStatus, AllocPagesFn, FreePagesFn
from ecs import World
from ecs.archetype import INVALID_ENTITY, entity_index
from input import InputActionMap
from ecs.world import EntityFrame
from ecs.world_memory import free_pages
from math.vec import Vec3f
from math.xform import Quat
from audio import MalphasAudioWorld
from physics import PhysicsWorld
from renderer.planner import CameraDataGPU
from anim_runtime.skin_runtime import SkinRuntime
from sim_runtime import HudBuffer, make_third_person_input_map
from ui.ui import (
    ACCENT_COUNT,
    UiColorPickerState,
    UiContext,
    UiRect,
    UiScrollState,
    rgba8,
    ui_set_theme,
)
from workbench.asset_catalog import AssetShelf, MaterialShelf
from workbench.mesh_sources import MeshSources
from workbench.tree_selection import TreeSelection
from workbench.profiler_history import ProfilerHistory
from workbench.inspector_input import InspectorInput
from workbench.project import ProjectSpec
from workbench.project_recents import RecentProjects
from workbench.anim_cues import AnimCueBank
from workbench.editor_ids import EditorIdTable
from workbench.play_scrub import PlayScrubTimeline
from workbench.state_types import (
    AI_CHAT_CAP,
    AI_MSG_CAP,
    AI_PROVIDER_ANTHROPIC,
    AI_PROVIDER_ANTIGRAVITY,
    AI_PROVIDER_CLAUDE_CODE,
    AI_PROVIDER_CODEX,
    AI_PROVIDER_COUNT,
    AI_PROVIDER_CUSTOM,
    AI_PROVIDER_GEMINI,
    AI_PROVIDER_OLLAMA,
    AI_PROVIDER_OPENAI,
    AI_PROVIDER_OPENROUTER,
    AI_ROLE_ASSISTANT,
    AI_ROLE_SYSTEM,
    AI_ROLE_TOOL,
    AI_ROLE_USER,
    CHECKPOINT_MAX_SLOTS,
    EXPANDED_WORDS,
    LOG_CAP,
    LOG_ERR,
    LOG_INFO,
    LOG_TEXT_CAP,
    LOG_WARN,
    PIE_DEFAULT_SNAP_BYTES,
    UNDO_DEFAULT_SNAP_BYTES,
    UNDO_MAX_SLOTS,
    UNDO_MAX_SNAP_BYTES,
    AiChatMessage,
    AiUiState,
    CheckpointBank,
    CheckpointEntry,
    LogLine,
    RecoverySession,
    SceneDocument,
    UndoEntry,
    UndoStack,
)
from workbench.ux_state import WorkbenchUxState
from workbench.state_fmt import (
    fmt_str,
    fmt_string,
    fmt_bytes,
    fmt_u64,
    fmt_i32,
    fmt_f32,
    ascii_contains_ci,
    ui_label_bytes,
    prefab_display_name,
    slab_tier_name,
)

# Strictly isolated Editor state module: NEVER imported by runtime or entry_player.mojo.
comptime WORKBENCH_SCHEMA_HASH: UInt64 = 0x7A97C0DD14D2E25A
comptime HIERARCHY_SCHEMA_HASH: UInt64 = 0x1B751937A7B3D889

comptime EDITOR_MODE_EDIT: UInt32 = 0
comptime EDITOR_MODE_PLAY: UInt32 = 1
comptime EDITOR_MODE_PAUSED: UInt32 = 2

comptime VIEW_MODE_3D: UInt32 = 0
comptime VIEW_MODE_2D: UInt32 = 1
comptime VIEW_MODE_UI: UInt32 = 2

comptime GIZMO_MODE_MOVE: UInt32 = 0
comptime GIZMO_MODE_ROTATE: UInt32 = 1
comptime GIZMO_MODE_SCALE: UInt32 = 2

comptime GIZMO_AXIS_NONE: UInt32 = 0
comptime GIZMO_AXIS_X: UInt32 = 1
comptime GIZMO_AXIS_Y: UInt32 = 2
comptime GIZMO_AXIS_Z: UInt32 = 3
comptime GIZMO_AXIS_XY: UInt32 = 4
comptime GIZMO_AXIS_XZ: UInt32 = 5
comptime GIZMO_AXIS_YZ: UInt32 = 6
comptime GIZMO_AXIS_UNIFORM: UInt32 = 7

comptime BOTTOM_TAB_HISTORY: UInt32 = 2
comptime BOTTOM_TAB_CONSOLE: UInt32 = 0
comptime BOTTOM_TAB_ASSETS: UInt32 = 1

comptime TREE_FILTER_ALL: UInt32 = 0
comptime TREE_FILTER_MESH: UInt32 = 1
comptime TREE_FILTER_LIGHT: UInt32 = 2
comptime TREE_FILTER_CAM: UInt32 = 3
comptime TREE_FILTER_DYN: UInt32 = 4

comptime ASSET_FILTER_ALL: UInt32 = 0
comptime ASSET_FILTER_GEOM: UInt32 = 1
comptime ASSET_FILTER_ORBS: UInt32 = 2
comptime ASSET_FILTER_ARCH: UInt32 = 3


enum ViewportDrag(TrivialRegisterPassable, Equatable):
    """Camera drag that owns the pointer in the viewport."""

    case none
    case orbit
    case pan


comptime FLY_KEY_W: UInt32 = 1 << 0
comptime FLY_KEY_S: UInt32 = 1 << 1
comptime FLY_KEY_A: UInt32 = 1 << 2
comptime FLY_KEY_D: UInt32 = 1 << 3
comptime FLY_KEY_Q: UInt32 = 1 << 4
comptime FLY_KEY_E: UInt32 = 1 << 5

# Entity ID high-bit partition matching shaders/visibility.slang
comptime VIS_ENTITY_GPU_SWARM_BIT: UInt32 = 0x80000000
comptime VIS_ENTITY_EDITOR_GIZMO_BIT: UInt32 = 0x40000000
comptime VIS_ENTITY_ID_MASK: UInt32 = 0x3FFFFFFF


comptime WORKBENCH_MAX_OVERRIDE_BYTES: UInt64 = 1048576


struct SceneOverrideBuffer(Copyable, Movable):
    """PAL-backed validated MSCNOVR1 override section retained outside SceneDocument."""

    var ptr: UInt64
    var cap: UInt64
    var length: UInt64

    def __init__(out self):
        self.ptr = 0
        self.cap = 0
        self.length = 0

    def clear(mut self):
        self.length = 0

    def release(mut self, free_fn: FreePagesFn):
        free_pages(free_fn, self.ptr, self.cap)
        self.ptr = 0
        self.cap = 0
        self.length = 0

    def _bytes(self) -> Pointer[UInt8, MutUntrackedOrigin]:
        return Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(self.ptr))

    def span(self) -> Span[UInt8, ImmAnyOrigin]:
        if self.ptr == 0 or self.length == 0:
            return Span[UInt8, ImmAnyOrigin]()
        return Span[UInt8, ImmAnyOrigin](unsafe_ptr=self._bytes().as_imm(), length=Int(self.length))

    def set(
        mut self,
        alloc_fn: AllocPagesFn,
        free_fn: FreePagesFn,
        section: Span[UInt8, ImmAnyOrigin],
    ) -> Bool:
        if len(section) == 0:
            self.length = 0
            return True
        var size = UInt64(len(section))
        if size > WORKBENCH_MAX_OVERRIDE_BYTES:
            return False
        var table = MsceneOverrideTable(section, 0)
        if not mscene_open_overrides_span(section, table).is_ok():
            return False
        var old_ptr = self.ptr
        var old_cap = self.cap
        if size > self.cap:
            var need = (size + 4095) & ~UInt64(4095)
            var mem = alloc_fn(need, 64)
            if not mem:
                return False
            self.ptr = UInt64(Int(mem.value()))
            self.cap = need
        var dst = self._bytes()
        for i in range(len(section)):
            dst[unsafe_offset=i] = section[i]
        # `section` may be the span of the buffer that this replaces.
        if self.ptr != old_ptr:
            free_pages(free_fn, old_ptr, old_cap)
        self.length = size
        return True


struct EditorWorldState(Movable):
    """PAL-owned persistent Godot-class Workbench + World preserved across hot-reloads."""
    var schema_hash: UInt64
    var reload_count: UInt32
    var mode: UInt32
    var last_fb_width: UInt32
    var last_fb_height: UInt32
    var selected_entity_id: UInt64
    var hovered_entity_id: UInt64
    var layout_dirty: UInt32
    # Primitives in each slice of the double-buffered UI, 0 until a tick without changes builds it. A tick can only write
    # the slice of its frame, and one that moves an object still draws the gizmo at the old position.
    var ui_counts: StaticTuple[UInt32, 2]
    var atlas_uploaded: UInt32
    var ui_atlas_ptr: UInt64
    var ui_atlas_bytes: UInt64

    var left_w: Float32
    var right_w: Float32
    var bottom_h: Float32
    var left_collapsed: UInt32
    var right_collapsed: UInt32
    var viewport_maximized: UInt32
    var view_mode: UInt32
    var inspector_section: UInt32
    var material_preview: UInt32
    var shortcuts_open: UInt32
    var ortho_zoom: Float32
    var ortho_pan_x: Float32
    var ortho_pan_y: Float32
    var custom_accent_rgba: UInt32
    var accent_picker: UiColorPickerState
    var mat_tint_rgba: UInt32
    var mat_picker: UiColorPickerState
    var ai: AiUiState
    var tree_scroll: UiScrollState
    var insp_scroll: UiScrollState
    var tree_search_buf: StaticTuple[UInt8, 64]
    var tree_search_len: Int32
    var collapsed_bits: StaticTuple[UInt64, EXPANDED_WORDS]
    var comp_collapsed_mask: UInt64

    var gizmo_mode: UInt32
    var gizmo_hover_axis: UInt32
    var gizmo_drag_axis: UInt32
    var gizmo_drag_start_mx: Float32
    var gizmo_drag_start_my: Float32
    var gizmo_drag_start_x: Float32
    var gizmo_drag_start_y: Float32
    var gizmo_drag_start_z: Float32
    var gizmo_drag_start_yaw: Float32
    var gizmo_drag_from: EntityFrame
    var gizmo_drag_angle: Float32
    var gizmo_drag_turn: Float32
    var gizmo_axis_sx: Float32
    var gizmo_axis_sy: Float32
    var gizmo_axis2_sx: Float32
    var gizmo_axis2_sy: Float32
    var vp_drag_mode: ViewportDrag
    var vp_drag_last_x: Float32
    var vp_drag_last_y: Float32
    var systems_generation: UInt32
    var systems_refused: Bool
    var play_keys: InputActionMap
    var keys_held_mask: UInt32
    var pending_pick_click: UInt32
    var last_cam: CameraDataGPU

    var pie_snapshot_ptr: UInt64
    var pie_snapshot_cap: UInt64
    var pie_authored: World
    var pie_saved_selected: UInt64
    var pie_physics_enabled: UInt32
    var pie_tick: UInt64
    var pie_sim_time_s: Float64
    var pie_scrub: Optional[PlayScrubTimeline]
    var hud_buffer: HudBuffer
    var physics: PhysicsWorld
    var audio: MalphasAudioWorld

    var status_buf: StaticTuple[UInt8, 96]
    var status_len: Int32

    var now_s: Float32
    var console_open: UInt32
    var bottom_tab: UInt32
    var profiler_open: UInt32
    var console_h: Float32
    var history_scroll: UiScrollState
    var console_scroll: UiScrollState
    var asset_scroll: UiScrollState
    var asset_filter: UInt32
    var asset_search_buf: StaticTuple[UInt8, 64]
    var asset_search_len: Int32
    var asset_spawn_seq: UInt32
    var spawn_cursor: UInt32
    var asset_drag_active: UInt32
    var asset_drag_idx: Int32
    var asset_drag_wx: Float32
    var asset_drag_wy: Float32
    var asset_drag_wz: Float32
    var ecs_dag_built: UInt32
    var ecs_dag_waves: UInt32
    var ecs_dag_sys_count: UInt32
    var ecs_dag_wave_counts: StaticTuple[UInt8, 8]
    var pak_scanned: UInt32
    var pak_ok: UInt32
    var pak_entry_count: UInt32
    var pak_mesh_count: UInt32
    var pak_tex_count: UInt32
    var pak_mat_count: UInt32
    var pak_total_bytes: UInt64
    var pak_name_buf: StaticTuple[UInt8, 48]
    var pak_name_len: Int32
    var log_lines: StaticTuple[LogLine, LOG_CAP]
    var log_total: UInt32
    var log_errors: UInt32  # Errors logged since startup, including those dropped by the ring or Clear.

    var ctx_menu_open: UInt32
    var ctx_menu_x: Float32
    var ctx_menu_y: Float32
    var ctx_menu_eid: UInt64

    var app_menu_open: UInt32
    var create_menu_open: UInt32
    var add_comp_open: UInt32
    var cmd_palette_open: UInt32
    var cmd_palette_buf: StaticTuple[UInt8, 64]
    var cmd_palette_len: Int32
    var tree_filter_chip: UInt32
    var cam_anim_active: UInt32
    var cam_anim_goal_tx: Float32
    var cam_anim_goal_ty: Float32
    var cam_anim_goal_tz: Float32
    var cam_anim_goal_dist: Float32

    var meshes: MeshSources
    var tree_selection: TreeSelection
    var profiler_history: ProfilerHistory
    var materials: MaterialShelf
    var asset_shelf: AssetShelf
    var recent_projects: RecentProjects
    var project_request: StaticTuple[UInt8, 256]
    var document: SceneDocument
    var file_mode: UInt8
    var palette_row: Int
    var palette_first: Int
    var palette_count: Int
    # Remaining ticks of a step, and its held keys and modifiers in the layout of `InputActionMap.keys_down`.
    var pie_steps: UInt32
    var pie_step_keys: Array[UInt64, 4]
    var pie_step_mods: UInt32
    var pie_step_has_keys: Bool  # `play_keys` holds the keys of the last step instead of the user's.
    var pie_bounds: Bool
    var log_query: StaticTuple[UInt8, 64]
    var log_query_len: Int32
    var undo: UndoStack
    var checkpoints: CheckpointBank
    var ui_ctx: UiContext
    var ecs: World
    var skin: SkinRuntime
    var inspector_entity: UInt64
    var inspector_input: InspectorInput
    var previous_orbit: MsceneCamera
    var has_previous_orbit: Bool
    var scene_icons: Bool
    var grid_visible: Bool
    var snap_enabled: Bool
    var snap_level: UInt32
    var gizmo_local: Bool
    var gizmo_drag_entity: UInt64
    var gizmo_drag_mode: UInt32
    var tree_rows_ptr: UInt64
    var tree_rows_bytes: UInt64
    var tree_last_selection: UInt64
    var tree_keyboard: Bool
    var ux: WorkbenchUxState
    var editor_ids: EditorIdTable
    var prefab_overrides: SceneOverrideBuffer
    var anim_cues: AnimCueBank
    var acoustics_mounted: UInt8
    var workspace_loaded: UInt8
    var recovery: RecoverySession
    var layout_save_timer_s: Float32
    var layout_last_hash: UInt64
    var glb_imported: Bool

    def __init__(out self):
        self.schema_hash = WORKBENCH_SCHEMA_HASH
        self.reload_count = 0
        self.mode = EDITOR_MODE_EDIT
        self.last_fb_width = 0
        self.last_fb_height = 0
        self.selected_entity_id = INVALID_ENTITY
        self.hovered_entity_id = INVALID_ENTITY
        self.layout_dirty = 1
        self.ui_counts = StaticTuple[UInt32, 2](fill=0)
        self.atlas_uploaded = 0
        self.ui_atlas_ptr = 0
        self.ui_atlas_bytes = 0
        self.left_w = 248.0
        self.right_w = 308.0
        self.bottom_h = 28.0
        self.left_collapsed = 0
        self.right_collapsed = 0
        self.viewport_maximized = 0
        self.view_mode = VIEW_MODE_3D
        self.inspector_section = 0
        self.material_preview = 0
        self.shortcuts_open = 0
        self.ortho_zoom = 3.6
        self.ortho_pan_x = 0.0
        self.ortho_pan_y = 0.85
        self.custom_accent_rgba = 0
        self.accent_picker = UiColorPickerState()
        self.mat_tint_rgba = rgba8(16, 185, 129)
        self.mat_picker = UiColorPickerState()
        self.ai = AiUiState()
        self.tree_scroll = UiScrollState.init()
        self.insp_scroll = UiScrollState.init()
        self.tree_search_buf = StaticTuple[UInt8, 64](fill=0)
        self.tree_search_len = 0
        self.collapsed_bits = StaticTuple[UInt64, EXPANDED_WORDS](fill=0)
        self.comp_collapsed_mask = 0
        self.gizmo_mode = GIZMO_MODE_MOVE
        self.gizmo_hover_axis = GIZMO_AXIS_NONE
        self.gizmo_drag_axis = GIZMO_AXIS_NONE
        self.gizmo_drag_start_mx = 0.0
        self.gizmo_drag_start_my = 0.0
        self.gizmo_drag_start_x = 0.0
        self.gizmo_drag_start_y = 0.0
        self.gizmo_drag_start_z = 0.0
        self.gizmo_drag_start_yaw = 0.0
        self.gizmo_drag_from = EntityFrame.turned(Vec3f(0, 0, 0), Quat.identity())
        self.gizmo_drag_angle = 0.0
        self.gizmo_drag_turn = 0.0
        self.gizmo_axis_sx = 1.0
        self.gizmo_axis_sy = 0.0
        self.gizmo_axis2_sx = 0.0
        self.gizmo_axis2_sy = 1.0
        self.vp_drag_mode = ViewportDrag.none
        self.vp_drag_last_x = 0.0
        self.vp_drag_last_y = 0.0
        self.systems_generation = 0
        self.systems_refused = False
        self.play_keys = make_third_person_input_map()
        self.keys_held_mask = 0
        self.pending_pick_click = 0
        self.last_cam = CameraDataGPU.identity()
        self.pie_snapshot_ptr = 0
        self.pie_snapshot_cap = 0
        self.pie_authored = World.empty()
        self.hud_buffer = HudBuffer()
        self.pie_saved_selected = INVALID_ENTITY
        self.pie_physics_enabled = 1
        self.pie_tick = 0
        self.pie_sim_time_s = 0.0
        self.pie_scrub = None
        self.physics = PhysicsWorld.empty()
        self.audio = MalphasAudioWorld.empty()
        self.status_buf = StaticTuple[UInt8, 96](fill=0)
        self.status_len = 0
        self.now_s = 0.0
        self.console_open = 0
        self.bottom_tab = BOTTOM_TAB_CONSOLE
        self.profiler_open = 0
        self.console_h = 168.0
        self.history_scroll = UiScrollState.init()
        self.console_scroll = UiScrollState.init()
        self.asset_scroll = UiScrollState.init()
        self.asset_filter = ASSET_FILTER_ALL
        self.asset_search_buf = StaticTuple[UInt8, 64](fill=0)
        self.asset_search_len = 0
        self.asset_spawn_seq = 0
        self.spawn_cursor = 0
        self.asset_drag_active = 0
        self.asset_drag_idx = -1
        self.asset_drag_wx = 0.0
        self.asset_drag_wy = 0.75
        self.asset_drag_wz = 0.0
        self.ecs_dag_built = 0
        self.ecs_dag_waves = 0
        self.ecs_dag_sys_count = 0
        self.ecs_dag_wave_counts = StaticTuple[UInt8, 8](fill=0)
        self.pak_scanned = 0
        self.pak_ok = 0
        self.pak_entry_count = 0
        self.pak_mesh_count = 0
        self.pak_tex_count = 0
        self.pak_mat_count = 0
        self.pak_total_bytes = 0
        self.pak_name_buf = StaticTuple[UInt8, 48](fill=0)
        self.pak_name_len = 0
        self.log_lines = StaticTuple[LogLine, LOG_CAP](fill=LogLine.empty())
        self.log_total = 0
        self.log_errors = 0
        self.ctx_menu_open = 0
        self.ctx_menu_x = 0.0
        self.ctx_menu_y = 0.0
        self.ctx_menu_eid = INVALID_ENTITY
        self.app_menu_open = 0
        self.create_menu_open = 0
        self.add_comp_open = 0
        self.cmd_palette_open = 0
        self.cmd_palette_buf = StaticTuple[UInt8, 64](fill=0)
        self.cmd_palette_len = 0
        self.tree_filter_chip = TREE_FILTER_ALL
        self.cam_anim_active = 0
        self.cam_anim_goal_tx = 0.18
        self.cam_anim_goal_ty = 1.08
        self.cam_anim_goal_tz = -0.45
        self.cam_anim_goal_dist = 6.05
        self.meshes = MeshSources()
        self.tree_selection = TreeSelection()
        self.profiler_history = ProfilerHistory()
        self.materials = MaterialShelf()
        self.asset_shelf = AssetShelf()
        self.recent_projects = RecentProjects.empty()
        self.editor_ids = EditorIdTable()
        self.prefab_overrides = SceneOverrideBuffer()
        self.anim_cues = AnimCueBank()
        self.project_request = StaticTuple[UInt8, 256](fill=0)
        self.document = SceneDocument.empty()
        self.file_mode = 0
        self.palette_row = 0
        self.palette_first = 0
        self.palette_count = 0
        self.pie_steps = 0
        self.pie_step_keys = Array[UInt64, 4](fill=0)
        self.pie_step_mods = 0
        self.pie_step_has_keys = False
        self.pie_bounds = False
        self.log_query = StaticTuple[UInt8, 64](fill=0)
        self.log_query_len = 0
        self.undo = UndoStack()
        self.checkpoints = CheckpointBank()
        self.ui_ctx = UiContext()
        self.ecs = World.empty()
        self.skin = SkinRuntime.empty()
        self.inspector_entity = INVALID_ENTITY
        self.inspector_input = InspectorInput()
        self.previous_orbit = MsceneCamera.default()
        self.has_previous_orbit = False
        self.scene_icons = True
        self.grid_visible = True
        self.snap_enabled = False
        self.snap_level = 1
        self.gizmo_local = False
        self.gizmo_drag_entity = INVALID_ENTITY
        self.gizmo_drag_mode = GIZMO_MODE_MOVE
        self.tree_rows_ptr = 0
        self.tree_rows_bytes = 0
        self.tree_last_selection = INVALID_ENTITY
        self.tree_keyboard = False
        self.ux = WorkbenchUxState.empty()
        self.acoustics_mounted = 0
        self.workspace_loaded = 0
        self.recovery = RecoverySession()
        self.layout_save_timer_s = 0.0
        self.layout_last_hash = 0
        self.glb_imported = False


@always_inline
def editor_is_expanded(state: EditorWorldState, entity_id: UInt64) -> Bool:
    var idx = Int(entity_index(entity_id))
    var word = idx >> 6
    if word < 0 or word >= EXPANDED_WORDS:
        return True
    return ((state.collapsed_bits[word] >> UInt64(idx & 63)) & 1) == 0


@always_inline
def editor_set_expanded(mut state: EditorWorldState, entity_id: UInt64, expanded: Bool):
    var idx = Int(entity_index(entity_id))
    var word = idx >> 6
    if word < 0 or word >= EXPANDED_WORDS:
        return
    var bit = UInt64(1) << UInt64(idx & 63)
    if expanded:
        state.collapsed_bits[word] = state.collapsed_bits[word] & ~bit
    else:
        state.collapsed_bits[word] = state.collapsed_bits[word] | bit


@always_inline
def editor_toggle_expanded(mut state: EditorWorldState, entity_id: UInt64):
    editor_set_expanded(state, entity_id, not editor_is_expanded(state, entity_id))


def editor_log(mut state: EditorWorldState, level: UInt8, msg: StringSpan):
    """Appends a timestamped entry to the fixed Console ring buffer (oldest overwritten)."""
    var line = LogLine.empty()
    var b = msg.as_bytes()
    var n = min(len(b), LOG_TEXT_CAP)
    for i in range(n):
        line.text[i] = b[i]
    line.length = UInt8(n)
    append_log_line(state, level, line)


def append_log_line(mut state: EditorWorldState, level: UInt8, var line: LogLine):
    line.level = level
    line.time_s = state.now_s
    state.log_lines[Int(state.log_total % UInt32(LOG_CAP))] = line
    state.log_total += 1
    if level == LOG_ERR:
        state.log_errors += 1
    if state.console_open != 0:
        state.console_scroll.scroll_y = 1e9  # follow tail; clamped by ui_scroll_begin


@always_inline
def editor_log_count(state: EditorWorldState) -> Int:
    return min(Int(state.log_total), LOG_CAP)


@always_inline
def editor_log_at(state: EditorWorldState, i: Int) -> LogLine:
    """i = 0 is the oldest retained entry."""
    var first = Int(state.log_total) - editor_log_count(state)
    return state.log_lines[(first + i) % LOG_CAP]


def editor_set_status(mut state: EditorWorldState, msg: StringSpan, level: UInt8 = LOG_INFO):
    var b = msg.as_bytes()
    var n = min(len(b), 95)
    for i in range(n):
        state.status_buf[i] = b[i]
    state.status_buf[n] = 0
    state.status_len = Int32(n)
    editor_log(state, level, msg)


def editor_toggle_theme(mut state: EditorWorldState):
    var light = not state.ui_ctx.theme.is_light
    ui_set_theme(state.ui_ctx, light, state.ui_ctx.theme.accent_id, state.custom_accent_rgba)
    state.layout_dirty = 1
    editor_set_status(state, "Theme: Light" if light else "Theme: Dark")


def editor_set_custom_accent(mut state: EditorWorldState, rgba: UInt32):
    state.custom_accent_rgba = rgba
    ui_set_theme(state.ui_ctx, state.ui_ctx.theme.is_light, state.ui_ctx.theme.accent_id, rgba)
    state.layout_dirty = 1


def editor_cycle_accent(mut state: EditorWorldState):
    var nxt = (state.ui_ctx.theme.accent_id + 1) % ACCENT_COUNT
    state.custom_accent_rgba = 0
    ui_set_theme(state.ui_ctx, state.ui_ctx.theme.is_light, nxt, 0)
    state.layout_dirty = 1
    if nxt == 0:
        editor_set_status(state, "Accent: Cobalt")
    elif nxt == 1:
        editor_set_status(state, "Accent: Steel")
    elif nxt == 2:
        editor_set_status(state, "Accent: Amber")
    elif nxt == 3:
        editor_set_status(state, "Accent: Sage")
    else:
        editor_set_status(state, "Accent: Crimson")


def ai_chat_append_bytes(
    mut state: EditorWorldState,
    role: UInt8,
    ptr: Pointer[UInt8, ImmAnyOrigin],
    length: Int,
):
    if length <= 0:
        return
    var msg = AiChatMessage.empty()
    var n = min(length, AI_MSG_CAP - 1)
    for i in range(n):
        var ch = ptr[unsafe_offset=i]
        msg.text[i] = 32 if (ch == 10 or ch == 13 or ch == 9) else ch
    msg.length = UInt16(n)
    msg.role = role
    msg.time_s = state.now_s
    state.ai.messages[Int(state.ai.msg_total % UInt32(AI_CHAT_CAP))] = msg
    state.ai.msg_total += 1
    state.ai.scroll.scroll_y = 1e9
    state.layout_dirty = 1


def ai_chat_append_str(mut state: EditorWorldState, role: UInt8, text: StringSpan):
    ai_chat_append_bytes(state, role, text.unsafe_ptr(), text.byte_length())


@always_inline
def ai_chat_count(state: EditorWorldState) -> Int:
    return min(Int(state.ai.msg_total), AI_CHAT_CAP)


@always_inline
def ai_chat_at(state: EditorWorldState, i: Int) -> AiChatMessage:
    var first = Int(state.ai.msg_total) - ai_chat_count(state)
    return state.ai.messages[(first + i) % AI_CHAT_CAP]


def editor_overrides_set(
    mut state: EditorWorldState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    section: Span[UInt8, ImmAnyOrigin],
) -> Bool:
    """Validates and retains an encoded MSCNOVR1 override section for subsequent saves."""
    return state.prefab_overrides.set(alloc_fn, free_fn, section)


def editor_overrides_clear(mut state: EditorWorldState):
    """Clears any retained prefab overrides without changing SceneDocument layout."""
    state.prefab_overrides.clear()


@always_inline
def editor_overrides_span(state: EditorWorldState) -> Span[UInt8, ImmAnyOrigin]:
    """Returns the retained MSCNOVR1 override section, or an empty span when none exist."""
    return state.prefab_overrides.span()
