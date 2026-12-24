"""Format scene names for the tree and inspector without changing stored names."""

from ecs.registry import FieldDesc
from ui.ui import UiContext, UiRect, ui_measure_bytes_ctx, ui_measure_text_ctx, ui_tooltip
from workbench.state_fmt import fmt_str, ui_label_bytes
from scene.scene_components import (
    COLLIDER_BOX, COLLIDER_CAPSULE, COLLIDER_MESH, COLLIDER_NONE, COLLIDER_SPHERE, SceneCompIds, LIGHT_KIND_AREA, LIGHT_KIND_DIRECTIONAL, LIGHT_KIND_POINT, LIGHT_KIND_SPOT,
    PROJ_ORTHOGRAPHIC, PROJ_PERSPECTIVE, SKY_MODE_ATMOSPHERE, SKY_MODE_DUSK,
    SKY_MODE_STUDIO, TONEMAP_ACES, TONEMAP_AGX, TONEMAP_NEUTRAL,
)


def field_named(fd: FieldDesc, name: StringSpan) -> Bool:
    var chars = name.as_bytes()
    if Int(fd.name_len) != len(chars):
        return False
    for i in range(len(chars)):
        if fd.name_byte(i) != chars[i]:
            return False
    return True


@always_inline
def scene_choice(fd: FieldDesc, value: UInt32) -> String:
    if field_named(fd, "shape"):
        if value == COLLIDER_MESH: return String("From the mesh")
        if value == COLLIDER_BOX: return String("Box")
        if value == COLLIDER_SPHERE: return String("Sphere")
        if value == COLLIDER_CAPSULE: return String("Capsule")
        if value == COLLIDER_NONE: return String("None")
    if field_named(fd, "alpha_mode"):
        if value == 0: return String("Opaque")
        if value == 1: return String("Mask")
        if value == 2: return String("Blend")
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
    var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr()))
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
    ui_label_bytes(ctx, area, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr)), n, color, th.font_sm)
    _ = buf.unsafe_ptr()


def inspector_field_name(fd: FieldDesc, out_buf: Pointer[UInt8, MutUntrackedOrigin], light: Bool = False) -> Int:
    var written = 0
    if field_named(fd, "proj_kind"): fmt_str(out_buf, written, 31, "Projection")
    elif field_named(fd, "packed_meta"): fmt_str(out_buf, written, 31, "Base material")
    elif field_named(fd, "albedo_r"): fmt_str(out_buf, written, 31, "Albedo tint R")
    elif field_named(fd, "albedo_g"): fmt_str(out_buf, written, 31, "Albedo tint G")
    elif field_named(fd, "albedo_b"): fmt_str(out_buf, written, 31, "Albedo tint B")
    elif field_named(fd, "ao_strength"): fmt_str(out_buf, written, 31, "AO strength")
    elif field_named(fd, "uv_scale"): fmt_str(out_buf, written, 31, "UV scale")
    elif field_named(fd, "emissive_strength"): fmt_str(out_buf, written, 31, "Strength")
    elif field_named(fd, "kind"): fmt_str(out_buf, written, 31, "Light type")
    elif field_named(fd, "fov_deg"): fmt_str(out_buf, written, 31, "Field of view (deg)")
    elif field_named(fd, "tonemap_mode"): fmt_str(out_buf, written, 31, "Tone mapping")
    elif field_named(fd, "exposure_ev100"): fmt_str(out_buf, written, 31, "Exposure (EV100)")
    elif field_named(fd, "sun_elevation_deg"): fmt_str(out_buf, written, 31, "Sun height (deg)")
    elif field_named(fd, "sun_azimuth_deg"): fmt_str(out_buf, written, 31, "Sun angle (deg)")
    elif field_named(fd, "yaw"): fmt_str(out_buf, written, 31, "Rotation yaw pitch roll")
    elif field_named(fd, "pitch"): fmt_str(out_buf, written, 31, "Pitch (rad)")
    elif light and field_named(fd, "flags"): fmt_str(out_buf, written, 31, "Enabled Cast shadows")
    elif light and field_named(fd, "inner_cos"): fmt_str(out_buf, written, 31, "Inner cone (deg)")
    elif light and field_named(fd, "outer_cos"): fmt_str(out_buf, written, 31, "Outer cone (deg)")
    elif field_named(fd, "range"): fmt_str(out_buf, written, 31, "Range (m)")
    elif field_named(fd, "near_z"): fmt_str(out_buf, written, 31, "Near clip (units)")
    elif field_named(fd, "far_z"): fmt_str(out_buf, written, 31, "Far clip (units)")
    elif field_named(fd, "ortho_height"): fmt_str(out_buf, written, 31, "Ortho height (units)")
    elif field_named(fd, "dist"): fmt_str(out_buf, written, 31, "Distance (units)")
    elif field_named(fd, "sky_mode"): fmt_str(out_buf, written, 31, "Sky")
    elif field_named(fd, "size_x"): fmt_str(out_buf, written, 31, "Width (x size)")
    elif field_named(fd, "size_y"): fmt_str(out_buf, written, 31, "Height (x size)")
    elif field_named(fd, "size_z"): fmt_str(out_buf, written, 31, "Depth (x size)")
    elif field_named(fd, "mass"): fmt_str(out_buf, written, 31, "Mass (kg)")
    if written > 0:
        return written
    var n = min(Int(fd.name_len), 24)
    for i in range(n):
        var ch = fd.name_byte(i)
        if ch == 95:
            ch = 32
        elif i == 0 and ch >= 97 and ch <= 122:
            ch -= 32
        out_buf[unsafe_offset=i] = ch
    out_buf[unsafe_offset=n] = 0
    return n


@always_inline
def inspector_section_title(cid: Int, cids: SceneCompIds) -> String:
    if cid == 0: return String("Local position (units)")
    if cid == 1: return String("Velocity (units/s)")
    if cid == 2: return String("World (read only)")
    if cid == 3: return String("Scale / rotation")
    if cid == cids.light_cid: return String("Light")
    if cid == cids.material_cid: return String("Surface properties")
    if cid == cids.coverage_cid: return String("Alpha and transmission")
    if cid == cids.camera_cid: return String("Camera")
    if cid == cids.env_cid: return String("Environment")
    if cid == cids.animator_cid: return String("Animation")
    if cid == cids.collider_cid: return String("Collider")
    return String("")
