from std.bit import count_trailing_zeros
from std.math import cos, sin, sqrt
from std.memory import bitcast
from std.sys import size_of
from ecs import World
from ecs.archetype import Archetype, DEFAULT_MAX_ENTITIES, EntityRecord, INVALID_ENTITY, entity_index, make_entity_id
from ecs.slab import (
    COL_GPU_SLOT, COL_PACKED_META, COL_WORLD_X, COL_WORLD_Y, COL_WORLD_Z,
    COMP_DISABLED, COMP_HIERARCHY, COMP_PREFAB, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD,
    DIRTY_CH_EDITOR, DIRTY_CH_RENDER, DIRTY_CH_XFORM,
    slab_blob_col_addr, slab_col_entity_ids, slab_col_f32, slab_col_u32, slab_has_col, slab_header, slab_mark_row_epoch,
    unpack_mesh_asset_id,
)
from ecs.planar_meta import PersistedComponent, PlanarSchema
from ecs.planar_views import planar_gather_uniform_4b
from math.vec import Vec3f
from math.xform import Quat
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_basis import KeepScale, LocalRotation
from ecs.world_storage import ecs_find_component_by_hash
from ecs.world import (
    WorldBasis, ecs_basis_component, ecs_get_planar_fast, ecs_is_alive, ecs_register_typed, ecs_set_typed, ecs_spawn_archetype,
)
from scene.acoustic_material import AcousticMaterial
from scene.gpu_slots import scene_gpu_slot_count
from scene.scene_animation import AnimBlend, AnimCues, MorphWeights, RagdollBone
from scene.scene_refs import ecs_ensure_authored_mesh_cid, ecs_ensure_mesh_asset_cid, ecs_ensure_role_bindings_cid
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


enum Projection(TrivialRegisterPassable, Equatable):
    """Decoded `SceneCamera.proj_kind`. The component keeps the integer."""

    case perspective
    case orthographic

    @staticmethod
    @always_inline
    def from_u32(raw: UInt32) -> Self:
        return Projection.orthographic if raw == PROJ_ORTHOGRAPHIC else Projection.perspective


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


enum PrimitiveKind(TrivialRegisterPassable, Equatable):
    """Decoded `PRIM_*` id. Commands and `AuthoredMeshRef` keep the integer."""

    case cube
    case sphere
    case torus
    case capsule
    case cylinder
    case plane
    case point_light
    case spot_light
    case dir_light
    case camera
    case empty_group

    @staticmethod
    def from_u32(raw: UInt32) -> Self:
        match raw:
            case 2: return PrimitiveKind.sphere
            case 3: return PrimitiveKind.torus
            case 4: return PrimitiveKind.capsule
            case 5: return PrimitiveKind.cylinder
            case 6: return PrimitiveKind.plane
            case 7: return PrimitiveKind.point_light
            case 8: return PrimitiveKind.spot_light
            case 9: return PrimitiveKind.dir_light
            case 10: return PrimitiveKind.camera
            case 11: return PrimitiveKind.empty_group
            case _: return PrimitiveKind.cube


