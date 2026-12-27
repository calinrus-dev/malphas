"""Sanctum vertical-slice project systems entrypoint wired to the Sanctum arena."""

from std.math import cos, sin
from ecs.archetype import INVALID_ENTITY, entity_index
from scene.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_resolve_role
from scene.scene_state import scene_set_camera, scene_state_get
from ecs.slab import (
    COL_YAW,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_mark_row_epoch,
)
from ecs import Entity, World
from ecs.world import ecs_get_pos_checked, ecs_set_local_pos
from gameplay import SpringArmCamera
from input import InputActionMap
from math.vec import Vec3f
from sim_runtime import ThirdPersonController, third_person_input_from_map

from .sanctum_arena import GameplayStepReport, SanctumDemoArena, sanctum_demo_step


struct SanctumRuntimeState(Copyable, Movable):
    """Lightweight ECS-side handle binding Sanctum camera & avatar state."""

    var camera: SpringArmCamera
    var controller: ThirdPersonController

    def __init__(out self):
        self.controller = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), 0.0), True)
        self.camera = SpringArmCamera(self.controller.body.position)


def sanctum_sync_camera_and_avatar(
    mut world: World,
    controller: ThirdPersonController,
    camera: SpringArmCamera,
):
    """Applies controller position/facing and spring-arm camera state to the ECS world."""
    var avatar = ecs_resolve_role(world, ROLE_MOVE)
    if avatar != INVALID_ENTITY and world.is_alive(Entity.from_raw(avatar)):
        var p = controller.body.position
        ecs_set_local_pos(world.raw_mut(), avatar, p.x, p.y, p.z)
        var rec = world.raw().entities()[unsafe_offset=Int(entity_index(avatar))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=row] = controller.facing_yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, world.epoch(), DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
            )
    var focus, distance = camera.orbit_view()
    scene_set_camera(world, camera.view_yaw, camera.view_pitch, distance, focus.x, focus.y, focus.z)


def sanctum_tick_with_arena(
    mut world: World,
    mut arena: SanctumDemoArena,
    keys: InputActionMap,
    dt: Float32,
) -> GameplayStepReport:
    """Runs one deterministic Sanctum gameplay tick and syncs ECS avatar, relic, and camera."""
    var inp = third_person_input_from_map(keys)
    var report = sanctum_demo_step(arena, inp, dt)
    sanctum_sync_camera_and_avatar(world, arena.controller, arena.camera)
    var relic = ecs_resolve_role(world, ROLE_SPIN)
    if dt > Float32(0.0) and relic != INVALID_ENTITY and world.is_alive(Entity.from_raw(relic)):
        var rec = world.raw().entities()[unsafe_offset=Int(entity_index(relic))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            var angles = slab_col_f32(rec.slab_ptr, COL_YAW)
            var yaw = angles[unsafe_offset=row] + dt * Float32(0.85)
            comptime turn = Float32(6.28318530718)
            angles[unsafe_offset=row] = yaw - turn if yaw >= turn else yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, world.epoch(), DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
            )
    return report^


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    """Standard project systems tick entrypoint compatible with Workbench Play & Player."""
    guard dt > Float32(0.0) else:
        return
    var inp = third_person_input_from_map(keys)
    var camera = SpringArmCamera(Vec3f(0.0, 0.0, 0.0))
    var cam_st = scene_state_get(world)
    camera.yaw = cam_st.cam_yaw
    camera.pitch = cam_st.cam_pitch
    camera.orbit(inp.orbit_yaw, inp.orbit_pitch)

    var avatar = ecs_resolve_role(world, ROLE_MOVE)
    if avatar != INVALID_ENTITY and world.is_alive(Entity.from_raw(avatar)):
        var x: Float32 = 0.0
        var y: Float32 = 0.0
        var z: Float32 = 0.0
        if ecs_get_pos_checked(world.raw(), avatar, x, y, z):
            var s = sin(camera.yaw)
            var c = cos(camera.yaw)
            var speed = Float32(6.5) if inp.sprint else Float32(3.5)
            var nx = x + (c * inp.move_x - s * inp.move_y) * speed * dt
            var nz = z - (s * inp.move_x + c * inp.move_y) * speed * dt
            ecs_set_local_pos(world.raw_mut(), avatar, nx, y, nz)
            camera.snap_to(Vec3f(nx, y, nz))
            var at = camera.anchor
            scene_set_camera(world, camera.yaw, camera.pitch, camera.arm_length, at.x, at.y, at.z)

    var relic = ecs_resolve_role(world, ROLE_SPIN)
    if relic != INVALID_ENTITY and world.is_alive(Entity.from_raw(relic)):
        var rec = world.raw().entities()[unsafe_offset=Int(entity_index(relic))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            var angles = slab_col_f32(rec.slab_ptr, COL_YAW)
            var yaw = angles[unsafe_offset=row] + dt * Float32(0.85)
            comptime turn = Float32(6.28318530718)
            angles[unsafe_offset=row] = yaw - turn if yaw >= turn else yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, world.epoch(), DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR
            )
