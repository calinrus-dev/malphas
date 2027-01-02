"""Editable domains for the reflected scene components."""

from std.math import acos, cos
from abi.host import AllocPagesFn, FreePagesFn
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.planar_meta import schema_hash_of
from ecs.registry import (
    DTYPE_BOOL, DTYPE_F32, DTYPE_I32, DTYPE_I64, DTYPE_U32, FIELD_FLAG_UI_READONLY, FIELD_LEAF_SHIFT, FieldDesc,
    MAX_COMPONENTS, STORAGE_SPARSE_SET, STORAGE_TABLE_BLOB, STORAGE_TABLE_PLANAR_SOA,
)
from ecs.slab import (
    DIRTY_CH_EDITOR, DIRTY_CH_RENDER, DIRTY_CH_XFORM, slab_col_f32, slab_has_col, slab_header, slab_mark_row_epoch,
)
from ecs.world import (
    LocalRotation, ecs_basis_component, ecs_set_typed, ecs_get_component_field_range, ecs_get_dynamic_blob,
    ecs_get_planar_leaf_ptr, ecs_get_sparse_component, ecs_get_telemetry, ecs_has_component, ecs_set_dynamic_blob,
    ecs_set_local_pos, ecs_transition_comp_id,
)
from math.vec import Vec3f
from scene.acoustic_material import AcousticMaterial
from scene.scene_components import (
    Collider, CollisionLayers, Joint, SceneAnimator, MaterialCoverage, rhi_register_scene_components,
    SceneCompIds, SceneLight, SceneCamera, SceneEnvironment, PbrMaterial, LIGHT_KIND_POINT,
    LIGHT_FLAG_ENABLED, LIGHT_FLAG_CAST_SHADOWS, rhi_lookup_scene_comp_ids,
)
from sim_runtime import sim_ragdoll_owner
from workbench.joints import JOINT_TARGET, hold_joint, joint_of, write_joint_target
from workbench.mesh_sources import object_mesh
from workbench.property_names import field_named
from workbench.rotation import DEGREES, ROTATION_ID, object_angles, write_angle


def attachment_id(world: World, eid: UInt64, ids: SceneCompIds, kind: UInt32) -> Int:
    if kind == 1: return ids.light_cid
    if kind == 2: return ids.material_cid if object_mesh(world, eid) >= 0 else -1
    if kind == 3: return ids.camera_cid
    if kind == 4: return ids.env_cid
    if kind == 5: return ids.animator_cid
    if kind == 6: return ids.coverage_cid
    if kind == 7: return ids.collider_cid
    if kind == 8: return ids.joint_cid
    if kind == 9: return ids.acoustic_cid
    if kind == 10: return ids.blend_cid if ecs_has_component(world.raw(), eid, ids.animator_cid) else -1
    if kind == 11: return ids.ragdoll_cid if sim_ragdoll_owner(world, eid) != INVALID_ENTITY else -1
    if kind == 12: return ids.layers_cid
    return Int(kind) if project_component(world, ids, Int(kind)) else -1


def of_project(ids: SceneCompIds, cid: Int) -> Bool:
    """Whether a component comes after those of the scene, which take the first ids."""
    return ids.acoustic_cid >= 0 and cid > ids.acoustic_cid


def typed_whole(ids: SceneCompIds, cid: Int, fd: FieldDesc) -> Bool:
    """Whether the Inspector types this Bool or integer as a number. The others of the scene are choices, flags and slots."""
    if cid == ids.animator_cid: return field_named(fd, "layer_clip") or field_named(fd, "layer_root_bone")
    return cid == ids.blend_cid or cid == ids.ragdoll_cid or cid == ids.layers_cid or of_project(ids, cid)


def project_component(world: World, ids: SceneCompIds, cid: Int) -> Bool:
    """Whether a project registered a component that + Components can add. The ECS keeps two for rotations. A scene stores
    a tag without its type, and only the project adds a sparse or a cold component."""
    ref raw = world.raw()
    if not of_project(ids, cid) or cid >= Int(raw.comp_count):
        return False
    ref desc = raw.comp_descs()[unsafe_offset=cid]
    if desc.storage_kind != STORAGE_TABLE_PLANAR_SOA and desc.storage_kind != STORAGE_TABLE_BLOB:
        return False
    if cid == ecs_basis_component(raw) or desc.name_hash == schema_hash_of[LocalRotation]():
        return False
    return raw.comp_names()[unsafe_offset=cid].name_len() != 0


