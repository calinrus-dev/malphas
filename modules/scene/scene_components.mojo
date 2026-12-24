from std.math import cos, sin, sqrt
from std.sys import size_of
from ecs.archetype import Archetype, EntityRecord, INVALID_ENTITY, entity_index
from ecs.slab import (
    COL_GPU_SLOT, COL_PACKED_META, slab_col_u32, unpack_mesh_asset_id,
    COL_WORLD_X,
    COL_WORLD_Y,
    COL_WORLD_Z,
    COMP_DISABLED, COMP_HIERARCHY,
    COMP_PREFAB,
    COMP_RENDER,
    COMP_TRANSFORM,
    COMP_WORLD,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_has_col,
    slab_header,
    slab_mark_row_epoch,
)
from ecs.planar_meta import PlanarSchema
from math.vec import Vec3f
from math.xform import Quat
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_storage import ecs_find_component_by_hash
from ecs.world import (
    WorldBasis,
    ecs_basis_component,
    ecs_get_planar_fast,
    EcsWorld,
    ecs_get_planar_leaf_ptr,
    ecs_get_typed,
    ecs_is_alive,
    ecs_register_typed,
    ecs_set_typed,
    ecs_spawn_archetype,
)
from scene.gpu_slots import scene_gpu_slot_count
from scene.scene_refs import ecs_ensure_authored_mesh_cid, ecs_ensure_role_bindings_cid
from scene.scene_state import scene_root

# =========================================================================
# First-Class Data-Oriented Scene Components (Compile-Time Planar SoA)
# =========================================================================
comptime LIGHT_KIND_DIRECTIONAL: UInt32 = 0
comptime LIGHT_KIND_POINT: UInt32 = 1
comptime LIGHT_KIND_SPOT: UInt32 = 2
comptime LIGHT_KIND_AREA: UInt32 = 3

comptime LIGHT_FLAG_ENABLED: UInt32 = 1
comptime LIGHT_FLAG_CAST_SHADOWS: UInt32 = 2

comptime PROJ_PERSPECTIVE: UInt32 = 0
comptime PROJ_ORTHOGRAPHIC: UInt32 = 1

comptime SKY_MODE_STUDIO: UInt32 = 0
comptime SKY_MODE_ATMOSPHERE: UInt32 = 1
comptime SKY_MODE_DUSK: UInt32 = 2

comptime TONEMAP_AGX: UInt32 = 0
comptime TONEMAP_ACES: UInt32 = 1
comptime TONEMAP_NEUTRAL: UInt32 = 2

comptime ENV_FLAG_EXPOSURE: UInt32 = 1
comptime ENV_FLAG_AMBIENT: UInt32 = 2
comptime ENV_FLAG_LOCAL_RT_SHADOWS: UInt32 = 4
comptime ENV_FLAG_SUN_ANGLES: UInt32 = 8

comptime ANIM_COMP_FLAG_FSM: UInt32 = 1
comptime ANIM_COMP_FLAG_LAYER_ADDITIVE: UInt32 = 2
comptime ANIM_COMP_FLAG_DRIVE_MORPH0: UInt32 = 4
comptime ANIM_COMP_TRIGGER_NONE: UInt32 = 0xFFFFFFFF

comptime MAX_GPU_LIGHTS: Int = 256
# Words of the camera block that hold the sun angles.
comptime CAMERA_SUN_AZIMUTH_OFFSET: Int = 76
comptime CAMERA_SUN_ELEVATION_OFFSET: Int = 92
comptime CAMERA_LIGHT_HEADER_OFFSET: Int = 96
comptime CAMERA_LIGHT_ARRAY_OFFSET: Int = 128

# Built-in 1-click Data-Oriented Primitive / Entity Templates
comptime PRIM_CUBE: UInt32 = 1
comptime PRIM_SPHERE: UInt32 = 2
comptime PRIM_TORUS: UInt32 = 3
comptime PRIM_CAPSULE: UInt32 = 4
comptime PRIM_CYLINDER: UInt32 = 5
comptime PRIM_PLANE: UInt32 = 6
comptime PRIM_POINT_LIGHT: UInt32 = 7
comptime PRIM_SPOT_LIGHT: UInt32 = 8
comptime PRIM_DIR_LIGHT: UInt32 = 9
comptime PRIM_CAMERA: UInt32 = 10
comptime PRIM_EMPTY_GROUP: UInt32 = 11


