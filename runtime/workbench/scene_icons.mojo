"""Scene symbols shared by hierarchy rows and creation menus."""

from ecs.archetype import entity_index
from ecs.slab import COMP_RENDER
from ecs.world import EcsWorld, ecs_get_planar_leaf_ptr
from scene.scene_components import (
    LIGHT_KIND_AREA, LIGHT_KIND_DIRECTIONAL, LIGHT_KIND_POINT, LIGHT_KIND_SPOT, SceneCompIds,
    PRIM_CAMERA, PRIM_CAPSULE, PRIM_CUBE, PRIM_CYLINDER, PRIM_DIR_LIGHT, PRIM_EMPTY_GROUP,
    PRIM_PLANE, PRIM_POINT_LIGHT, PRIM_SPHERE, PRIM_SPOT_LIGHT, PRIM_TORUS,
)
from scene.scene_state import scene_root
from ui.ui import (
    ICON_CAMERA, ICON_CUBE, ICON_GRID, ICON_LIGHT, ICON_OPEN, ICON_SIRIUS, ICON_SPHERE, ICON_THEME_SUN,
    UiContext, UiRect, rgba8_with_alpha, ui_context_menu_item, ui_emit_icon_ctx, ui_label, ui_line_2d,
    ui_measure_text_ctx, ui_panel,
)
from workbench.mesh_sources import MeshSources, object_mesh

# Display-only cases have no corresponding creation command.
comptime TREE_MESH: UInt32 = 0
comptime TREE_AREA: UInt32 = 101
comptime TREE_ENVIRONMENT: UInt32 = 102
comptime TREE_LIGHT: UInt32 = 103
comptime TREE_ROOT: UInt32 = 104


def scene_symbol(world: EcsWorld, ids: SceneCompIds, eid: UInt64, meshes: MeshSources) -> UInt32:
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var arch = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
    var mask = arch.mask256()
    if ids.light_cid >= 0 and mask.has(ids.light_cid):
        var addr = ecs_get_planar_leaf_ptr(world, eid, ids.light_cid, 0)
        if addr != 0:
            var kind = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(addr))[]
            if kind == LIGHT_KIND_DIRECTIONAL: return PRIM_DIR_LIGHT
            if kind == LIGHT_KIND_POINT: return PRIM_POINT_LIGHT
            if kind == LIGHT_KIND_SPOT: return PRIM_SPOT_LIGHT
            if kind == LIGHT_KIND_AREA: return TREE_AREA
        return TREE_LIGHT
    if ids.camera_cid >= 0 and mask.has(ids.camera_cid):
        return PRIM_CAMERA
    if ids.env_cid >= 0 and mask.has(ids.env_cid):
        return TREE_ENVIRONMENT
    if (arch.comp_mask & COMP_RENDER) == 0:
        return TREE_ROOT if eid == scene_root(world) else PRIM_EMPTY_GROUP
    # Slot numbers can denote arbitrary geometry. Trust only the active pack's bindings.
    if meshes.published:
        var mesh = object_mesh(world, eid)
        if mesh >= 0:
            for i in range(6):
                if Int(meshes.slots[i]) == mesh:
                    return UInt32(i + 1)
    return TREE_MESH


def symbol_name(kind: UInt32) -> StaticString:
    if kind == TREE_ROOT: return "Scene root"
    if kind == PRIM_CUBE: return "Cube"
    if kind == PRIM_SPHERE: return "Sphere"
    if kind == PRIM_TORUS: return "Torus"
    if kind == PRIM_CAPSULE: return "Capsule"
    if kind == PRIM_CYLINDER: return "Cylinder"
    if kind == PRIM_PLANE: return "Plane"
    if kind == PRIM_POINT_LIGHT: return "Point Light"
    if kind == PRIM_SPOT_LIGHT: return "Spot Light"
    if kind == PRIM_DIR_LIGHT: return "Directional Light"
    if kind == TREE_AREA: return "Area Light"
    if kind == TREE_LIGHT: return "Light"
    if kind == PRIM_CAMERA: return "Camera"
    if kind == PRIM_EMPTY_GROUP: return "Group"
    if kind == TREE_ENVIRONMENT: return "Environment"
    return "Mesh"


def symbol_glyph(kind: UInt32) -> UInt32:
    """Atlas fallback for views that accept only one glyph."""
    if kind == TREE_ROOT: return ICON_GRID
    if kind == PRIM_DIR_LIGHT: return ICON_THEME_SUN
    if kind == PRIM_POINT_LIGHT or kind == PRIM_SPOT_LIGHT or kind == TREE_LIGHT or kind == TREE_AREA:
        return ICON_LIGHT
    if kind == PRIM_CAMERA: return ICON_CAMERA
    if kind == PRIM_EMPTY_GROUP: return ICON_OPEN
    if kind == TREE_ENVIRONMENT: return ICON_SIRIUS
    if kind == PRIM_SPHERE: return ICON_SPHERE
    return ICON_CUBE


