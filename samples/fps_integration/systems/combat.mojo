"""First-person game: the player walks, turns and shoots, and the foes close in on a player that they see."""

from std.math import cos, sin, sqrt
from ecs import Entity, World
from hud import HudAnchor, HudBarStyle, HudCanvas, HudDrawList, HudText, draw_bar, draw_text_ascii, rgba8
from input import INPUT_KEY_LEFT, INPUT_KEY_RIGHT, InputActionMap
from math.vec import Vec3f
from physics import physics_raycast
from scene.scene_state import scene_set_camera
from sim_runtime import (
    HUD_ACTION_PRESS, ThirdPersonController, find_role, get_position, set_position, sim_change_scene, sim_hud, sim_physics,
    third_person_input_from_map,
)

from .menu import end_run
from .run import FOE_HEALTH, FOES, FULL_HEALTH, Run, VAULT, YARD

comptime EYE_HEIGHT: Float32 = 0.65  # Over the center of the capsule
comptime EYE_ARM: Float32 = 0.2  # The shortest orbit that `scene_set_camera` draws
comptime TURN_SPEED: Float32 = 1.5  # Of the arrow keys, in rad/s
comptime MAX_PITCH: Float32 = 1.4
comptime RANGE: Float32 = 40.0
comptime FOE_SPEED: Float32 = 0.8
comptime REACH: Float32 = 1.6
comptime BLOW: UInt32 = 10
comptime BLOW_PAUSE: Float32 = 0.5
comptime EXIT_RADIUS: Float32 = 1.0


@fieldwise_init
struct Hero(Movable):
    """What the player keeps between ticks and no saved game has. A load starts it anew, at rest."""

    var controller: ThirdPersonController
    var trigger_held: Bool
    var pause: Float32  # Seconds until the next blow


def _foe_role(i: Int) -> StaticString:
    if i == 0: return "foe_0"
    return StaticString("foe_1") if i == 1 else StaticString("foe_2")


def _flat_distance(a: Vec3f, b: Vec3f) -> Float32:
    return sqrt((a.x - b.x) * (a.x - b.x) + (a.z - b.z) * (a.z - b.z))


def tick_combat(mut world: World, keys: InputActionMap, dt: Float32):
    var physics = sim_physics(world)
    var player = find_role(world, "player")
    guard physics and player else:
        return
    ref bodies = physics.value()[]
    var going = world.take_resource[Run]()
    var run = going.take()
    var exit = find_role(world, "exit")
    var kept = world.take_resource[Hero]()
    if not kept:
        kept = Hero(ThirdPersonController.spawn(get_position(world, player.value()).value()), False, 0.0)
        var level = YARD if exit else VAULT
        if run.level != level:
            run.level = level
            run.yaw = 0.0
            run.pitch = 0.0
            for i in range(FOES): run.foes[i] = FOE_HEALTH if find_role(world, _foe_role(i)) else 0
        run.report(kept.value().controller.body.position)
    var hero = kept.take()

    var inp = third_person_input_from_map(keys)
    var side = Int(keys.is_key_down(INPUT_KEY_LEFT)) - Int(keys.is_key_down(INPUT_KEY_RIGHT))
    run.yaw += inp.orbit_yaw + Float32(side) * TURN_SPEED * dt
    run.pitch = min(max(run.pitch + inp.orbit_pitch, -MAX_PITCH), MAX_PITCH)
    var s = sin(run.yaw)
    var c = cos(run.yaw)
    hero.controller.step(bodies, Vec3f(-s, 0.0, -c), Vec3f(c, 0.0, -s), inp, dt)
    var at = hero.controller.body.position
    set_position(world, player.value(), at)
    var eye = at + Vec3f(0.0, EYE_HEIGHT, 0.0)
    var aim = Vec3f(-s * cos(run.pitch), -sin(run.pitch), -c * cos(run.pitch))
    var focus = eye + aim * EYE_ARM
    scene_set_camera(world, run.yaw, run.pitch, EYE_ARM, focus.x, focus.y, focus.z)

    var trigger = keys.is_key_down(UInt32(ord("F")))
    if keys.action_just_pressed(HUD_ACTION_PRESS) or (trigger and not hero.trigger_held):
        var hit = physics_raycast(bodies, eye, aim, RANGE)
        var struck = StaticString("none")
        for i in range(FOES):
            var foe = find_role(world, _foe_role(i))
            if hit.hit != 0 and foe and Entity.from_raw(hit.user_entity_id) == foe.value():
                struck = _foe_role(i)
                run.foes[i] -= 1
                if run.foes[i] == 0:
                    run.kills += 1
                    _ = world.despawn(foe.value())
        print("SHOT", struck, run.foes[0], run.foes[1], run.foes[2], run.kills, flush=True)
    hero.trigger_held = trigger

    hero.pause = max(hero.pause - dt, 0.0)
    for i in range(FOES):
        var foe = find_role(world, _foe_role(i))
        if not foe: continue
        var stands = get_position(world, foe.value()).value()
        var gap = _flat_distance(at, stands)
        if gap < REACH:
            if hero.pause == 0.0 and run.health != 0:
                run.health -= BLOW
                hero.pause = BLOW_PAUSE
            continue
        var seen = physics_raycast(bodies, eye, stands - eye, RANGE)
        if seen.hit != 0 and Entity.from_raw(seen.user_entity_id) == foe.value():
            var step = FOE_SPEED * dt / gap
            set_position(world, foe.value(), stands + Vec3f((at.x - stands.x) * step, 0.0, (at.z - stands.z) * step))

    _draw(world, run)
    if run.health != 0 and run.cleared() and exit:
        if _flat_distance(at, get_position(world, exit.value()).value()) < EXIT_RADIUS:
            _ = sim_change_scene(world, "vault")
    var over = run.health == 0 or (run.cleared() and not exit)
    var ending = StaticString("DEAD") if run.health == 0 else StaticString("WIN")
    if over: run.report(at)
    _ = world.insert_resource(hero^)
    _ = world.insert_resource(run^)
    if over: end_run(world, ending)


def _draw(mut world: World, run: Run):
    ref overlay = sim_hud(world).value()[]
    var canvas = HudCanvas.fit(overlay.width, overlay.height)
    var list = HudDrawList(overlay.storage(), canvas.area)
    var white = rgba8(230, 236, 255)
    list.push(canvas.place(HudAnchor.CENTER, 36.0, 6.0), white)
    list.push(canvas.place(HudAnchor.CENTER, 6.0, 36.0), white)
    var bar = canvas.place(HudAnchor.BOTTOM_LEFT, 420.0, 36.0, 36.0, 36.0)
    draw_bar(list, bar, Float32(run.health) / Float32(FULL_HEALTH), HudBarStyle(rgba8(120, 220, 110), canvas.px(4.0)))
    var text = HudText("KILLS ")
    text.append_int(Int(run.kills))
    if run.level == YARD and run.cleared(): text.append("  EXIT OPEN")
    draw_text_ascii(list, text.view(), canvas.px(36.0), canvas.px(36.0), canvas.px(6.0), white)
    overlay.count = list.count