@fieldwise_init
struct SceneLight(Copyable, Movable, TrivialRegisterPassable):
    """48-byte Planar SoA light component (Directional, Point, Spot, Area)."""
    var kind: UInt32
    var color_r: Float32
    var color_g: Float32
    var color_b: Float32
    var intensity: Float32
    var range: Float32
    var dir_x: Float32
    var dir_y: Float32
    var dir_z: Float32
    var inner_cos: Float32
    var outer_cos: Float32
    var flags: UInt32

    @staticmethod
    @always_inline
    def point(r: Float32, g: Float32, b: Float32, intensity: Float32 = 12.0, range_m: Float32 = 14.0, shadows: Bool = True) -> Self:
        var f = LIGHT_FLAG_ENABLED | (LIGHT_FLAG_CAST_SHADOWS if shadows else UInt32(0))
        return Self(LIGHT_KIND_POINT, r, g, b, intensity, range_m, 0.0, -1.0, 0.0, 0.9, 0.75, f)

    @staticmethod
    @always_inline
    def spot(
        r: Float32, g: Float32, b: Float32,
        dx: Float32, dy: Float32, dz: Float32,
        intensity: Float32 = 24.0, range_m: Float32 = 20.0,
        inner_deg: Float32 = 22.0, outer_deg: Float32 = 38.0,
    ) -> Self:
        var dl = sqrt(dx * dx + dy * dy + dz * dz)
        var inv = 1.0 / max(dl, Float32(1e-5))
        var ic = cos(inner_deg * Float32(0.0174532925))
        var oc = cos(outer_deg * Float32(0.0174532925))
        return Self(
            LIGHT_KIND_SPOT, r, g, b, intensity, range_m,
            dx * inv, dy * inv, dz * inv, ic, oc,
            LIGHT_FLAG_ENABLED | LIGHT_FLAG_CAST_SHADOWS,
        )

    @staticmethod
    @always_inline
    def directional(r: Float32, g: Float32, b: Float32, dx: Float32, dy: Float32, dz: Float32, intensity: Float32 = 4.5) -> Self:
        var dl = sqrt(dx * dx + dy * dy + dz * dz)
        var inv = 1.0 / max(dl, Float32(1e-5))
        return Self(
            LIGHT_KIND_DIRECTIONAL, r, g, b, intensity, 1000.0,
            dx * inv, dy * inv, dz * inv, 1.0, 0.0,
            LIGHT_FLAG_ENABLED | LIGHT_FLAG_CAST_SHADOWS,
        )


@fieldwise_init
struct PbrMaterial(Copyable, Movable, TrivialRegisterPassable):
    """48-byte Planar SoA PBR material component (metallic-roughness + emissive + clearcoat)."""
    var albedo_r: Float32
    var albedo_g: Float32
    var albedo_b: Float32
    var roughness: Float32
    var metallic: Float32
    var ao_strength: Float32
    var emissive_r: Float32
    var emissive_g: Float32
    var emissive_b: Float32
    var emissive_strength: Float32
    var clearcoat: Float32
    var uv_scale: Float32

    @staticmethod
    @always_inline
    def default_dielectric(r: Float32 = 0.78, g: Float32 = 0.80, b: Float32 = 0.84, roughness: Float32 = 0.45) -> Self:
        return Self(r, g, b, roughness, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0)

    @staticmethod
    @always_inline
    def metal(r: Float32 = 0.90, g: Float32 = 0.78, b: Float32 = 0.52, roughness: Float32 = 0.22) -> Self:
        return Self(r, g, b, roughness, 1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.15, 1.0)


@fieldwise_init
struct MaterialCoverage(Copyable, Movable, TrivialRegisterPassable):
    """Optional instance override. An absent component inherits the asset's alpha settings."""
    var alpha_mode: UInt32
    var opacity: Float32
    var cutoff: Float32
    var transmission: Float32

    @staticmethod
    def opaque() -> Self:
        return Self(0, 1, 0.5, 0)

    def packed(self) -> UInt32:
        # Match the UNORM8 layout in the asset pack. Bit zero marks a local override.
        var opacity = UInt32(max(Float32(0), min(self.opacity, Float32(1))) * 255 + 0.5)
        var cutoff = UInt32(max(Float32(0), min(self.cutoff, Float32(1))) * 255 + 0.5)
        var glass = UInt32(max(Float32(0), min(self.transmission, Float32(1))) * 255 + 0.5)
        var flags: UInt32 = 1 | (cutoff << 8) | (opacity << 16) | (glass << 24)
        if self.alpha_mode == 1: flags |= 4
        if self.alpha_mode == 2: flags |= 16
        if glass != 0: flags |= 64
        return flags


