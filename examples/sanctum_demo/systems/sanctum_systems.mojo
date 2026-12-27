"""Sanctum project systems: the avatar walks, the camera orbits it and the relic turns."""

from std.math import cos, sin
from scene.scene_state import scene_set_camera, scene_state_get
from ecs import World
from gameplay import SpringArmCamera
from input import InputActionMap
from math.vec import Vec3f
from sim_runtime import find_role, get_position, rotate_y, set_position, third_person_input_from_map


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

    var avatar = find_role(world, "move")
    if avatar:
        var start = get_position(world, avatar.value()).value()
        var s = sin(camera.yaw)
        var c = cos(camera.yaw)
        var speed = Float32(6.5) if inp.sprint else Float32(3.5)
        var way = Vec3f(c * inp.move_x - s * inp.move_y, 0.0, -(s * inp.move_x + c * inp.move_y))
        var to = start + way * (speed * dt)
        set_position(world, avatar.value(), to)
        camera.snap_to(to)
        var at = camera.anchor
        scene_set_camera(world, camera.yaw, camera.pitch, camera.arm_length, at.x, at.y, at.z)

    var relic = find_role(world, "spin")
    if relic:
        rotate_y(world, relic.value(), dt * Float32(0.85))
