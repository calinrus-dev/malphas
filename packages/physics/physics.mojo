"""Public facade for standalone malphas_physics (depends only on math)."""

from .types import (
    BODY_STATIC,
    BODY_KINEMATIC,
    BODY_DYNAMIC,
    SHAPE_SPHERE,
    SHAPE_BOX,
    SHAPE_CAPSULE,
    SHAPE_HULL,
    SHAPE_MESH,
    SHAPE_PLANE,
    SphereShape,
    BoxShape,
    CapsuleShape,
    PlaneShape,
    ColliderShape,
    collider_shape_from_raw,
    BODY_FLAG_ALIVE,
    BODY_FLAG_DYNAMIC,
    BODY_FLAG_KINEMATIC,
    BODY_FLAG_SLEEPING,
    BODY_FLAG_DIRTY_OUT,
    BODY_FLAG_TRIGGER,
    ALL_LAYERS,
    BODY_FLAG_CCD,
    INVALID_BODY,
    PhysicsAllocFn,
    PhysicsFreeFn,
    BodyDesc,
    ContactManifold,
    RaycastHit,
    PhysicsStats,
    PhysicsEvent,
    body_handle_make,
    body_handle_index,
    body_handle_gen,
    verify_physics_layouts,
)
from .inertia import (
    body_world_aabb_extents,
    compute_local_inv_inertia,
    compute_shape_inv_inertia,
    integrate_quat,
    shape_world_aabb_extents,
    world_inv_inertia_mul,
)
from .world import (
    PHYSICS_WORLD_SCHEMA_HASH,
    PhysicsWorld,
    physics_world_required_bytes,
    physics_world_init_in_buffer,
    physics_world_init,
    physics_world_destroy,
    physics_world_reset,
    physics_spawn_body,
    physics_despawn_body,
    physics_is_alive,
    physics_wake_body,
    physics_set_position,
    physics_set_velocity,
    physics_apply_impulse,
    physics_get_position,
    physics_get_velocity,
    physics_get_orientation,
    physics_set_orientation,
    physics_get_angular_velocity,
    physics_set_angular_velocity,
    physics_apply_angular_impulse,
    physics_apply_impulse_at_point,
    physics_is_sleeping,
    physics_set_layers,
    physics_contact_began,
)
from .jobs import DispatchJobsFn
from .solver import physics_step
from .joint_bank import (
    JOINT_FIXED,
    JOINT_DISTANCE,
    JOINT_HINGE,
    JOINT_SLIDER,
    PhysicsJoint,
    PhysicsJointBank,
    physics_joint_bank_init,
    physics_joint_bank_grow,
    physics_joint_bank_destroy,
    physics_joint_add,
    physics_joint_remove,
    physics_joint_set_axis,
    physics_joint_set_cone,
    physics_joint_set_limits,
    physics_joint_set_motor,
    physics_joint_set_spring,
    physics_joint_travel,
    verify_joint_layouts,
)
from .events import (
    PHYS_EVENT_COLLISION,
    PHYS_EVENT_TRIGGER,
    physics_set_trigger,
    physics_collect_events,
)
from .hull import PhysicsHull, physics_hull_build
from .hull_bodies import physics_spawn_hull
from .mesh import PhysicsMesh, physics_mesh_build, physics_mesh_destroy
from .mesh_bodies import physics_spawn_mesh
from .snapshot import physics_snapshot_bytes, physics_snapshot_load, physics_snapshot_save
from .batch import ACT_PER_BODY, ActionKind, OBS_PER_BODY, VectorizedWorld, physics_batch_destroy, physics_batch_init
from .queries import physics_body_of, physics_overlap_sphere, physics_raycast
from .contact import verify_contact_layouts
from .character import (
    SweepHit,
    CharacterConfig,
    CharacterState,
    physics_sweep_capsule,
    physics_sweep_sphere,
    physics_move_character,
)


def verify_constraint_layouts():
    """Layout checks of the joints and contact patches."""
    verify_joint_layouts()
    verify_contact_layouts()