comptime COLLIDER_MESH: UInt32 = 0
comptime COLLIDER_BOX: UInt32 = 1
comptime COLLIDER_SPHERE: UInt32 = 2
comptime COLLIDER_CAPSULE: UInt32 = 3
comptime COLLIDER_NONE: UInt32 = 4


@fieldwise_init
struct Collider(Copyable, Movable, TrivialRegisterPassable):
    """How an entity collides while a project runs. Without one it takes the shape of its mesh."""
    var shape: UInt32  # COLLIDER_*
    var size_x: Float32  # Parts of the size of the entity
    var size_y: Float32
    var size_z: Float32
    var friction: Float32
    var restitution: Float32
    var mass: Float32  # Only for an entity with a velocity

    @staticmethod
    def of_mesh() -> Self:
        return Self(COLLIDER_MESH, 1, 1, 1, 0.6, 0.2, 1)


@fieldwise_init
struct SurfaceDraw(TrivialRegisterPassable):
    var flags: UInt32
    var slot: UInt32
    var mesh: UInt32
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct SceneCamera(Copyable, Movable, TrivialRegisterPassable):
    """48-byte Planar SoA camera component (Perspective/Orthographic + physical EV100 exposure)."""
    var proj_kind: UInt32
    var fov_deg: Float32
    var near_z: Float32
    var far_z: Float32
    var ortho_height: Float32
    var exposure_ev100: Float32
    var yaw: Float32
    var pitch: Float32
    var dist: Float32
    var flags: UInt32
    var bookmark_slot: UInt32
    var pad0: UInt32

    @staticmethod
    @always_inline
    def perspective(fov_deg: Float32 = 60.0, near_z: Float32 = 0.1, far_z: Float32 = 1000.0, ev100: Float32 = 0.0) -> Self:
        return Self(PROJ_PERSPECTIVE, fov_deg, near_z, far_z, 10.0, ev100, 0.0, 0.0, 6.0, 1, 0, 0)

    @staticmethod
    @always_inline
    def orthographic(ortho_height: Float32 = 10.0, near_z: Float32 = 0.1, far_z: Float32 = 500.0) -> Self:
        return Self(PROJ_ORTHOGRAPHIC, 60.0, near_z, far_z, ortho_height, 0.0, 0.0, 0.0, 10.0, 1, 0, 0)


@fieldwise_init
struct SceneEnvironment(Copyable, Movable, TrivialRegisterPassable):
    """48-byte Planar SoA environment settings (sky model, tone mapper, exposure, fog).

    The angles point toward the sun: azimuth from +Z to +X, elevation from the horizon.
    """
    var sky_mode: UInt32
    var sun_azimuth_deg: Float32
    var sun_elevation_deg: Float32
    var sun_intensity: Float32
    var exposure_ev100: Float32
    var ambient_intensity: Float32
    var bloom_threshold: Float32
    var bloom_strength: Float32
    var tonemap_mode: UInt32
    var fog_density: Float32
    var fog_height: Float32
    var pad0: UInt32

    @staticmethod
    @always_inline
    def studio_default() -> Self:
        return Self(SKY_MODE_STUDIO, -55.56, 31.49, 1.0, 0.0, 1.0, 1.15, 0.12, TONEMAP_AGX, 0.0, 0.0, 0)

    @staticmethod
    @always_inline
    def outdoor_daylight() -> Self:
        return Self(SKY_MODE_ATMOSPHERE, -24.0, 54.0, 1.15, 0.0, 1.0, 1.25, 0.10, TONEMAP_AGX, 0.0012, 0.0, 0)