def holds_component(world: World, eid: UInt64, cid: Int) -> Bool:
    """`ecs_has_component` for sparse components too."""
    return ecs_has_component(world.raw(), eid, cid) or ecs_get_sparse_component(world.raw(), eid, cid) != 0


def attachable(world: World, eid: UInt64, ids: SceneCompIds, cid: Int) -> Bool:
    """Whether + Components adds a component to this object, so that the Inspector can also remove it. Morph weights come
    with the first edit in the animation card, and without them the clip plays again."""
    for kind in range(1, 13):
        if cid >= 0 and attachment_id(world, eid, ids, UInt32(kind)) == cid:
            return True
    return cid == ids.morphs_cid or project_component(world, ids, cid)


def attach_scene_component(
    mut world: World, eid: UInt64, kind: UInt32, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Adds the component of a kind, or the one of the project whose id is `kind`, with its fields at zero."""
    # Typed writes are upserts. Add must never act like Reset.
    var ids = rhi_register_scene_components(world, alloc_fn, free_fn)
    var cid = attachment_id(world, eid, ids, kind)
    if cid < 0 or ecs_has_component(world.raw(), eid, cid):
        return False
    if kind == 8:
        return hold_joint(world, eid, Joint.hinge(0, Vec3f(0, 0, 0), Vec3f(0, 0, 0), Vec3f(0, 1, 0)), 0)
    ref raw = world.raw_mut()
    if kind == 9:
        return ecs_set_typed[AcousticMaterial](raw, alloc_fn, free_fn, eid, cid, AcousticMaterial.metal())
    if kind == 12:
        return ecs_set_typed[CollisionLayers](raw, alloc_fn, free_fn, eid, cid, CollisionLayers.default())
    if kind > 9:
        return ecs_set_dynamic_blob(raw, alloc_fn, free_fn, eid, cid, 0, 0)
    if kind == 1:
        return ecs_set_typed[SceneLight](raw, alloc_fn, free_fn, eid, cid, SceneLight.point(1.0, 0.92, 0.80, 12.0, 14.0))
    if kind == 2:
        return ecs_set_typed[PbrMaterial](raw, alloc_fn, free_fn, eid, cid, PbrMaterial.default_dielectric())
    if kind == 3:
        return ecs_set_typed[SceneCamera](raw, alloc_fn, free_fn, eid, cid, SceneCamera.perspective())
    if kind == 4:
        return ecs_set_typed[SceneEnvironment](raw, alloc_fn, free_fn, eid, cid, SceneEnvironment.studio_default())
    if kind == 5:
        return ecs_set_typed[SceneAnimator](raw, alloc_fn, free_fn, eid, cid, SceneAnimator.default(0))
    if kind == 7:
        return ecs_set_typed[Collider](raw, alloc_fn, free_fn, eid, cid, Collider.of_mesh())
    if ids.material_cid < 0 or ecs_get_planar_leaf_ptr(raw, eid, ids.material_cid, 0) == 0:
        return False
    return ecs_set_typed[MaterialCoverage](raw, alloc_fn, free_fn, eid, cid, MaterialCoverage.opaque())


def remove_component(
    mut world: World, eid: UInt64, cid: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var ids = rhi_lookup_scene_comp_ids(world)
    if not attachable(world, eid, ids, cid) or not ecs_has_component(world.raw(), eid, cid):
        return False
    ref raw = world.raw_mut()
    if cid == ids.material_cid and ecs_has_component(raw, eid, ids.coverage_cid):  # It overrides the alpha of that material.
        _ = ecs_transition_comp_id(raw, alloc_fn, free_fn, eid, ids.coverage_cid, 1)
    if cid == ids.animator_cid:  # They belong to the skin that it drives.
        for part in [ids.cues_cid, ids.morphs_cid, ids.blend_cid]:
            if ecs_has_component(raw, eid, part): _ = ecs_transition_comp_id(raw, alloc_fn, free_fn, eid, part, 1)
        for idx in range(1, Int(raw.next_entity_index)):
            var limb = make_entity_id(UInt32(idx), raw.generation_of(idx))
            if ecs_has_component(raw, limb, ids.ragdoll_cid) and sim_ragdoll_owner(world, limb) == eid:
                _ = ecs_transition_comp_id(raw, alloc_fn, free_fn, limb, ids.ragdoll_cid, 1)
    return ecs_transition_comp_id(raw, alloc_fn, free_fn, eid, cid, 1)


def choice_count(cid: Int, ids: SceneCompIds, fd: FieldDesc) -> Int:
    if fd.dtype_code != DTYPE_U32 or (fd.flags & FIELD_FLAG_UI_READONLY) != 0:
        return 0
    if cid == ids.coverage_cid and field_named(fd, "alpha_mode"):
        return 3
    if cid == ids.collider_cid:
        return 5
    if cid == ids.joint_cid and field_named(fd, "kind"):
        return 4
    if cid == ids.acoustic_cid and field_named(fd, "material"):
        return 4
    if cid == ids.light_cid and field_named(fd, "kind"):
        return 4
    if cid == ids.camera_cid and field_named(fd, "proj_kind"):
        return 2
    if cid == ids.env_cid and (field_named(fd, "sky_mode") or field_named(fd, "tonemap_mode")):
        return 3
    return 0


def choice_default(cid: Int, ids: SceneCompIds) -> UInt32:
    return LIGHT_KIND_POINT if cid == ids.light_cid else UInt32(0)


def component_leaf[T: DType](
    world: World, eid: UInt64, cid: Int, leaf: Int
) -> Optional[Pointer[Scalar[T], MutUntrackedOrigin]]:
    """A leaf that the caller knows to hold `T`. None when the entity does not have the component."""
    var addr = ecs_get_planar_leaf_ptr(world.raw(), eid, cid, leaf)
    if addr == 0:
        return None
    return Pointer[Scalar[T], MutUntrackedOrigin](unsafe_from_address=Int(addr))


def write_choice(mut world: World, eid: UInt64, cid: Int, i: Int, value: UInt32) -> Bool:
    var first = Int(world.raw().comp_descs()[unsafe_offset=cid].field_desc_start)
    var leaf = field_slot[DType.uint32](world, eid, cid, world.raw().field_descs()[unsafe_offset=first + i])
    if not leaf or leaf.value()[] == value:
        return False
    leaf.value()[] = value
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(eid))]
    slab_mark_row_epoch(rec.slab_ptr, Int(rec.row_in_slab), world.epoch(), DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
    return True


def write_light_flag(mut world: World, eid: UInt64, cid: Int, bit: UInt32, enabled: UInt32) -> Bool:
    if cid < 0 or (bit != LIGHT_FLAG_ENABLED and bit != LIGHT_FLAG_CAST_SHADOWS) or enabled > 1:
        return False
    var leaf = component_leaf[DType.uint32](world, eid, cid, 11)
    if not leaf:
        return False
    var flags = leaf.value()[]
    return write_choice(world, eid, cid, 11, (flags | bit) if enabled == 1 else (flags & ~bit))


def cone_degrees(cosine: Float32) -> Float32:
    return acos(min(max(cosine, Float32(0)), Float32(1))) * Float32(57.2957795)


def cone_cosine(degrees: Float32) -> Float32:
    # Preserve the exact 90-degree boundary despite Float32 rounding of pi/2.
    return max(cos(degrees * Float32(0.0174532925)), Float32(0))


def has_numeric_defaults(cid: Int, ids: SceneCompIds) -> Bool:
    return cid == 0 or cid == 1 or cid == 3 or cid == 7 or (
        cid == ids.light_cid or cid == ids.camera_cid or cid == ids.env_cid or cid == ids.material_cid or cid == ids.coverage_cid
        or cid == ids.collider_cid or cid == ids.acoustic_cid or cid == ids.morphs_cid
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
    if cid == ids.collider_cid:
        var collider = Collider.of_mesh()
        return Pointer(to=collider).unsafe_bitcast[Float32]()[unsafe_offset=index]
    if cid == ids.acoustic_cid:
        return 1
    if cid == ids.coverage_cid:
        if index == 1: return 1
        if index == 2: return 0.5
        return 0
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
    if cid == ids.collider_cid:
        if fd.byte_offset < 16: return PropertyRange(0.01, 100, 0.01)
        return unit if fd.byte_offset < 24 else PropertyRange(0.01, 100000, 0.1)
    if is_whole(fd):  # Typed, never dragged. A Float32 holds every whole number up to 2^24.
        var top = Float32(1 if fd.dtype_code == DTYPE_BOOL else 16777216)
        return PropertyRange(-top if fd.dtype_code == DTYPE_I32 or fd.dtype_code == DTYPE_I64 else Float32(0), top, 0)
    if cid == ids.acoustic_cid:  # The range that an impact uses.
        return PropertyRange(0, 2, 0.005) if field_named(fd, "gain") else PropertyRange(0.35, 3, 0.005)
    if cid == ids.joint_cid:
        if field_named(fd, "target_entity"):
            return PropertyRange(0, 65535, 0)  # Typed, never dragged through the objects in between.
        if field_named(fd, "axis_x") or field_named(fd, "axis_y") or field_named(fd, "axis_z"):
            return PropertyRange(-1, 1, 0.005)
        if field_named(fd, "stiffness"):
            return PropertyRange(0.01, 1, 0.005)
        if field_named(fd, "damping"):
            return unit
        if field_named(fd, "rest_length") or field_named(fd, "motor_force"):
            return positive
    if cid == ids.camera_cid:
        if field_named(fd, "fov_deg"):
            return PropertyRange(1, 179, 0.25)
        if field_named(fd, "near_z") or field_named(fd, "far_z") or field_named(fd, "ortho_height") or field_named(fd, "dist"):
            return PropertyRange(0.001, 100000, 0.02)
    if cid == ids.light_cid:
        if field_named(fd, "range"):
            return PropertyRange(0.1, 100000, 0.02)
        if field_named(fd, "intensity"):
            return positive
        if field_named(fd, "inner_cos") or field_named(fd, "outer_cos"):
            return unit
        if field_named(fd, "color_r") or field_named(fd, "color_g") or field_named(fd, "color_b"):
            return unit
        return PropertyRange(-1, 1, 0.005)
    if cid == ids.coverage_cid or (cid == ids.ragdoll_cid and field_named(fd, "weight")): return unit
    if cid == ids.morphs_cid: return PropertyRange(-2, 2, 0.01)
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


@always_inline
def finite_value(v: Float32) -> Bool:
    return v == v and v > Float32(-1e20) and v < Float32(1e20)


def field_address(world: World, eid: UInt64, comp_id: Int, fd: FieldDesc) -> UInt64:
    """Resolves the exact raw memory address of a FieldDesc on entity `eid` across all storage kinds."""
    if not world.is_alive(Entity.from_raw(eid)) or comp_id < 0 or comp_id >= MAX_COMPONENTS:
        return 0
    ref raw = world.raw()
    var rec = raw.entities()[unsafe_offset=Int(entity_index(eid))]
    var row = Int(rec.row_in_slab)
    if comp_id < 8:
        var col = Int((fd.flags >> FIELD_LEAF_SHIFT) & 0xFF)
        var hdr = slab_header(rec.slab_ptr)[]
        if not slab_has_col(hdr, col):
            return 0
        return UInt64(Int(slab_col_f32(rec.slab_ptr, col)) + row * 4)

    var cd = raw.comp_descs()[unsafe_offset=comp_id]
    if cd.storage_kind == STORAGE_TABLE_PLANAR_SOA:
        var leaf_idx = Int((fd.flags >> FIELD_LEAF_SHIFT) & 0xFF)
        return ecs_get_planar_leaf_ptr(raw, eid, comp_id, leaf_idx)
    if cd.storage_kind == STORAGE_SPARSE_SET:
        var sp = ecs_get_sparse_component(raw, eid, comp_id)
        return sp + UInt64(fd.byte_offset) if sp != 0 else 0
    var base = ecs_get_dynamic_blob(raw, eid, comp_id)
    return base + UInt64(fd.byte_offset) if base != 0 else 0


def field_slot[T: DType](
    world: World, eid: UInt64, comp_id: Int, fd: FieldDesc
) -> Optional[Pointer[Scalar[T], MutUntrackedOrigin]]:
    """Where an entity stores a field whose `dtype_code` the caller has matched to `T`."""
    var addr = field_address(world, eid, comp_id, fd)
    if addr == 0:
        return None
    return Pointer[Scalar[T], MutUntrackedOrigin](unsafe_from_address=Int(addr))


def field_value[T: DType](world: World, eid: UInt64, comp_id: Int, fd: FieldDesc) -> Optional[Scalar[T]]:
    var slot = field_slot[T](world, eid, comp_id, fd)
    if not slot:
        return None
    return slot.value()[]


def is_whole(fd: FieldDesc) -> Bool:
    return fd.dtype_code == DTYPE_BOOL or fd.dtype_code == DTYPE_I32 or fd.dtype_code == DTYPE_U32 or fd.dtype_code == DTYPE_I64


def whole_value(world: World, eid: UInt64, comp_id: Int, fd: FieldDesc) -> Int64:
    """The Bool or integer of a field for which `is_whole`, or 0 if the entity does not have the component."""
    if fd.dtype_code == DTYPE_BOOL: return Int64(field_value[DType.uint8](world, eid, comp_id, fd).or_else(0))
    if fd.dtype_code == DTYPE_I32: return Int64(field_value[DType.int32](world, eid, comp_id, fd).or_else(0))
    if fd.dtype_code == DTYPE_U32: return Int64(field_value[DType.uint32](world, eid, comp_id, fd).or_else(0))
    return field_value[DType.int64](world, eid, comp_id, fd).or_else(0)


def _store_whole[T: DType](mut world: World, eid: UInt64, comp_id: Int, fd: FieldDesc, value: Float32) -> Bool:
    var slot = field_slot[T](world, eid, comp_id, fd)
    if not slot:
        return False
    slot.value()[] = Scalar[T](value)
    mark_field_dirty(world, eid, comp_id)
    return True


def _write_whole(mut world: World, eid: UInt64, comp_id: Int, fd: FieldDesc, value: Float32) -> Bool:
    """Writes a Bool or an integer for which `typed_whole`."""
    var ids = rhi_lookup_scene_comp_ids(world)
    var domain = numeric_range(comp_id, ids, fd)
    if not typed_whole(ids, comp_id, fd) or (fd.flags & FIELD_FLAG_UI_READONLY) != 0:
        return False
    if value < domain.low or value > domain.high or Float32(Int(value)) != value:
        return False
    if fd.dtype_code == DTYPE_BOOL: return _store_whole[DType.uint8](world, eid, comp_id, fd, value)
    if fd.dtype_code == DTYPE_I32: return _store_whole[DType.int32](world, eid, comp_id, fd, value)
    if fd.dtype_code == DTYPE_U32: return _store_whole[DType.uint32](world, eid, comp_id, fd, value)
    return _store_whole[DType.int64](world, eid, comp_id, fd, value)


def inspector_read_field_f32(
    world: World, eid: UInt64, comp_id: Int, field_idx: Int, mut out_val: Float32
) -> Bool:
    """Public FieldDesc-driven f32 reader (supports core cid 0..7 and registered user PlanarSchema[T])."""
    if comp_id == ROTATION_ID:
        if not world.is_alive(Entity.from_raw(eid)) or field_idx < 0 or field_idx > 2:
            return False
        var a = object_angles(world, eid) * DEGREES
        out_val = a.x if field_idx == 0 else (a.y if field_idx == 1 else a.z)
        return True
    if field_idx == JOINT_TARGET and comp_id == rhi_lookup_scene_comp_ids(world).joint_cid:
        var joint = joint_of(world, eid)
        if joint:
            out_val = Float32(entity_index(joint.value().target_entity))
        return Bool(joint)
    var start = 0
    var count = 0
    if not ecs_get_component_field_range(world.raw(), comp_id, start, count) or field_idx < 0 or field_idx >= count:
        return False
    var fd = world.raw().field_descs()[unsafe_offset=start + field_idx]
    if is_whole(fd) and typed_whole(rhi_lookup_scene_comp_ids(world), comp_id, fd):
        out_val = Float32(whole_value(world, eid, comp_id, fd))
        return holds_component(world, eid, comp_id)
    if fd.dtype_code != DTYPE_F32:
        return False
    var value = field_value[DType.float32](world, eid, comp_id, fd)
    if value:
        out_val = value.value()
    return Bool(value)


def mark_field_dirty(mut world: World, eid: UInt64, comp_id: Int):
    if not world.is_alive(Entity.from_raw(eid)):
        return
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(eid))]
    var ch = DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
    slab_mark_row_epoch(rec.slab_ptr, Int(rec.row_in_slab), world.epoch(), ch)
    if comp_id == 0 or comp_id == 3:
        world.raw_mut().waves_dirty = 1


def inspector_write_field_f32(
    mut world: World, eid: UInt64, comp_id: Int, field_idx: Int, new_val: Float32,
    resetting_section: Bool = False, restoring_preview: Bool = False,
) -> Bool:
    """Only Escape may restore an exact pre-drag value from a legacy scene."""
    if not finite_value(new_val):
        return False
    if comp_id == ROTATION_ID:
        return write_angle(world, eid, field_idx, new_val / DEGREES)
    if comp_id == 3 and field_idx == 3:
        return write_angle(world, eid, 1, new_val)
    if field_idx == JOINT_TARGET and comp_id == rhi_lookup_scene_comp_ids(world).joint_cid:
        return write_joint_target(world, eid, new_val)
    var start = 0
    var count = 0
    if not ecs_get_component_field_range(world.raw(), comp_id, start, count) or field_idx < 0 or field_idx >= count:
        return False
    var fd = world.raw().field_descs()[unsafe_offset=start + field_idx]
    if is_whole(fd):
        return _write_whole(world, eid, comp_id, fd, new_val)
    if fd.dtype_code != DTYPE_F32 or (fd.flags & FIELD_FLAG_UI_READONLY) != 0:
        return False
    if comp_id == 0 and field_idx < 3:
        var tel = ecs_get_telemetry(world.raw(), eid)
        if tel.alive == 0:
            return False
        var nx = new_val if field_idx == 0 else tel.local_x
        var ny = new_val if field_idx == 1 else tel.local_y
        var nz = new_val if field_idx == 2 else tel.local_z
        ecs_set_local_pos(world.raw_mut(), eid, nx, ny, nz)
        world.raw_mut().waves_dirty = 1
        return True
    var slot = field_slot[DType.float32](world, eid, comp_id, fd)
    if not slot:
        return False
    if comp_id >= 8:
        var scene = rhi_lookup_scene_comp_ids(world)
        if not restoring_preview and (
            comp_id == scene.material_cid or comp_id == scene.coverage_cid or comp_id == scene.light_cid
            or comp_id == scene.camera_cid or comp_id == scene.env_cid or comp_id == scene.collider_cid
            or comp_id == scene.joint_cid or comp_id == scene.acoustic_cid or comp_id == scene.morphs_cid
        ):
            var domain = numeric_range(comp_id, scene, fd)
            if new_val < domain.low or new_val > domain.high:
                return False
        if comp_id == scene.camera_cid and not resetting_section and not restoring_preview:
            # Leave older scenes editable. Only a clip-plane edit must restore the pair's order.
            if field_idx == 2 or field_idx == 3:
                var plane = component_leaf[DType.float32](world, eid, comp_id, 3 if field_idx == 2 else 2)
                if not plane:
                    return False
                var other = plane.value()[]
                var near = new_val if field_idx == 2 else other
                var far = new_val if field_idx == 3 else other
                if not (near < far):
                    return False
        if comp_id == scene.light_cid and not resetting_section:
            if field_idx == 9 or field_idx == 10:
                # Angles increase as their cosines decrease. Guard raw field commands too.
                var other = component_leaf[DType.float32](world, eid, comp_id, 10 if field_idx == 9 else 9).value()[]
                if (field_idx == 9 and new_val <= other) or (field_idx == 10 and new_val >= other):
                    return False
            if 6 <= field_idx <= 8:
                # The shader normalizes the vector. Reject zero length before changing any leaf.
                var length_sq: Float32 = 0
                for axis in range(6, 9):
                    var part = new_val
                    if axis != field_idx:
                        part = component_leaf[DType.float32](world, eid, comp_id, axis).value()[]
                    length_sq += part * part
                if length_sq < 1e-10:
                    return False
    slot.value()[] = max(new_val, Float32(0.08)) if comp_id == 3 and field_idx < 3 else new_val
    mark_field_dirty(world, eid, comp_id)
    return True