def draw_scene_symbol(mut ctx: UiContext, row: UiRect, slot_x: Float32, kind: UInt32, hidden: Bool = False):
    var th = ctx.theme
    var sz = min(th.scaled(16), row.h - th.scaled(2))
    var x = slot_x + (th.font_md - sz) * 0.5
    var y = row.y + (row.h - sz) * 0.5
    if not ctx.clip.rect_visible(UiRect(x, y, sz, sz)):
        return
    var glyph = symbol_glyph(kind)
    var ink = th.axis_z
    if glyph == ICON_LIGHT or kind == PRIM_DIR_LIGHT:
        ink = th.warning
    elif kind == PRIM_CAMERA:
        ink = th.success
    elif kind == PRIM_EMPTY_GROUP or kind == TREE_ENVIRONMENT or kind == TREE_ROOT:
        ink = th.text_secondary
    if hidden:
        ink = th.text_muted

    # Complement the atlas with outlines on its 16-unit grid.
    var u = sz / 16
    var pen = max(th.border_px, UInt8(1))
    var hollow = rgba8_with_alpha(ink, 0)
    if kind == TREE_MESH:
        # A triangulated face keeps uncatalogued geometry distinct from a cube.
        ui_line_2d(ctx, x+2*u, y+5*u, x+12*u, y+2*u, pen, ink)
        ui_line_2d(ctx, x+12*u, y+2*u, x+14*u, y+11*u, pen, ink)
        ui_line_2d(ctx, x+14*u, y+11*u, x+4*u, y+14*u, pen, ink)
        ui_line_2d(ctx, x+4*u, y+14*u, x+2*u, y+5*u, pen, ink)
        ui_line_2d(ctx, x+2*u, y+5*u, x+14*u, y+11*u, pen, ink)
    elif kind == PRIM_SPOT_LIGHT:
        ui_panel(ctx, UiRect(x+5*u, y+2*u, 6*u, 4*u), ink, 0, pen, 0)
        ui_line_2d(ctx, x+6*u, y+6*u, x+2*u, y+14*u, pen, ink)
        ui_line_2d(ctx, x+10*u, y+6*u, x+14*u, y+14*u, pen, ink)
        ui_line_2d(ctx, x+2*u, y+14*u, x+14*u, y+14*u, pen, ink)
    elif kind == TREE_AREA:
        ui_panel(ctx, UiRect(x+2*u, y+3*u, 12*u, 4*u), ink, 0, pen, 0)
        for i in range(3):
            var px = x + Float32(3 + 5 * i) * u
            ui_line_2d(ctx, px, y+9*u, px, y+13*u, pen, ink)
    elif kind == PRIM_PLANE:
        ui_line_2d(ctx, x+1*u, y+8*u, x+8*u, y+4*u, pen, ink)
        ui_line_2d(ctx, x+8*u, y+4*u, x+15*u, y+8*u, pen, ink)
        ui_line_2d(ctx, x+15*u, y+8*u, x+8*u, y+12*u, pen, ink)
        ui_line_2d(ctx, x+8*u, y+12*u, x+1*u, y+8*u, pen, ink)
    elif kind == PRIM_TORUS:
        ui_panel(ctx, UiRect(x+1*u, y+3*u, 14*u, 10*u), hollow, ink, UInt8(5*u), pen)
        ui_panel(ctx, UiRect(x+5*u, y+6*u, 6*u, 4*u), hollow, ink, UInt8(2*u), pen)
    elif kind == PRIM_CAPSULE:
        ui_panel(ctx, UiRect(x+4*u, y+1*u, 8*u, 14*u), hollow, ink, UInt8(4*u), pen)
        ui_line_2d(ctx, x+4*u, y+8*u, x+12*u, y+8*u, pen, ink)
    elif kind == PRIM_CYLINDER:
        ui_panel(ctx, UiRect(x+3*u, y+1*u, 10*u, 14*u), hollow, ink, UInt8(3*u), pen)
        ui_panel(ctx, UiRect(x+3*u, y+1*u, 10*u, 5*u), hollow, ink, UInt8(2*u), pen)
    else:
        _ = ui_emit_icon_ctx(ctx, x, y, sz, glyph, ink, ctx.clip.current().intersect(row))


def creation_item(
    mut ctx: UiContext, id: UInt64, row: UiRect, label: String, hint: String, kind: UInt32,
) -> Bool:
    # Let Stolas handle the full row, shortcut and hover before drawing the colored glyph.
    var clicked = ui_context_menu_item(ctx, id, row, String(""), hint)
    var th = ctx.theme
    draw_scene_symbol(ctx, row, row.x + th.pad_sm, kind)
    var x = row.x + 2 * th.pad_sm + th.font_md
    var right = row.x1() - th.pad_xs - th.pad_sm - ui_measure_text_ctx(ctx, hint, th.font_sm)
    ui_label(ctx, UiRect(x, row.y, max(right - x, Float32(0)), row.h), label, th.text_primary, th.font_sm)
    return clicked
