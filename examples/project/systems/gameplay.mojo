from ecs import World
from input import InputActionMap
from math.vec import Vec3f
from sim_runtime import PRIM_CUBE, PRIM_SPHERE, find_role, rotate_y, translate


def Spin(mut world: World, dt: Float32):
    """Turn the object with the role `spin` one radian per second. Until the scene binds one, that is the starter cube."""
    var cube = find_role(world, "spin", starter=2, mesh=PRIM_CUBE)
    if cube:
        rotate_y(world, cube.value(), dt)


def MoveWithInput(mut world: World, keys: InputActionMap, dt: Float32):
    """Move the object with the role `move`, or the starter sphere, along X (D/A) and negative Z (W/S)."""
    var move = keys.axis_2d(0, 1, True)
    var sphere = find_role(world, "move", starter=3, mesh=PRIM_SPHERE)
    if sphere and (move[0] != 0 or move[1] != 0):
        var step = 2 * dt
        translate(world, sphere.value(), Vec3f(step * move[0], 0, -step * move[1]))


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    if dt > 0:
        Spin(world, dt)
        MoveWithInput(world, keys, dt)
