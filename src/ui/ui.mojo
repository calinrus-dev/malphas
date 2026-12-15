# Standalone Malphas GPU-Agnostic SDF/MTSDF UI Engine (`malphas_ui`) Facade.
# Zero dependencies on abi, math, ecs, rhi, sirius, vfs, editor, or pal.

from ui.primitive import (
    UI_KIND_RECT_SDF, UI_KIND_GLYPH_MTSDF, UI_KIND_VIEWPORT_HOLE,
    UI_KIND_LINE_SDF, UI_KIND_IMAGE_TEX, UI_FLAG_NONE, UI_FLAG_CLIP_ACTIVE,
    UIPrimitive, rgba8, rgba8_with_alpha, f32_to_fp16, fp16_to_f32, pack_fp16x2,
    verify_ui_layouts,
)
from ui.atlas import (
    UI_ATLAS_W, UI_ATLAS_H, UI_ATLAS_CELL, UI_ATLAS_BYTES,
    ICON_PLAY, ICON_PAUSE, ICON_STEP, ICON_UNDO, ICON_REDO, ICON_SAVE,
    ICON_LOAD, ICON_PLUS, ICON_TRASH, ICON_CARET_RIGHT, ICON_CARET_DOWN,
    ICON_SIRIUS, ICON_EYE, ICON_CUBE, ICON_GIZMO_MOVE, ICON_SEARCH,
    ICON_SOLID, ICON_CHECK,
    ICON_GIZMO_ROTATE, ICON_GIZMO_SCALE, ICON_EYE_OFF, ICON_THEME_MOON, ICON_THEME_SUN,
    ICON_ACCENT_DOT, ICON_CONSOLE, ICON_DUP, ICON_CHILD, ICON_STOP, ICON_GRID,
    ICON_AI_SPARK, ICON_SEND, ICON_QUEUE, ICON_STEER, ICON_SETTINGS,
    ICON_MAXIMIZE, ICON_RESTORE, ICON_PANEL_LEFT, ICON_PANEL_RIGHT,
    ICON_VIEW_3D, ICON_VIEW_2D, ICON_COLOR_PICK, ICON_KEYS, ICON_CODE,
    ICON_SPHERE, ICON_CAMERA, ICON_LIGHT, ICON_CLOSE,
    ICON_MALPHAS, ICON_TRANSFORM, ICON_VELOCITY, ICON_WORLD, ICON_RENDER,
    ICON_MATERIAL, ICON_PROFILER, ICON_ASSETS, ICON_GPU_SLOT, ICON_YAW,
    ICON_OPEN, ICON_LAST,
    GlyphMetric, UiFontMetrics, ui_build_embedded_sdf_atlas, ui_glyph_metric, ui_glyph_uv_fp16,
    ui_measure_bytes_px, ui_measure_text_px, ui_measure_bytes_px_ex, ui_measure_text_px_ex,
    ui_emit_text, ui_emit_text_bytes, ui_emit_text_ex, ui_emit_text_bytes_ex, ui_emit_icon,
)
from ui.theme import (
    ACCENT_EMERALD, ACCENT_COBALT, ACCENT_STEEL, ACCENT_AMBER, ACCENT_SAGE, ACCENT_CRIMSON, ACCENT_COUNT,
    UiTheme, ui_accent_rgba8, ui_mix_rgba8,
    ui_parse_hex_color, ui_format_hex_color, ui_hsv_to_rgba8, ui_rgba8_to_hsv,
)
from ui.input import (
    UI_EVENT_NONE, UI_EVENT_POINTER_MOV, UI_EVENT_POINTER_BTN, UI_EVENT_KEY,
    UI_EVENT_RESIZE, UI_EVENT_TEXT_CHAR, UI_EVENT_POINTER_SCROLL, UI_EVENT_KEY_UP,
    UI_KEY_ESC, UI_KEY_ENTER, UI_KEY_BACKSPACE, UI_KEY_DELETE, UI_KEY_TAB,
    UI_KEY_SPACE, UI_KEY_LEFT, UI_KEY_RIGHT, UI_KEY_UP, UI_KEY_DOWN,
    UI_KEY_HOME, UI_KEY_END, UI_MOD_SHIFT, UI_MOD_CTRL, UI_MOD_ALT,
    UI_BTN_LEFT, UI_BTN_MIDDLE, UI_BTN_RIGHT, UI_BTN_RELEASE_BIT,
    UI_CURSOR_DEFAULT, UI_CURSOR_POINTER, UI_CURSOR_TEXT,
    UI_CURSOR_RESIZE_EW, UI_CURSOR_RESIZE_NS, UI_CURSOR_GRAB,
    UI_CURSOR_GRABBING, UI_CURSOR_CROSSHAIR,
    UiInputEvent, TextEditState, UiInputState,
    ui_id, ui_id_u64, ui_format_f32_into, ui_parse_f32_bytes,
    ui_input_begin_frame, ui_input_process_text_edit, verify_ui_input_layouts,
)
from ui.layout import (
    UiAllocFn, UiFreeFn, UI_DIR_COL, UI_DIR_ROW,
    UiRect, UiSplit3, UiClipStack, UiCursor, UiScrollState, UiContext,
    ui_split_h, ui_split_v, ui_ctx_init, ui_ctx_destroy,
    ui_begin_frame, ui_end_frame, ui_push_prim, ui_set_theme,
    ui_emit_text_ctx, ui_emit_bytes_ctx, ui_emit_icon_ctx,
    ui_measure_text_ctx, ui_measure_bytes_ctx,
    ui_hit_test, ui_overlay_begin, ui_overlay_end,
    ui_begin_col, ui_begin_row, ui_end_container, ui_next_rect,
    ui_scroll_begin, ui_scroll_end,
)
from ui.widgets import (
    UiScrubResult, UiTreeRowResult,
    ui_panel, ui_label, ui_button, ui_icon_button, ui_toggle_pill, ui_tooltip,
    ui_splitter, ui_float_scrubber, ui_vec3_row, ui_checkbox,
    ui_text_input, ui_tree_row, ui_tab_item, ui_tab_bar,
    ui_context_menu_item, ui_line_2d,
)
from ui.color_picker import (
    UiColorPickerState, ui_color_picker, ui_segmented_3,
)


def verify_all_ui_layouts():
    verify_ui_layouts()
    verify_ui_input_layouts()