@fieldwise_init
struct SceneAnimator(Copyable, Movable, TrivialRegisterPassable):
    """64-byte Planar SoA skeletal/morph/IK animation controller attached to ECS entities."""
    var skin_slot: UInt32
    var clip_index: UInt32
    var speed: Float32
    var blend_duration: Float32
    var playing: UInt32
    var fsm_trigger: UInt32
    var layer_clip: UInt32
    var layer_root_bone: UInt32
    var layer_weight: Float32
    var ik_mode: UInt32
    var ik_bone: UInt32
    var ik_weight: Float32
    var ik_target_x: Float32
    var ik_target_y: Float32
    var ik_target_z: Float32
    var flags: UInt32

    @staticmethod
    @always_inline
    def default(slot: UInt32 = 0) -> Self:
        return Self(
            slot, 0, 1.0, 0.25, 1, ANIM_COMP_TRIGGER_NONE,
            0, 0, 0.0,
            0, 0, 0.0, 0.0, 1.5, 1.0,
            0,
        )


@fieldwise_init
struct GpuLightEnvHeader32(TrivialRegisterPassable):
    """32-byte GPU BDA header at offset 96 of buf_camera matching shaders/scene_common.slang."""
    var light_count: UInt32
    var sky_mode: UInt32
    var tonemap_mode: UInt32
    var flags: UInt32
    var exposure_ev100: Float32
    var ambient_intensity: Float32
    var sun_intensity: Float32
    var fog_density: Float32


@fieldwise_init
struct GpuLight64(TrivialRegisterPassable):
    """64-byte GPU BDA punctual/directional light record matching shaders/scene_common.slang."""
    var pos_x: Float32
    var pos_y: Float32
    var pos_z: Float32
    var range_m: Float32
    var col_r: Float32
    var col_g: Float32
    var col_b: Float32
    var intensity: Float32
    var dir_x: Float32
    var dir_y: Float32
    var dir_z: Float32
    var inner_cos: Float32
    var outer_cos: Float32
    var kind_bits: Float32
    var flags_bits: Float32
    var area_radius: Float32


@fieldwise_init
struct SceneCompIds(TrivialRegisterPassable):
    """Ids of the scene components in one world, or -1."""
    var light_cid: Int
    var material_cid: Int
    var camera_cid: Int
    var env_cid: Int
    var animator_cid: Int
    var coverage_cid: Int
    var collider_cid: Int

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(-1, -1, -1, -1, -1, -1, -1)


def rhi_lookup_scene_comp_ids(world: EcsWorld) -> SceneCompIds:
    """Finds the ids without registering anything."""
    return SceneCompIds(
        ecs_find_component_by_hash(world, PlanarSchema[SceneLight].SCHEMA_HASH),
        ecs_find_component_by_hash(world, PlanarSchema[PbrMaterial].SCHEMA_HASH),
        ecs_find_component_by_hash(world, PlanarSchema[SceneCamera].SCHEMA_HASH),
        ecs_find_component_by_hash(world, PlanarSchema[SceneEnvironment].SCHEMA_HASH),
        ecs_find_component_by_hash(world, PlanarSchema[SceneAnimator].SCHEMA_HASH),
        ecs_find_component_by_hash(world, PlanarSchema[MaterialCoverage].SCHEMA_HASH),
        ecs_find_component_by_hash(world, PlanarSchema[Collider].SCHEMA_HASH),
    )


