from std.utils import StaticTuple
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import SLAB_SMALL_BYTES, SLAB_SMALL_2K_BYTES, SLAB_MEDIUM_BYTES
from ecs.world import (
    EcsWorld,
    PREFAB_MONOLITH,
    PREFAB_AMBER,
    PREFAB_EMERALD,
    PREFAB_PEDESTAL,
)
from rhi.planner import CameraDataGPU
from ui.ui import (
    ACCENT_COUNT,
    UiContext,
    UiRect,
    UiScrollState,
    ui_emit_bytes_ctx,
    ui_format_f32_into,
    ui_measure_bytes_px,
    ui_set_theme,
)

# Strictly isolated Editor state module: NEVER imported by runtime or entry_player.mojo.
comptime WORKBENCH_SCHEMA_HASH: UInt64 = 0x6D616C7068617305
comptime HIERARCHY_SCHEMA_HASH: UInt64 = 0x6869657261726304

comptime EDITOR_MODE_EDIT: UInt32 = 0
comptime EDITOR_MODE_PLAY: UInt32 = 1
comptime EDITOR_MODE_PAUSED: UInt32 = 2

comptime GIZMO_MODE_MOVE: UInt32 = 0
comptime GIZMO_MODE_ROTATE: UInt32 = 1
comptime GIZMO_MODE_SCALE: UInt32 = 2

comptime GIZMO_AXIS_NONE: UInt32 = 0
comptime GIZMO_AXIS_X: UInt32 = 1
comptime GIZMO_AXIS_Y: UInt32 = 2
comptime GIZMO_AXIS_Z: UInt32 = 3

comptime VP_DRAG_NONE: UInt32 = 0
comptime VP_DRAG_ORBIT: UInt32 = 1
comptime VP_DRAG_PAN: UInt32 = 2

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

comptime UNDO_MAX_SLOTS: Int = 32
comptime UNDO_DEFAULT_SNAP_BYTES: UInt64 = 65536
comptime UNDO_MAX_SNAP_BYTES: UInt64 = 4194304
comptime PIE_DEFAULT_SNAP_BYTES: UInt64 = 131072
comptime EXPANDED_WORDS: Int = 64

comptime LOG_INFO: UInt8 = 0
comptime LOG_WARN: UInt8 = 1
comptime LOG_ERR: UInt8 = 2
comptime LOG_CAP: Int = 64
comptime LOG_TEXT_CAP: Int = 80


@fieldwise_init
struct LogLine(TrivialRegisterPassable):
    """One timestamped, leveled Console entry (fixed-size, zero-alloc)."""
    var text: StaticTuple[UInt8, LOG_TEXT_CAP]
    var length: UInt8
    var level: UInt8
    var time_s: Float32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(StaticTuple[UInt8, LOG_TEXT_CAP](fill=0), 0, LOG_INFO, 0.0)


@fieldwise_init
struct UndoEntry(TrivialRegisterPassable):
    """One PAL-backed exact-handle binary snapshot entry in the Undo/Redo timeline."""
    var buf_ptr: UInt64
    var buf_cap: UInt64
    var byte_len: UInt64
    var selected_eid: UInt64
    var merge_key: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, INVALID_ENTITY, 0)


struct UndoStack(Copyable, Movable):
    """Fixed-capacity PAL-backed binary snapshot Undo/Redo stack with drag coalescing."""
    var entries: StaticTuple[UndoEntry, UNDO_MAX_SLOTS]
    var count: Int32
    var cursor: Int32

    def __init__(out self):
        self.entries = StaticTuple[UndoEntry, UNDO_MAX_SLOTS](fill=UndoEntry.empty())
        self.count = 0
        self.cursor = -1