@fieldwise_init
struct SceneLight(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """48-byte Planar SoA light component (Directional, Point, Spot, Area)."""
    comptime COMPONENT_NAME: StaticString = "malphas.SceneLight"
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
struct PbrMaterial(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """48-byte Planar SoA PBR material component (metallic-roughness + emissive + clearcoat)."""
    comptime COMPONENT_NAME: StaticString = "malphas.PbrMaterial"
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
struct MaterialCoverage(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """Optional instance override. An absent component inherits the asset's alpha settings."""
    comptime COMPONENT_NAME: StaticString = "malphas.MaterialCoverage"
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
comptime COLLIDER_HULL: UInt32 = 5
comptime COLLIDER_TRIMESH: UInt32 = 6

@fieldwise_init
struct LevelColliderRef(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """Selects a registered convex hull or static triangle mesh in the world's `LevelColliderBank`."""
    comptime COMPONENT_NAME: StaticString = "malphas.LevelColliderRef"
    var shape_id: UInt32  # 1-based slot in LevelColliderBank (0 = none)
    var flags: UInt32  # LEVEL_REF_FROM_MESH

comptime JOINT_COMP_FIXED: UInt32 = 0
comptime JOINT_COMP_DISTANCE: UInt32 = 1
comptime JOINT_COMP_HINGE: UInt32 = 2
comptime JOINT_COMP_SLIDER: UInt32 = 3
comptime JOINT_COMP_FLAG_ENABLED: UInt32 = 1

@fieldwise_init
struct Joint(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """80-byte Planar SoA physics constraint connecting this entity (B) to `target_entity` (A, or 0 for parent/ground)."""
    comptime COMPONENT_NAME: StaticString = "malphas.Joint"
    var kind: UInt32
    var flags: UInt32
    var target_entity: UInt64
    var anchor_ax: Float32
    var anchor_ay: Float32
    var anchor_az: Float32
    var anchor_bx: Float32
    var anchor_by: Float32
    var anchor_bz: Float32
    var axis_x: Float32
    var axis_y: Float32
    var axis_z: Float32
    var rest_length: Float32
    var stiffness: Float32
    var damping: Float32
    var low_limit: Float32
    var high_limit: Float32
    var motor_speed: Float32
    var motor_force: Float32
    @staticmethod
    def distance(target: UInt64, a: Vec3f, b: Vec3f, length: Float32, stiffness: Float32 = 1.0, damping: Float32 = 0.25) -> Self:
        return Self(JOINT_COMP_DISTANCE, JOINT_COMP_FLAG_ENABLED, target, a.x, a.y, a.z, b.x, b.y, b.z, 0.0, 0.0, 1.0, length, stiffness, damping, 1.0, -1.0, 0.0, 0.0)
    @staticmethod
    def hinge(target: UInt64, a: Vec3f, b: Vec3f, axis: Vec3f, low: Float32 = 1.0, high: Float32 = -1.0, speed: Float32 = 0.0, force: Float32 = 0.0) -> Self:
        return Self(JOINT_COMP_HINGE, JOINT_COMP_FLAG_ENABLED, target, a.x, a.y, a.z, b.x, b.y, b.z, axis.x, axis.y, axis.z, 0.0, 1.0, 0.25, low, high, speed, force)
    @staticmethod
    def fixed(target: UInt64, a: Vec3f, b: Vec3f) -> Self:
        return Self(JOINT_COMP_FIXED, JOINT_COMP_FLAG_ENABLED, target, a.x, a.y, a.z, b.x, b.y, b.z, 0.0, 0.0, 1.0, 0.0, 1.0, 0.25, 1.0, -1.0, 0.0, 0.0)


@fieldwise_init
struct Collider(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """How an entity collides while a project runs. Without one it takes the shape of its mesh."""
    comptime COMPONENT_NAME: StaticString = "malphas.Collider"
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
struct CollisionLayers(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """Two bodies touch if each is in a layer of the mask of the other. One bit per layer."""
    comptime COMPONENT_NAME: StaticString = "malphas.CollisionLayers"
    var layers: UInt32
    var mask: UInt32

    @staticmethod
    def default() -> Self:
        return Self(1, 0xFFFFFFFF)


@fieldwise_init
struct SurfaceDraw(TrivialRegisterPassable):
    var flags: UInt32
    var slot: UInt32
    var mesh: UInt32
    var x: Float32
    var y: Float32
    var z: Float32


struct InstanceSurfaces:
    """Host surface buffer, laid out as in pal/vk_internal.h."""
    var mask: Array[UInt32, SURFACE_CAPACITY // 32]
    var materials: Array[PbrMaterial, SURFACE_CAPACITY]
    var draws: Array[SurfaceDraw, SURFACE_CAPACITY]


@fieldwise_init
struct SceneCamera(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """48-byte Planar SoA camera component (Perspective/Orthographic + physical EV100 exposure)."""
    comptime COMPONENT_NAME: StaticString = "malphas.SceneCamera"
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
struct SceneEnvironment(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """48-byte Planar SoA environment settings (sky model, tone mapper, exposure, fog).

    The angles point toward the sun: azimuth from +Z to +X, elevation from the horizon.
    """
    comptime COMPONENT_NAME: StaticString = "malphas.SceneEnvironment"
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


@fieldwise_init
struct SceneAnimator(Copyable, Movable, TrivialRegisterPassable, PersistedComponent):
    """64-byte Planar SoA skeletal/morph/IK animation controller attached to ECS entities."""
    comptime COMPONENT_NAME: StaticString = "malphas.SceneAnimator"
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
    var joint_cid: Int
    var acoustic_cid: Int
    var cues_cid: Int
    var morphs_cid: Int
    var blend_cid: Int
    var ragdoll_cid: Int
    var layers_cid: Int


def rhi_lookup_scene_comp_ids(world: World) -> SceneCompIds:
    """Finds the ids without registering anything."""
    ref raw = world.raw()
    return SceneCompIds(
        ecs_find_component_by_hash(raw, PlanarSchema[SceneLight].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[PbrMaterial].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[SceneCamera].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[SceneEnvironment].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[SceneAnimator].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[MaterialCoverage].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[Collider].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[Joint].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[AcousticMaterial].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[AnimCues].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[MorphWeights].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[AnimBlend].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[RagdollBone].SCHEMA_HASH),
        ecs_find_component_by_hash(raw, PlanarSchema[CollisionLayers].SCHEMA_HASH),
    )


def rhi_register_scene_components(
    mut world: World,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> SceneCompIds:
    """Idempotently registers every scene component. All worlds use the same ids, so a snapshot of one loads into another."""
    var l_cid = ecs_register_typed[SceneLight](world.raw_mut(), alloc_fn, free_fn)
    var m_cid = ecs_register_typed[PbrMaterial](world.raw_mut(), alloc_fn, free_fn)
    var c_cid = ecs_register_typed[SceneCamera](world.raw_mut(), alloc_fn, free_fn)
    var e_cid = ecs_register_typed[SceneEnvironment](world.raw_mut(), alloc_fn, free_fn)
    var a_cid = ecs_register_typed[SceneAnimator](world.raw_mut(), alloc_fn, free_fn)
    var coverage = ecs_register_typed[MaterialCoverage](world.raw_mut(), alloc_fn, free_fn)
    _ = ecs_ensure_authored_mesh_cid(world, alloc_fn, free_fn)
    _ = ecs_ensure_role_bindings_cid(world, alloc_fn, free_fn)
    _ = ecs_ensure_mesh_asset_cid(world, alloc_fn, free_fn)
    var collider = ecs_register_typed[Collider](world.raw_mut(), alloc_fn, free_fn)
    _ = ecs_register_typed[LevelColliderRef](world.raw_mut(), alloc_fn, free_fn)
    var joint = ecs_register_typed[Joint](world.raw_mut(), alloc_fn, free_fn)
    var cues = ecs_register_typed[AnimCues](world.raw_mut(), alloc_fn, free_fn)
    var morphs = ecs_register_typed[MorphWeights](world.raw_mut(), alloc_fn, free_fn)
    var blend = ecs_register_typed[AnimBlend](world.raw_mut(), alloc_fn, free_fn)
    var ragdoll = ecs_register_typed[RagdollBone](world.raw_mut(), alloc_fn, free_fn)
    var layers = ecs_register_typed[CollisionLayers](world.raw_mut(), alloc_fn, free_fn)
    var acoustic = ecs_register_typed[AcousticMaterial](world.raw_mut(), alloc_fn, free_fn)
    _ = world.register[LocalRotation](); _ = world.register[WorldBasis](); _ = world.register[KeepScale]()
    return SceneCompIds(l_cid, m_cid, c_cid, e_cid, a_cid, coverage, collider, joint, acoustic, cues, morphs, blend, ragdoll, layers)


def rhi_seed_sanctum_lighting(
    mut world: World,
    cids: SceneCompIds,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Attaches SceneEnvironment + architectural accent SceneLight to existing Sanctum entities (0 extra entities)."""
    var root = scene_root(world)
    ref raw = world.raw_mut()
    if ecs_is_alive(raw, root) and cids.env_cid >= 0:
        _ = ecs_set_typed[SceneEnvironment](
            raw, alloc_fn, free_fn, root, cids.env_cid, SceneEnvironment.studio_default()
        )
    # Attach warm architectural skylight spot to Sanctum Light Canopy (entity #8 when full ring is populated)
    var ents = raw.entities()
    if Int(raw.next_entity_index) > 8 and cids.light_cid >= 0:
        var rec8 = ents[unsafe_offset=8]
        if rec8.is_alive():
            var canopy_eid = UInt64(8) | (UInt64(raw.generation_of(8)) << 32)
            var canopy_spot = SceneLight.spot(1.0, 0.94, 0.84, 0.0, -1.0, 0.0, 8.5, 11.0, 32.0, 58.0)
            _ = ecs_set_typed[SceneLight](raw, alloc_fn, free_fn, canopy_eid, cids.light_cid, canopy_spot)


def _init_spawn_world_pos(mut world: World, eid: UInt64, px: Float32, py: Float32, pz: Float32):
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(eid))]
    var row = Int(rec.row_in_slab)
    if slab_has_col(slab_header(rec.slab_ptr)[], COL_WORLD_X):
        slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=row] = px
        slab_col_f32(rec.slab_ptr, COL_WORLD_Y)[unsafe_offset=row] = py
        slab_col_f32(rec.slab_ptr, COL_WORLD_Z)[unsafe_offset=row] = pz
    slab_mark_row_epoch(rec.slab_ptr, row, world.epoch(), DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR)
    world.raw_mut().waves_dirty = 1


def ecs_spawn_primitive(
    mut world: World,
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
    var parent = parent_id if (parent_id != INVALID_ENTITY and ecs_is_alive(world.raw(), parent_id)) else INVALID_ENTITY
    # Without a hierarchy column, the ECS ignores the parent even when it is alive.
    var mask = COMP_TRANSFORM | COMP_WORLD
    if parent != INVALID_ENTITY:
        mask |= COMP_HIERARCHY

    var mesh_id: UInt32 = 0
    var scale = Vec3f(1, 1, 1)
    var mat_id: UInt32 = 1
    var light: Optional[SceneLight] = None
    var kind = PrimitiveKind.from_u32(prim_kind)
    match kind:
        case PrimitiveKind.cube: pass
        case PrimitiveKind.sphere: mesh_id = 1; mat_id = 2
        case PrimitiveKind.torus: mesh_id = 2; mat_id = 3
        case PrimitiveKind.capsule: mesh_id = 1; scale = Vec3f(0.70, 1.65, 0.70)
        case PrimitiveKind.cylinder: scale = Vec3f(0.85, 1.80, 0.85); mat_id = 4
        case PrimitiveKind.plane: scale = Vec3f(6.0, 0.08, 6.0); mat_id = 4
        case PrimitiveKind.point_light: light = SceneLight.point(1.0, 0.90, 0.74, 14.0, 14.0)
        case PrimitiveKind.spot_light: light = SceneLight.spot(0.95, 0.96, 1.0, 0.0, -1.0, 0.0, 26.0, 18.0)
        case PrimitiveKind.dir_light: light = SceneLight.directional(1.0, 0.95, 0.88, -0.4, -0.82, -0.4, 4.5)
        case PrimitiveKind.camera: pass
        case PrimitiveKind.empty_group: pass

    if light or kind == PrimitiveKind.camera or kind == PrimitiveKind.empty_group:
        var eid = ecs_spawn_archetype(world.raw_mut(), alloc_fn, free_fn, mask, 0, parent, px, py, pz)
        if eid == INVALID_ENTITY:
            return INVALID_ENTITY
        _init_spawn_world_pos(world, eid, px, py, pz)
        if light and cids.light_cid >= 0:
            _ = ecs_set_typed[SceneLight](world.raw_mut(), alloc_fn, free_fn, eid, cids.light_cid, light.value())
        if kind == PrimitiveKind.camera and cids.camera_cid >= 0:
            _ = ecs_set_typed[SceneCamera](world.raw_mut(), alloc_fn, free_fn, eid, cids.camera_cid, SceneCamera.perspective())
        return eid

    var eid = ecs_spawn_archetype(
        world.raw_mut(), alloc_fn, free_fn, mask | COMP_RENDER, 0, parent,
        px, py, pz, 0.0, 0.0, 0.0, scale.x, scale.y, scale.z, 0.0, mat_id, 0.0, mesh_id,
    )
    if eid == INVALID_ENTITY:
        return INVALID_ENTITY
    _init_spawn_world_pos(world, eid, px, py, pz)
    if cids.material_cid >= 0:
        _ = ecs_set_typed[PbrMaterial](world.raw_mut(), alloc_fn, free_fn, eid, cids.material_cid, PbrMaterial.default_dielectric())
    return eid


@fieldwise_init
struct SceneLightCounts(TrivialRegisterPassable):
    """Enabled scene lights in entity index order, before and after the GPU cap."""
    var requested: UInt32
    var packed: UInt32
    var discarded: UInt32


def rhi_sync_lights_and_env(
    world: World,
    cids: SceneCompIds,
    camera_gpu_ptr: UInt64,
) -> UInt32:
    """Pack the first active environment and up to MAX_GPU_LIGHTS enabled lights."""
    return rhi_sync_lights_and_env_counts(world, cids, camera_gpu_ptr).packed


@always_inline
def _planar_column(arch: Pointer[Archetype, MutUntrackedOrigin], slab: UInt64, cid: Int) -> Int:
    """Address of the first leaf of a planar component, or 0. Leaves of 4 bytes are one column stride apart."""
    var slot = arch[].find_blob_slot(UInt8(cid)) if cid >= 0 else -1
    if slot < 0 or ((arch[].blob_planar_mask >> UInt32(slot)) & 1) == 0:
        return 0
    return Int(slab_blob_col_addr(slab, slab_header(slab)[], slot, arch[].blob_elem_sizes, arch[].blob_planar_mask))


@fieldwise_init
struct SurfaceCols(TrivialRegisterPassable):
    """Columns that a slab gives to the surface buffer. An address of 0 is a column that it does not have."""
    var slab: UInt64
    var material: Int
    var coverage: Int
    var stride: Int
    var drawn: Bool

    @staticmethod
    def of(world: World, cids: SceneCompIds, rec: EntityRecord) -> Self:
        var arch = world.raw().archetypes().unsafe_offset(Int(rec.archetype_idx))
        var mask = arch[].comp_mask
        return Self(
            rec.slab_ptr,
            _planar_column(arch, rec.slab_ptr, cids.material_cid),
            _planar_column(arch, rec.slab_ptr, cids.coverage_cid) if (mask & COMP_WORLD) != 0 else 0,
            Int(slab_header(rec.slab_ptr)[].col_stride_64) << 6,
            (mask & (COMP_RENDER | COMP_DISABLED | COMP_PREFAB)) == COMP_RENDER,
        )


def _sync_surfaces(world: World, cids: SceneCompIds, mut surfaces: InstanceSurfaces):
    """Write the slot and the material of every drawn entity that the host buffer has room for."""
    surfaces.draws[0].slot = scene_gpu_slot_count(world)
    var ents = world.raw().entities()
    var lim = min(Int(world.raw().next_entity_index), Int(world.raw().max_entities), SURFACE_CAPACITY)
    # Entities of different archetypes alternate in index order.
    var by_arch = Array[SurfaceCols, 8](fill=SurfaceCols(0, 0, 0, 0, False))
    for word in range((lim + 31) // 32):
        # The buffer is mapped memory, so the mask is read once per word.
        var bits: UInt32 = 0
        for idx in range(max(word * 32, 1), min(word * 32 + 32, lim)):
            var rec = ents[unsafe_offset=idx]
            if not rec.is_alive():
                continue
            ref cols = by_arch[Int(rec.archetype_idx) & 7]
            if rec.slab_ptr != cols.slab:
                cols = SurfaceCols.of(world, cids, rec)
            if not cols.drawn:
                continue
            var slab = rec.slab_ptr
            var row = Int(rec.row_in_slab)
            var slot = slab_col_u32(slab, COL_GPU_SLOT)[unsafe_offset=row]
            if cols.material == 0:
                surfaces.draws[idx].slot = slot
                continue
            surfaces.materials[idx] = planar_gather_uniform_4b[PbrMaterial](cols.material, cols.stride, row)
            var draw = SurfaceDraw(0, slot, 0, 0, 0, 0)
            if cols.coverage != 0:
                var options = planar_gather_uniform_4b[MaterialCoverage](cols.coverage, cols.stride, row)
                draw = SurfaceDraw(
                    options.packed(), slot, unpack_mesh_asset_id(slab_col_u32(slab, COL_PACKED_META)[unsafe_offset=row]),
                    slab_col_f32(slab, COL_WORLD_X)[unsafe_offset=row], slab_col_f32(slab, COL_WORLD_Y)[unsafe_offset=row],
                    slab_col_f32(slab, COL_WORLD_Z)[unsafe_offset=row],
                )
            surfaces.draws[idx] = draw
            bits |= UInt32(1) << UInt32(idx % 32)
        if bits != 0:
            surfaces.mask[word] |= bits


@always_inline
def _pack_entity_light(world: World, light_cid: Int, idx: UInt32, basis_cid: Int) -> GpuLight64:
    var rec = world.raw().entities()[unsafe_offset=Int(idx)]
    var eid = make_entity_id(idx, world.raw().generation_of(Int(idx)))
    var light = ecs_get_planar_fast[SceneLight](world.raw(), eid, light_cid).value()
    var aim = Vec3f(light.dir_x, light.dir_y, light.dir_z)
    var basis = ecs_get_planar_fast[WorldBasis](world.raw(), eid, basis_cid)
    if basis:
        # The direction is in the axes of the entity, so a lamp aims with what holds it.
        var b = basis.value()
        aim = Quat.from_axes(Vec3f(b.xx, b.xy, b.xz), Vec3f(b.yx, b.yy, b.yz)).rotate_vec3(aim)

    var wx: Float32 = 0.0
    var wy: Float32 = 2.0
    var wz: Float32 = 0.0
    var sh = slab_header(rec.slab_ptr)[]
    var row = Int(rec.row_in_slab)
    if slab_has_col(sh, COL_WORLD_X):
        wx = slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=row]
        wy = slab_col_f32(rec.slab_ptr, COL_WORLD_Y)[unsafe_offset=row]
        wz = slab_col_f32(rec.slab_ptr, COL_WORLD_Z)[unsafe_offset=row]

    return GpuLight64(
        wx, wy, wz, max(light.range, Float32(0.1)),
        light.color_r, light.color_g, light.color_b, max(light.intensity, Float32(0.0)),
        aim.x, aim.y, aim.z, light.inner_cos,
        light.outer_cos, bitcast[DType.float32](light.kind), bitcast[DType.float32](light.flags), 0.15,
    )


def rhi_sync_lights_and_env_counts(
    world: World,
    cids: SceneCompIds,
    camera_gpu_ptr: UInt64,
) -> SceneLightCounts:
    """Pack the same buffer and count enabled overflow. A null buffer skips the sync."""
    if camera_gpu_ptr == 0:
        return SceneLightCounts(0, 0, 0)

    var block = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(camera_gpu_ptr))
    var out_lights = Span(unsafe_ptr=block.unsafe_offset(CAMERA_LIGHT_ARRAY_OFFSET).unsafe_bitcast[GpuLight64](), length=MAX_GPU_LIGHTS)
    var basis_cid = ecs_basis_component(world.raw())
    var lim = Int(world.raw().next_entity_index)
    var requested = 0
    var packed = 0
    var env_idx = UInt32.max
    var env = SceneEnvironment.studio_default()
    # Rows of a slab are in any order. One bit per entity index sorts the lights of a window of indices.
    comptime WINDOW = 1 << 16
    for first in range(0, lim, WINDOW):
        var enabled = Array[UInt64, WINDOW // 64](fill=0)
        requested = 0
        for a in range(world.archetype_count()):
            var arch = world.raw().archetypes().unsafe_offset(a)
            var mask = arch[].mask256()
            if (mask.w0 & (COMP_DISABLED | COMP_PREFAB)) != 0 or not (mask.has(cids.env_cid) or mask.has(cids.light_cid)):
                continue
            var slab = arch[].head_slab_ptr
            while slab != 0:
                var hdr = slab_header(slab)
                var ids = slab_col_entity_ids(slab)
                var env_col = _planar_column(arch, slab, cids.env_cid)
                var light_col = _planar_column(arch, slab, cids.light_cid)
                var stride = Int(hdr[].col_stride_64) << 6
                for row in range(Int(hdr[].entity_count)):
                    var idx = entity_index(ids[unsafe_offset=row])
                    if env_col != 0 and idx < env_idx:
                        env_idx = idx
                        env = planar_gather_uniform_4b[SceneEnvironment](env_col, stride, row)
                    if light_col == 0 or (planar_gather_uniform_4b[SceneLight](light_col, stride, row).flags & LIGHT_FLAG_ENABLED) == 0:
                        continue
                    requested += 1
                    if Int(idx) // WINDOW == first // WINDOW:
                        enabled[Int(idx) % WINDOW // 64] |= UInt64(1) << UInt64(idx % 64)
                slab = hdr[].next_slab_ptr
        var want = min(requested, MAX_GPU_LIGHTS)
        for word in range((min(lim - first, WINDOW) + 63) // 64):
            while enabled[word] != 0 and packed < want:
                var idx = first + word * 64 + Int(count_trailing_zeros(enabled[word]))
                enabled[word] &= enabled[word] - 1
                out_lights[packed] = _pack_entity_light(world, cids.light_cid, UInt32(idx), basis_cid)
                packed += 1
        if packed == want:
            break

    var header = GpuLightEnvHeader32(0, SKY_MODE_STUDIO, TONEMAP_AGX, ENV_FLAG_LOCAL_RT_SHADOWS, 0.0, 1.0, 1.0, 0.0)
    if env_idx != UInt32.max:
        header.sky_mode = env.sky_mode
        header.sun_intensity = env.sun_intensity
        header.exposure_ev100 = env.exposure_ev100
        header.ambient_intensity = env.ambient_intensity
        header.tonemap_mode = env.tonemap_mode
        header.fog_density = env.fog_density
        block.unsafe_offset(CAMERA_SUN_AZIMUTH_OFFSET).unsafe_bitcast[Float32]()[] = env.sun_azimuth_deg
        block.unsafe_offset(CAMERA_SUN_ELEVATION_OFFSET).unsafe_bitcast[Float32]()[] = env.sun_elevation_deg
        header.flags |= ENV_FLAG_EXPOSURE | ENV_FLAG_AMBIENT | ENV_FLAG_SUN_ANGLES

    header.light_count = UInt32(packed)
    block.unsafe_offset(CAMERA_LIGHT_HEADER_OFFSET).unsafe_bitcast[GpuLightEnvHeader32]()[] = header
    return SceneLightCounts(UInt32(requested), UInt32(packed), UInt32(requested - packed))


comptime SURFACE_CAPACITY = 65536
comptime SURFACE_MASK_BYTES = SURFACE_CAPACITY // 8
comptime SURFACE_DRAW_OFFSET = SURFACE_MASK_BYTES + SURFACE_CAPACITY * size_of[PbrMaterial]()
comptime SURFACE_BYTES = SURFACE_DRAW_OFFSET + SURFACE_CAPACITY * size_of[SurfaceDraw]()


def rhi_sync_world_lights_and_env(world: World, camera_gpu_ptr: UInt64, surfaces: UInt64 = 0) -> UInt32:
    """Convenience one-call sync looking up SceneCompIds read-only and packing lights/env to GPU BDA."""
    if camera_gpu_ptr == 0:
        return 0
    var cids = rhi_lookup_scene_comp_ids(world)
    if surfaces != 0:
        _sync_surfaces(world, cids, Pointer[InstanceSurfaces, MutUntrackedOrigin](unsafe_from_address=Int(surfaces))[])
    return rhi_sync_lights_and_env(world, cids, camera_gpu_ptr)


def verify_scene_component_layouts():
    comptime assert size_of[SceneLight]() == 48, "SceneLight must be 48 bytes"
    comptime assert size_of[SurfaceDraw]() == 24
    comptime assert size_of[InstanceSurfaces]() == SURFACE_BYTES == 8192 + 65536 * (48 + 24), "Surface upload layout"
    comptime assert SURFACE_CAPACITY == DEFAULT_MAX_ENTITIES, "Every entity has a surface"
    comptime assert size_of[PbrMaterial]() == 48, "PbrMaterial must be 48 bytes"
    comptime assert size_of[SceneCamera]() == 48, "SceneCamera must be 48 bytes"
    comptime assert size_of[SceneEnvironment]() == 48, "SceneEnvironment must be 48 bytes"
    comptime assert size_of[SceneAnimator]() == 64, "SceneAnimator must be 64 bytes"
    comptime assert size_of[GpuLightEnvHeader32]() == 32, "GpuLightEnvHeader32 must be 32 bytes"
    comptime assert size_of[GpuLight64]() == 64, "GpuLight64 must be 64 bytes"
