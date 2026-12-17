"""Format scene names for the tree and inspector without changing stored names."""

from ecs.registry import FieldDesc
from ui.ui import UiContext, UiRect, ui_measure_bytes_ctx, ui_measure_text_ctx, ui_tooltip
from workbench.state_fmt import fmt_str, ui_label_bytes
from scene.scene_components import (
    LIGHT_KIND_AREA, LIGHT_KIND_DIRECTIONAL, LIGHT_KIND_POINT, LIGHT_KIND_SPOT,
    PROJ_ORTHOGRAPHIC, PROJ_PERSPECTIVE, SKY_MODE_ATMOSPHERE, SKY_MODE_DUSK,
    SKY_MODE_STUDIO, TONEMAP_ACES, TONEMAP_AGX, TONEMAP_NEUTRAL,
)


def field_named(fd: FieldDesc, name: StringSlice) -> Bool:
    var chars = name.as_bytes()
    if Int(fd.name_len) != len(chars):
        return False
    for i in range(len(chars)):
        if fd.name_byte(i) != chars[i]:
            return False
    return True


@always_inline
def scene_choice(fd: FieldDesc, value: UInt32) -> String:
    if field_named(fd, "kind"):
        if value == LIGHT_KIND_DIRECTIONAL: return String("Directional")
        if value == LIGHT_KIND_POINT: return String("Point")
        if value == LIGHT_KIND_SPOT: return String("Spot")
        if value == LIGHT_KIND_AREA: return String("Area")
    elif field_named(fd, "proj_kind"):
        if value == PROJ_PERSPECTIVE: return String("Perspective")
        if value == PROJ_ORTHOGRAPHIC: return String("Orthographic")
    elif field_named(fd, "sky_mode"):
        if value == SKY_MODE_STUDIO: return String("Studio")
        if value == SKY_MODE_ATMOSPHERE: return String("Atmosphere")
        if value == SKY_MODE_DUSK: return String("Dusk")
    elif field_named(fd, "tonemap_mode"):
        if value == TONEMAP_AGX: return String("AgX")
        if value == TONEMAP_ACES: return String("ACES")
        if value == TONEMAP_NEUTRAL: return String("Neutral")
    return String("")


def draw_tree_name(
    mut ctx: UiContext, row: UiRect, depth: Int, badge_x: Float32, name: StaticString, color: UInt32,
):
    # Match the leading caret, icon and padding of the pinned Stolas tree row.
    var th = ctx.theme
    var x = row.x + Float32(depth) * th.tree_indent + th.scaled(14.0) + th.font_md + 3 * th.pad_xs
    var area = UiRect(x, row.y, max(badge_x - th.pad_xs - x, Float32(0)), row.h)
    var bytes = name.as_bytes()
    var src = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr()))
    if ui_measure_bytes_ctx(ctx, src, len(bytes), th.font_sm) <= area.w:
        ui_label_bytes(ctx, area, src, len(bytes), color, th.font_sm)
        return
    ui_tooltip(ctx, row, name)
    var room = area.w - ui_measure_text_ctx(ctx, String("..."), th.font_sm)
    if room < 0:
        return
    var buf = Array[UInt8, 64](fill=0)
    var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var n = 0
    fmt_str(ptr, n, 61, name)
    while n > 0:
        if n < len(bytes) and (bytes[n] & 0xC0) == 0x80:
            n -= 1
        elif ui_measure_bytes_ctx(ctx, src, n, th.font_sm) <= room:
            break
        else:
            n -= 1
    fmt_str(ptr, n, 64, "...")
    ui_label_bytes(ctx, area, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(ptr)), n, color, th.font_sm)
    _ = buf.unsafe_ptr()