struct EditorWorldState(Copyable, Movable):
    """PAL-owned persistent Godot-class Workbench + EcsWorld preserved across hot-reloads."""
    var schema_hash: UInt64
    var reload_count: UInt32
    var mode: UInt32
    var last_fb_width: UInt32
    var last_fb_height: UInt32
    var selected_entity_id: UInt64
    var hovered_entity_id: UInt64
    var show_light_guide_lobes: UInt32
    var layout_dirty: UInt32
    var atlas_uploaded: UInt32
    var ui_atlas_ptr: UInt64
    var ui_atlas_bytes: UInt64

    var left_w: Float32
    var right_w: Float32
    var bottom_h: Float32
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
    var gizmo_axis_sx: Float32
    var gizmo_axis_sy: Float32
    var vp_drag_mode: UInt32
    var vp_drag_last_x: Float32
    var vp_drag_last_y: Float32
    var keys_held_mask: UInt32
    var pending_pick_click: UInt32
    var last_cam: CameraDataGPU

    var pie_snapshot_ptr: UInt64
    var pie_snapshot_cap: UInt64
    var pie_snapshot_len: UInt64
    var pie_saved_selected: UInt64
    var pie_saved_yaw: Float32
    var pie_saved_pitch: Float32
    var pie_saved_dist: Float32
    var pie_saved_tx: Float32
    var pie_saved_ty: Float32
    var pie_saved_tz: Float32

    var status_buf: StaticTuple[UInt8, 96]
    var status_len: Int32

    var now_s: Float32
    var console_open: UInt32
    var console_h: Float32
    var console_scroll: UiScrollState
    var log_lines: StaticTuple[LogLine, LOG_CAP]
    var log_total: UInt32

    var undo: UndoStack
    var ui_ctx: UiContext
    var ecs: EcsWorld

    def __init__(out self):
        self.schema_hash = WORKBENCH_SCHEMA_HASH
        self.reload_count = 0
        self.mode = EDITOR_MODE_EDIT
        self.last_fb_width = 0
        self.last_fb_height = 0
        self.selected_entity_id = INVALID_ENTITY
        self.hovered_entity_id = INVALID_ENTITY
        self.show_light_guide_lobes = 0
        self.layout_dirty = 1
        self.atlas_uploaded = 0
        self.ui_atlas_ptr = 0
        self.ui_atlas_bytes = 0
        self.left_w = 264.0
        self.right_w = 324.0
        self.bottom_h = 28.0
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
        self.gizmo_axis_sx = 1.0
        self.gizmo_axis_sy = 0.0
        self.vp_drag_mode = VP_DRAG_NONE
        self.vp_drag_last_x = 0.0
        self.vp_drag_last_y = 0.0
        self.keys_held_mask = 0
        self.pending_pick_click = 0
        self.last_cam = CameraDataGPU.identity()
        self.pie_snapshot_ptr = 0
        self.pie_snapshot_cap = 0
        self.pie_snapshot_len = 0
        self.pie_saved_selected = INVALID_ENTITY
        self.pie_saved_yaw = 0.048
        self.pie_saved_pitch = 0.34
        self.pie_saved_dist = 6.70
        self.pie_saved_tx = 0.0
        self.pie_saved_ty = 0.72
        self.pie_saved_tz = 0.0
        self.status_buf = StaticTuple[UInt8, 96](fill=0)
        self.status_len = 0
        self.now_s = 0.0
        self.console_open = 0
        self.console_h = 176.0
        self.console_scroll = UiScrollState.init()
        self.log_lines = StaticTuple[LogLine, LOG_CAP](fill=LogLine.empty())
        self.log_total = 0
        self.undo = UndoStack()
        self.ui_ctx = UiContext()
        self.ecs = EcsWorld.empty()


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


def editor_log(mut state: EditorWorldState, level: UInt8, msg: StringSlice):
    """Appends a timestamped entry to the fixed Console ring buffer (oldest overwritten)."""
    var line = LogLine.empty()
    var b = msg.as_bytes()
    var n = min(len(b), LOG_TEXT_CAP)
    for i in range(n):
        line.text[i] = b[i]
    line.length = UInt8(n)
    line.level = level
    line.time_s = state.now_s
    state.log_lines[Int(state.log_total % UInt32(LOG_CAP))] = line
    state.log_total += 1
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


def editor_set_status(mut state: EditorWorldState, msg: StringSlice, level: UInt8 = LOG_INFO):
    var b = msg.as_bytes()
    var n = min(len(b), 95)
    for i in range(n):
        state.status_buf[i] = b[i]
    state.status_buf[n] = 0
    state.status_len = Int32(n)
    editor_log(state, level, msg)


def editor_toggle_theme(mut state: EditorWorldState):
    var light = not state.ui_ctx.theme.is_light
    ui_set_theme(state.ui_ctx, light, state.ui_ctx.theme.accent_id)
    state.layout_dirty = 1
    editor_set_status(state, "Theme: Light" if light else "Theme: Dark")


def editor_cycle_accent(mut state: EditorWorldState):
    var nxt = (state.ui_ctx.theme.accent_id + 1) % ACCENT_COUNT
    ui_set_theme(state.ui_ctx, state.ui_ctx.theme.is_light, nxt)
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