def rhi_register_scene_components(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> SceneCompIds:
    """Idempotently registers every scene component. All worlds use the same ids, so a snapshot of one loads into another."""
    var l_cid = ecs_register_typed[SceneLight](world, alloc_fn, free_fn)
    var m_cid = ecs_register_typed[PbrMaterial](world, alloc_fn, free_fn)
    var c_cid = ecs_register_typed[SceneCamera](world, alloc_fn, free_fn)
    var e_cid = ecs_register_typed[SceneEnvironment](world, alloc_fn, free_fn)
    var a_cid = ecs_register_typed[SceneAnimator](world, alloc_fn, free_fn)
    var coverage = ecs_register_typed[MaterialCoverage](world, alloc_fn, free_fn)
    _ = ecs_ensure_authored_mesh_cid(world, alloc_fn, free_fn)
    _ = ecs_ensure_role_bindings_cid(world, alloc_fn, free_fn)
    var collider = ecs_register_typed[Collider](world, alloc_fn, free_fn)
    return SceneCompIds(l_cid, m_cid, c_cid, e_cid, a_cid, coverage, collider)


def rhi_seed_sanctum_lighting(
    mut world: EcsWorld,
    cids: SceneCompIds,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Attaches SceneEnvironment + architectural accent SceneLight to existing Sanctum entities (0 extra entities)."""
    var root = scene_root(world)
    if ecs_is_alive(world, root) and cids.env_cid >= 0:
        _ = ecs_set_typed[SceneEnvironment](
            world, alloc_fn, free_fn, root, cids.env_cid, SceneEnvironment.studio_default()
        )
    # Attach warm architectural skylight spot to Sanctum Light Canopy (entity #8 when full ring is populated)
    var ents = world.entities()
    if Int(world.next_entity_index) > 8 and cids.light_cid >= 0:
        var rec8 = ents[unsafe_offset=8]
        if rec8.is_alive():
            var canopy_eid = UInt64(8) | (UInt64(world.generation_of(8)) << 32)
            var canopy_spot = SceneLight.spot(1.0, 0.94, 0.84, 0.0, -1.0, 0.0, 8.5, 11.0, 32.0, 58.0)
            _ = ecs_set_typed[SceneLight](world, alloc_fn, free_fn, canopy_eid, cids.light_cid, canopy_spot)


def _init_spawn_world_pos(mut world: EcsWorld, eid: UInt64, px: Float32, py: Float32, pz: Float32):
    var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
    var row = Int(rec.row_in_slab)
    if slab_has_col(slab_header(rec.slab_ptr)[], COL_WORLD_X):
        slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=row] = px
        slab_col_f32(rec.slab_ptr, COL_WORLD_Y)[unsafe_offset=row] = py
        slab_col_f32(rec.slab_ptr, COL_WORLD_Z)[unsafe_offset=row] = pz
    slab_mark_row_epoch(rec.slab_ptr, row, world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
    world.waves_dirty = 1


def ecs_spawn_primitive(
    mut world: EcsWorld,
    cids: SceneCompIds,
    prim_kind: UInt32,
    px: Float32,
    py: Float32,
    pz: Float32,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    parent_id: UInt64 = INVALID_ENTITY,
) -> UInt64:
    """Data-oriented 1-click entity spawner (pure ECS component bundles, zero OOP nodes)."""
    var parent = parent_id if (parent_id != INVALID_ENTITY and ecs_is_alive(world, parent_id)) else INVALID_ENTITY
    # Without a hierarchy column, the ECS ignores the parent even when it is alive.
    var mask = COMP_TRANSFORM | COMP_WORLD
    if parent != INVALID_ENTITY:
        mask |= COMP_HIERARCHY

    if prim_kind == PRIM_POINT_LIGHT or prim_kind == PRIM_SPOT_LIGHT or prim_kind == PRIM_DIR_LIGHT:
        var eid = ecs_spawn_archetype(world, alloc_fn, free_fn, mask, 0, parent, px, py, pz)
        if eid == INVALID_ENTITY:
            return INVALID_ENTITY
        _init_spawn_world_pos(world, eid, px, py, pz)
        if cids.light_cid >= 0:
            var lt = SceneLight.point(1.0, 0.90, 0.74, 14.0, 14.0)
            if prim_kind == PRIM_SPOT_LIGHT:
                lt = SceneLight.spot(0.95, 0.96, 1.0, 0.0, -1.0, 0.0, 26.0, 18.0)
            elif prim_kind == PRIM_DIR_LIGHT:
                lt = SceneLight.directional(1.0, 0.95, 0.88, -0.4, -0.82, -0.4, 4.5)
            _ = ecs_set_typed[SceneLight](world, alloc_fn, free_fn, eid, cids.light_cid, lt)
        return eid

    if prim_kind == PRIM_CAMERA:
        var eid = ecs_spawn_archetype(world, alloc_fn, free_fn, mask, 0, parent, px, py, pz)
        if eid == INVALID_ENTITY:
            return INVALID_ENTITY
        _init_spawn_world_pos(world, eid, px, py, pz)
        if cids.camera_cid >= 0:
            _ = ecs_set_typed[SceneCamera](world, alloc_fn, free_fn, eid, cids.camera_cid, SceneCamera.perspective())
        return eid

    if prim_kind == PRIM_EMPTY_GROUP:
        var eid = ecs_spawn_archetype(world, alloc_fn, free_fn, mask, 0, parent, px, py, pz)
        if eid != INVALID_ENTITY:
            _init_spawn_world_pos(world, eid, px, py, pz)
        return eid

    # Renderable 3D primitive mesh (Cube, Sphere, Torus, Capsule, Cylinder, Plane)
    var mesh_id: UInt32 = 0
    var sx: Float32 = 1.0
    var sy: Float32 = 1.0
    var sz: Float32 = 1.0
    var mat_id: UInt32 = 1
    if prim_kind == PRIM_SPHERE:
        mesh_id = 1; mat_id = 2
    elif prim_kind == PRIM_TORUS:
        mesh_id = 2; mat_id = 3
    elif prim_kind == PRIM_CAPSULE:
        mesh_id = 1; sx = 0.70; sy = 1.65; sz = 0.70; mat_id = 1
    elif prim_kind == PRIM_CYLINDER:
        mesh_id = 0; sx = 0.85; sy = 1.80; sz = 0.85; mat_id = 4
    elif prim_kind == PRIM_PLANE:
        mesh_id = 0; sx = 6.0; sy = 0.08; sz = 6.0; mat_id = 4

    var eid = ecs_spawn_archetype(
        world, alloc_fn, free_fn, mask | COMP_RENDER, 0, parent,
        px, py, pz, 0.0, 0.0, 0.0, sx, sy, sz, 0.0, mat_id, 0.0, mesh_id,
    )
    if eid == INVALID_ENTITY:
        return INVALID_ENTITY
    _init_spawn_world_pos(world, eid, px, py, pz)
    if cids.material_cid >= 0:
        _ = ecs_set_typed[PbrMaterial](world, alloc_fn, free_fn, eid, cids.material_cid, PbrMaterial.default_dielectric())
    return eid


@fieldwise_init
struct SceneLightCounts(TrivialRegisterPassable):
    """Enabled scene lights in entity index order, before and after the GPU cap."""
    var requested: UInt32
    var packed: UInt32
    var discarded: UInt32


def rhi_sync_lights_and_env(
    world: EcsWorld,
    cids: SceneCompIds,
    camera_gpu_ptr: UInt64,
) -> UInt32:
    """Pack the first active environment and up to MAX_GPU_LIGHTS enabled lights."""
    return _rhi_sync_lights_and_env[False](world, cids, camera_gpu_ptr).packed


def rhi_sync_lights_and_env_counts(
    world: EcsWorld,
    cids: SceneCompIds,
    camera_gpu_ptr: UInt64,
) -> SceneLightCounts:
    """Pack the same buffer and count enabled overflow. A null buffer skips the sync."""
    return _rhi_sync_lights_and_env[True](world, cids, camera_gpu_ptr)


@always_inline
def _sync_entity_surface(
    world: EcsWorld,
    cids: SceneCompIds,
    surfaces: UInt64,
    idx: Int,
    rec: EntityRecord,
    arch: Archetype,
):
    var draws = Pointer[SurfaceDraw, MutUntrackedOrigin](unsafe_from_address=Int(surfaces) + SURFACE_DRAW_OFFSET)
    var slot = slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=Int(rec.row_in_slab)]
    draws[unsafe_offset=idx].slot = slot
    if cids.material_cid < 0 or not arch.mask256().has(cids.material_cid):
        return
    var surface = PbrMaterial.default_dielectric()
    var entity = UInt64(idx) | (UInt64(world.generation_of(idx)) << 32)
    if not ecs_get_typed[PbrMaterial](world, entity, cids.material_cid, surface):
        return
    var dst = Pointer[PbrMaterial, MutUntrackedOrigin](unsafe_from_address=Int(surfaces) + SURFACE_MASK_BYTES)
    dst[unsafe_offset=idx] = surface
    var draw = SurfaceDraw(0, slot, 0, 0, 0, 0)
    if cids.coverage_cid >= 0 and arch.mask256().has(cids.coverage_cid):
        var options = MaterialCoverage.opaque()
        if (arch.comp_mask & COMP_WORLD) != 0 and ecs_get_typed[MaterialCoverage](world, entity, cids.coverage_cid, options):
            var row = Int(rec.row_in_slab)
            var slab = rec.slab_ptr
            var meta = slab_col_u32(slab, COL_PACKED_META)[unsafe_offset=row]
            draw = SurfaceDraw(
                options.packed(), slot, unpack_mesh_asset_id(meta),
                slab_col_f32(slab, COL_WORLD_X)[unsafe_offset=row], slab_col_f32(slab, COL_WORLD_Y)[unsafe_offset=row],
                slab_col_f32(slab, COL_WORLD_Z)[unsafe_offset=row],
            )
    draws[unsafe_offset=idx] = draw
    var mask = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(surfaces))
    mask[unsafe_offset=idx // 32] |= UInt32(1) << UInt32(idx % 32)


@always_inline
def _sync_entity_env(
    world: EcsWorld, cids: SceneCompIds, eid: UInt64, camera_gpu_ptr: UInt64, mut hdr: GpuLightEnvHeader32,
) -> Bool:
    var p0 = ecs_get_planar_leaf_ptr(world, eid, cids.env_cid, 0)
    if p0 == 0:
        return False
    hdr.sky_mode = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(p0))[]
    hdr.sun_intensity = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.env_cid, 3)))[]
    hdr.exposure_ev100 = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.env_cid, 4)))[]
    hdr.ambient_intensity = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.env_cid, 5)))[]
    hdr.tonemap_mode = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.env_cid, 8)))[]
    hdr.fog_density = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.env_cid, 9)))[]
    var azimuth = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.env_cid, 1)))[]
    var elevation = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.env_cid, 2)))[]
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(camera_gpu_ptr) + CAMERA_SUN_AZIMUTH_OFFSET)[] = azimuth
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(camera_gpu_ptr) + CAMERA_SUN_ELEVATION_OFFSET)[] = elevation
    hdr.flags |= ENV_FLAG_EXPOSURE | ENV_FLAG_AMBIENT | ENV_FLAG_SUN_ANGLES
    return True


@always_inline
def _pack_entity_light(
    world: EcsWorld,
    cids: SceneCompIds,
    eid: UInt64,
    rec: EntityRecord,
    lflags: UInt32,
    basis_cid: Int,
) -> GpuLight64:
    var lkind = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 0)))[]
    var cr = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 1)))[]
    var cg = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 2)))[]
    var cb = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 3)))[]
    var lint = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 4)))[]
    var lrng = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 5)))[]
    var dx = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 6)))[]
    var dy = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 7)))[]
    var dz = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 8)))[]
    var basis = ecs_get_planar_fast[WorldBasis](world, eid, basis_cid)
    if basis:
        # The direction is in the axes of the entity, so a lamp aims with what holds it.
        var b = basis.value()
        var aim = Quat.from_axes(Vec3f(b.xx, b.xy, b.xz), Vec3f(b.yx, b.yy, b.yz)).rotate_vec3(Vec3f(dx, dy, dz))
        dx = aim.x; dy = aim.y; dz = aim.z
    var ic = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 9)))[]
    var oc = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 10)))[]

    var wx: Float32 = 0.0
    var wy: Float32 = 2.0
    var wz: Float32 = 0.0
    var sh = slab_header(rec.slab_ptr)[]
    var row = Int(rec.row_in_slab)
    if slab_has_col(sh, COL_WORLD_X):
        wx = slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=row]
        wy = slab_col_f32(rec.slab_ptr, COL_WORLD_Y)[unsafe_offset=row]
        wz = slab_col_f32(rec.slab_ptr, COL_WORLD_Z)[unsafe_offset=row]

    var ktmp = lkind
    var ftmp = lflags
    var kbits = Pointer(to=ktmp).unsafe_bitcast[Float32]()[]
    var fbits = Pointer(to=ftmp).unsafe_bitcast[Float32]()[]
    return GpuLight64(
        wx, wy, wz, max(lrng, Float32(0.1)),
        cr, cg, cb, max(lint, Float32(0.0)),
        dx, dy, dz, ic,
        oc, kbits, fbits, 0.15,
    )


@always_inline
def _rhi_sync_lights_and_env[count_overflow: Bool](
    world: EcsWorld,
    cids: SceneCompIds,
    camera_gpu_ptr: UInt64,
    surfaces: UInt64 = 0,
) -> SceneLightCounts:
    if camera_gpu_ptr == 0:
        return SceneLightCounts(0, 0, 0)

    var hdr = GpuLightEnvHeader32(0, SKY_MODE_STUDIO, TONEMAP_AGX, ENV_FLAG_LOCAL_RT_SHADOWS, 0.0, 1.0, 1.0, 0.0)
    var out_lights = Pointer[GpuLight64, MutUntrackedOrigin](
        unsafe_from_address=Int(camera_gpu_ptr) + CAMERA_LIGHT_ARRAY_OFFSET
    )
    var n_lights: UInt32 = 0
    var basis_cid = ecs_basis_component(world)
    var discarded: UInt32 = 0
    var ents = world.entities()
    var archs = world.archetypes()
    var lim = min(Int(world.next_entity_index), Int(world.max_entities))

    if surfaces != 0:
        var header = Pointer[SurfaceDraw, MutUntrackedOrigin](unsafe_from_address=Int(surfaces) + SURFACE_DRAW_OFFSET)
        header[].slot = scene_gpu_slot_count(world)

    var found_env = False
    for idx in range(1, lim):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive():
            continue
        var arch = archs[unsafe_offset=Int(rec.archetype_idx)]
        if (arch.comp_mask & (COMP_DISABLED | COMP_PREFAB)) != 0:
            continue
        if surfaces != 0 and idx < SURFACE_CAPACITY and (arch.comp_mask & COMP_RENDER) != 0:
            _sync_entity_surface(world, cids, surfaces, idx, rec, arch)
        var eid = UInt64(idx) | (UInt64(world.generation_of(idx)) << 32)
        if not found_env and cids.env_cid >= 0 and arch.mask256().has(cids.env_cid):
            found_env = _sync_entity_env(world, cids, eid, camera_gpu_ptr, hdr)
        comptime if not count_overflow:
            if Int(n_lights) >= MAX_GPU_LIGHTS:
                continue
        if cids.light_cid >= 0 and arch.mask256().has(cids.light_cid):
            var p_flags = ecs_get_planar_leaf_ptr(world, eid, cids.light_cid, 11)
            if p_flags == 0:
                continue
            var lflags = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(p_flags))[]
            if (lflags & LIGHT_FLAG_ENABLED) == 0:
                continue
            comptime if count_overflow:
                if Int(n_lights) >= MAX_GPU_LIGHTS:
                    discarded += 1
                    continue
            out_lights[unsafe_offset=Int(n_lights)] = _pack_entity_light(world, cids, eid, rec, lflags, basis_cid)
            n_lights += 1

    hdr.light_count = n_lights
    Pointer[GpuLightEnvHeader32, MutUntrackedOrigin](
        unsafe_from_address=Int(camera_gpu_ptr) + CAMERA_LIGHT_HEADER_OFFSET
    )[] = hdr
    return SceneLightCounts(n_lights + discarded, n_lights, discarded)


comptime SURFACE_CAPACITY = 4096
comptime SURFACE_MASK_BYTES = SURFACE_CAPACITY // 8
comptime SURFACE_DRAW_OFFSET = SURFACE_MASK_BYTES + SURFACE_CAPACITY * size_of[PbrMaterial]()
comptime SURFACE_BYTES = SURFACE_DRAW_OFFSET + SURFACE_CAPACITY * size_of[SurfaceDraw]()


def rhi_sync_world_lights_and_env(world: EcsWorld, camera_gpu_ptr: UInt64, surfaces: UInt64 = 0) -> UInt32:
    """Convenience one-call sync looking up SceneCompIds read-only and packing lights/env to GPU BDA."""
    if camera_gpu_ptr == 0:
        return 0
    return _rhi_sync_lights_and_env[False](world, rhi_lookup_scene_comp_ids(world), camera_gpu_ptr, surfaces).packed


def verify_scene_component_layouts():
    comptime assert size_of[SceneLight]() == 48, "SceneLight must be 48 bytes"
    comptime assert size_of[SurfaceDraw]() == 24
    comptime assert size_of[PbrMaterial]() == 48, "PbrMaterial must be 48 bytes"
    comptime assert size_of[SceneCamera]() == 48, "SceneCamera must be 48 bytes"
    comptime assert size_of[SceneEnvironment]() == 48, "SceneEnvironment must be 48 bytes"
    comptime assert size_of[SceneAnimator]() == 64, "SceneAnimator must be 64 bytes"
    comptime assert size_of[GpuLightEnvHeader32]() == 32, "GpuLightEnvHeader32 must be 32 bytes"
    comptime assert size_of[GpuLight64]() == 64, "GpuLight64 must be 64 bytes"
