"""Editable domains for the reflected scene components."""

from ecs.archetype import entity_index
from ecs.registry import DTYPE_F32, DTYPE_U32, FIELD_FLAG_UI_READONLY, FieldDesc
from ecs.slab import DIRTY_CH_EDITOR, DIRTY_CH_RENDER, slab_mark_row_epoch
from ecs.world import EcsWorld, ecs_get_planar_leaf_ptr
from scene.scene_components import (
    SceneCompIds, SceneLight, SceneCamera, SceneEnvironment, PbrMaterial, LIGHT_KIND_POINT,
)
from workbench.property_names import field_named


def choice_count(cid: Int, ids: SceneCompIds, fd: FieldDesc) -> Int:
    if fd.dtype_code != DTYPE_U32 or (fd.flags & FIELD_FLAG_UI_READONLY) != 0:
        return 0
    if cid == ids.light_cid and field_named(fd, "kind"):
        return 4
    if cid == ids.camera_cid and field_named(fd, "proj_kind"):
        return 2
    if cid == ids.env_cid and (field_named(fd, "sky_mode") or field_named(fd, "tonemap_mode")):
        return 3
    return 0


def choice_default(cid: Int, ids: SceneCompIds) -> UInt32:
    return LIGHT_KIND_POINT if cid == ids.light_cid else UInt32(0)


def write_choice(mut world: EcsWorld, eid: UInt64, cid: Int, i: Int, value: UInt32) -> Bool:
    var addr = ecs_get_planar_leaf_ptr(world, eid, cid, i)
    if addr == 0:
        return False
    var ptr = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    if ptr[] == value:
        return False
    ptr[] = value
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    slab_mark_row_epoch(rec.slab_ptr, Int(rec.row_in_slab), world.change_epoch, DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
    return True


def has_numeric_defaults(cid: Int, ids: SceneCompIds) -> Bool:
    return cid == 0 or cid == 1 or cid == 3 or cid == 7 or (
        cid == ids.light_cid or cid == ids.camera_cid or cid == ids.env_cid or cid == ids.material_cid
    )


def numeric_default(cid: Int, ids: SceneCompIds, fd: FieldDesc) -> Float32:
    # FieldDesc.byte_offset is the offset in the original struct, not the planar column.
    var index = Int(fd.byte_offset) // 4
    if fd.dtype_code != DTYPE_F32 or index >= 12:
        return 0
    if cid == 3 and index < 3:
        return 1
    if cid == ids.light_cid:
        var light = SceneLight.point(1, 0.92, 0.80)
        return Pointer(to=light).unsafe_bitcast[Float32]()[unsafe_offset=index]
    if cid == ids.camera_cid:
        var camera = SceneCamera.perspective()
        return Pointer(to=camera).unsafe_bitcast[Float32]()[unsafe_offset=index]
    if cid == ids.env_cid:
        var env = SceneEnvironment.studio_default()
        return Pointer(to=env).unsafe_bitcast[Float32]()[unsafe_offset=index]
    if cid == ids.material_cid:
        var material = PbrMaterial.default_dielectric()
        return Pointer(to=material).unsafe_bitcast[Float32]()[unsafe_offset=index]
    return 0


@fieldwise_init
struct PropertyRange(TrivialRegisterPassable):
    var low: Float32
    var high: Float32
    var step: Float32


def numeric_range(cid: Int, ids: SceneCompIds, fd: FieldDesc) -> PropertyRange:
    var unit = PropertyRange(0, 1, 0.005)
    var positive = PropertyRange(0, 100000, 0.02)
    if cid == 3 and fd.byte_offset < 12:
        return PropertyRange(0.08, 100, 0.01)
    if cid == ids.camera_cid:
        if field_named(fd, "fov_deg"):
            return PropertyRange(1, 179, 0.25)
        if field_named(fd, "near_z") or field_named(fd, "far_z") or field_named(fd, "ortho_height") or field_named(fd, "dist"):
            return PropertyRange(0.001, 100000, 0.02)
    if cid == ids.light_cid:
        if field_named(fd, "range") or field_named(fd, "intensity"):
            return positive
        if field_named(fd, "color_r") or field_named(fd, "color_g") or field_named(fd, "color_b"):
            return unit
        return PropertyRange(-1, 1, 0.005)
    if cid == ids.material_cid:
        if field_named(fd, "emissive_strength") or field_named(fd, "uv_scale"):
            return positive
        return unit
    if cid == ids.env_cid:
        if field_named(fd, "sun_elevation_deg"):
            return PropertyRange(-90, 90, 0.25)
        if field_named(fd, "sun_azimuth_deg"):
            return PropertyRange(-360, 360, 0.5)
        if not field_named(fd, "exposure_ev100") and not field_named(fd, "fog_height"):
            return positive
    if field_named(fd, "exposure_ev100"):
        return PropertyRange(-32, 32, 0.05)
    return PropertyRange(-1000, 1000, 0.02)