# =========================================================================
# Freestanding Zero-Alloc ASCII Formatting & Label Helpers
# =========================================================================
@always_inline
def fmt_str(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, s: StringSlice):
    var b = s.as_bytes()
    var n = min(len(b), max(cap - pos, 0))
    for i in range(n):
        buf[unsafe_offset=pos + i] = b[i]
    pos += n


@always_inline
def fmt_string(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, s: String):
    var b = s.as_bytes()
    var n = min(len(b), max(cap - pos, 0))
    for i in range(n):
        buf[unsafe_offset=pos + i] = b[i]
    pos += n


@always_inline
def fmt_bytes(
    buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int,
    src: Pointer[UInt8, ImmutAnyOrigin], src_len: Int,
):
    var n = min(max(src_len, 0), max(cap - pos, 0))
    for i in range(n):
        buf[unsafe_offset=pos + i] = src[unsafe_offset=i]
    pos += n


def fmt_u64(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, val: UInt64):
    if pos >= cap:
        return
    if val == 0:
        buf[unsafe_offset=pos] = 48
        pos += 1
        return
    var rev = StaticTuple[UInt8, 24](fill=0)
    var tmp = val
    var n = 0
    while tmp > 0 and n < 24:
        rev[n] = UInt8(48 + Int(tmp % 10))
        tmp //= 10
        n += 1
    for i in range(n):
        if pos < cap:
            buf[unsafe_offset=pos] = rev[n - 1 - i]
            pos += 1


def fmt_i32(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, val: Int32):
    if val < 0:
        if pos < cap:
            buf[unsafe_offset=pos] = 45
            pos += 1
        fmt_u64(buf, pos, cap, UInt64(-Int64(val)))
    else:
        fmt_u64(buf, pos, cap, UInt64(val))


def fmt_f32(buf: Pointer[UInt8, MutUntrackedOrigin], mut pos: Int, cap: Int, val: Float32, decimals: Int = 2):
    if pos >= cap:
        return
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf) + pos)
    pos += ui_format_f32_into(val, decimals, dst, cap - pos)


@always_inline
def _ascii_lower(c: UInt8) -> UInt8:
    return c + 32 if (c >= 65 and c <= 90) else c


def ascii_contains_ci(
    hay_ptr: Pointer[UInt8, ImmutAnyOrigin], hay_len: Int,
    needle_ptr: Pointer[UInt8, ImmutAnyOrigin], needle_len: Int,
) -> Bool:
    if needle_len <= 0:
        return True
    if hay_len < needle_len:
        return False
    for i in range(hay_len - needle_len + 1):
        var ok = True
        for j in range(needle_len):
            if _ascii_lower(hay_ptr[unsafe_offset=i + j]) != _ascii_lower(needle_ptr[unsafe_offset=j]):
                ok = False
                break
        if ok:
            return True
    return False


def ui_label_bytes(
    mut ctx: UiContext, rect: UiRect,
    bytes_ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int,
    color_rgba8: UInt32 = 0, font_size: Float32 = 0.0,
    align_right: Bool = False, align_center: Bool = False,
):
    if length <= 0 or not ctx.clip.rect_visible(rect):
        return
    var fs = ctx.theme.font_sm if font_size <= 0.0 else font_size
    var col = ctx.theme.text_primary if color_rgba8 == 0 else color_rgba8
    var tw = ui_measure_bytes_px(bytes_ptr, length, fs)
    var tx = rect.x
    if align_center:
        tx = rect.x + max((rect.w - tw) * 0.5, Float32(0.0))
    elif align_right:
        tx = rect.x + max(rect.w - tw, Float32(0.0))
    var ty = rect.y + (rect.h - fs) * 0.5
    var cl = ctx.clip.current().intersect(rect)
    _ = ui_emit_bytes_ctx(ctx, tx, ty, bytes_ptr, length, fs, col, cl)


@always_inline
def prefab_display_name(prefab_id: UInt32) -> String:
    if prefab_id == PREFAB_MONOLITH:
        return String("Monolith")
    if prefab_id == PREFAB_AMBER:
        return String("Amber")
    if prefab_id == PREFAB_EMERALD:
        return String("Emerald")
    if prefab_id == PREFAB_PEDESTAL:
        return String("Pedestal")
    return String("Entity")


@always_inline
def slab_tier_name(slab_bytes: UInt32) -> String:
    if Int(slab_bytes) <= SLAB_SMALL_BYTES:
        return String("1K")
    if Int(slab_bytes) <= SLAB_SMALL_2K_BYTES:
        return String("2K")
    if Int(slab_bytes) <= SLAB_MEDIUM_BYTES:
        return String("4K")
    return String("16K")
