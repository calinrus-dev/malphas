"""Sanctum vertical-slice project systems entrypoint wired to sim_runtime.gameplay."""

from ecs.archetype import INVALID_ENTITY, entity_index
from scene.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_resolve_role
from scene.scene_state import scene_state_get
from ecs.slab import (
    COL_YAW,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_mark_row_epoch,
)
from ecs.world import EcsWorld, ecs_get_pos_checked, ecs_is_alive, ecs_set_local_pos
from input import InputActionMap
from math.vec import Vec3f
from sim_runtime import (
    GameplayStepReport,
    SanctumDemoArena,
    ThirdPersonCameraRig,
    ThirdPersonController,
    ThirdPersonInput,
    sanctum_demo_step,
    third_person_input_from_map,
)


struct SanctumRuntimeState(Copyable, Movable):
    """Lightweight ECS-side handle binding Sanctum camera & avatar state."""

    var camera: ThirdPersonCameraRig
    var controller: ThirdPersonController

    def __init__(out self):
        self.camera = ThirdPersonCameraRig.default()
        self.controller = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), 0.0), True)


def sanctum_sync_camera_and_avatar(
    mut world: EcsWorld,
    controller: ThirdPersonController,
    camera: ThirdPersonCameraRig,
):
    """Applies controller position/facing and spring-arm camera state to the ECS world."""
    var avatar = ecs_resolve_role(world, ROLE_MOVE)
    if avatar != INVALID_ENTITY and ecs_is_alive(world, avatar):
        var p = controller.body.position
        ecs_set_local_pos(world, avatar, p.x, p.y, p.z)
        var rec = world.entities()[unsafe_offset=Int(entity_index(avatar))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=row] = controller.facing_yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
            )
    camera.sync_to_ecs_camera(world)


def sanctum_tick_with_arena(
    mut world: EcsWorld,
    mut arena: SanctumDemoArena,
    keys: InputActionMap,
    dt: Float32,
) -> GameplayStepReport:
    """Runs one deterministic Sanctum gameplay tick and syncs ECS avatar, relic, and camera."""
    var inp = third_person_input_from_map(keys)
    var report = sanctum_demo_step(arena, inp, dt)
    sanctum_sync_camera_and_avatar(world, arena.controller, arena.camera)
    var relic = ecs_resolve_role(world, ROLE_SPIN)
    if dt > Float32(0.0) and relic != INVALID_ENTITY and ecs_is_alive(world, relic):
        var rec = world.entities()[unsafe_offset=Int(entity_index(relic))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            var angles = slab_col_f32(rec.slab_ptr, COL_YAW)
            var yaw = angles[unsafe_offset=row] + dt * Float32(0.85)
            comptime turn = Float32(6.28318530718)
            angles[unsafe_offset=row] = yaw - turn if yaw >= turn else yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
            )
    return report^


def tick(mut world: EcsWorld, keys: InputActionMap, dt: Float32):
    """Standard project systems tick entrypoint compatible with Workbench Play & Player."""
    guard dt > Float32(0.0) else:
        return
    var inp = third_person_input_from_map(keys)
    var rig = ThirdPersonCameraRig.default()
    var cam_st = scene_state_get(world)
    rig.set_orbit_target(cam_st.cam_yaw + inp.orbit_yaw, cam_st.cam_pitch + inp.orbit_pitch)
    rig.yaw = rig.target_yaw
    rig.pitch = rig.target_pitch

    var avatar = ecs_resolve_role(world, ROLE_MOVE)
    if avatar != INVALID_ENTITY and ecs_is_alive(world, avatar):
        var x: Float32 = 0.0
        var y: Float32 = 0.0
        var z: Float32 = 0.0
        if ecs_get_pos_checked(world, avatar, x, y, z):
            var fwd = rig.forward_xz()
            var right = rig.right_xz()
            var speed = Float32(6.5) if inp.sprint else Float32(3.5)
            var nx = x + (right.x * inp.move_x + fwd.x * inp.move_y) * speed * dt
            var nz = z + (right.z * inp.move_x + fwd.z * inp.move_y) * speed * dt
            ecs_set_local_pos(world, avatar, nx, y, nz)
            rig.pivot = Vec3f(nx, y, nz) + rig.pivot_offset
            rig.sync_to_ecs_camera(world)

    var relic = ecs_resolve_role(world, ROLE_SPIN)
    if relic != INVALID_ENTITY and ecs_is_alive(world, relic):
        var rec = world.entities()[unsafe_offset=Int(entity_index(relic))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            var angles = slab_col_f32(rec.slab_ptr, COL_YAW)
            var yaw = angles[unsafe_offset=row] + dt * Float32(0.85)
            comptime turn = Float32(6.28318530718)
            angles[unsafe_offset=row] = yaw - turn if yaw >= turn else yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, world.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
            )
