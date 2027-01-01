"""First-person game: the player walks, turns and shoots, and waves of foes close in on a player that they see."""

from std.math import atan2, cos, sin, sqrt
from ecs import Entity, EventReader, Mut, World
from hud import (
    HudAnchor, HudBarStyle, HudBlip, HudCanvas, HudDrawList, HudMinimap, HudRect, HudText, draw_bar, draw_minimap,
    draw_text_ascii, draw_world_marker, ease_bar_fill, project_world_marker, rgba8,
)
from input import INPUT_KEY_LEFT, INPUT_KEY_RIGHT, InputActionMap
from math.vec import Vec3f
from physics import physics_raycast
from scene.scene_components import SceneAnimator
from scene.scene_state import scene_set_camera
from sim_runtime import (
    HUD_ACTION_PRESS, ThirdPersonController, cue_tag, find_role, get_position, set_position, set_yaw, sim_change_scene,
    sim_crossed_cues, sim_hud, sim_physics, sim_spawn, sim_view_projection, third_person_input_from_map,
)

from .menu import end_run
from .run import FOE_HEALTH, FULL_HEALTH, MAX_FOES, Foe, Run, Squad, VAULT, WAVES, YARD

comptime EYE_HEIGHT: Float32 = 0.65  # Over the center of the capsule
comptime EYE_ARM: Float32 = 0.2  # The shortest orbit that `scene_set_camera` draws
comptime TURN_SPEED: Float32 = 1.5  # Of the arrow keys, in rad/s
comptime MAX_PITCH: Float32 = 1.4
comptime RANGE: Float32 = 40.0
comptime FOE_SPEED: Float32 = 0.8
comptime FOE_CENTER: Float32 = 0.9  # Half its height
comptime REACH: Float32 = 1.6
comptime WALK: UInt32 = 0  # Clips of a foe
comptime STRIKE: UInt32 = 1
comptime BLOW: UInt64 = cue_tag("blow")  # The cue of the strike that hits. Its value is the damage
comptime EXIT_RADIUS: Float32 = 1.0
comptime BAR_RATE: Float32 = 8.0  # A bar covers most of the way in 1/8 s


@fieldwise_init
struct Hit(TrivialRegisterPassable):
    """The event of a shot that hits a foe."""

    var foe: Entity
    var damage: UInt32


@fieldwise_init
struct Hero(Movable):
    """What the player keeps between ticks and no saved game has. A load starts it anew, at rest."""

    var controller: ThirdPersonController
    var trigger_held: Bool
    var hits: EventReader[Hit]
    var shown_health: Float32


def _flat_distance(a: Vec3f, b: Vec3f) -> Float32:
    return sqrt((a.x - b.x) * (a.x - b.x) + (a.z - b.z) * (a.z - b.z))


def _blows(world: World, foe: Entity) -> UInt32:
    """The damage of the strikes of a foe that landed in the last tick."""
    var damage = UInt32(0)
    for crossed in sim_crossed_cues(world):
        if crossed.cue.tag_hash == BLOW and crossed.entity == foe: damage += crossed.cue.payload_u32
    return damage


def _play_clip(mut world: World, foe: Entity, clip: UInt32):
    var animator = world.get[SceneAnimator](foe).value()
    if animator.clip_index == clip and animator.playing == 1: return
    animator.clip_index = clip
    animator.playing = 1
    _ = world.insert(foe, animator)


def stand_foes(mut world: World):
    """While a menu is open the foes hold still, and their clips cross no cue."""
    var squad = Squad(world)
    for i in range(squad.count):
        var animator = world.get[SceneAnimator](squad.foes[i]).value()
        if animator.playing == 0: continue
        animator.playing = 0
        _ = world.insert(squad.foes[i], animator)


def _place(level: UInt32, i: Int) -> Vec3f:
    """Where foe `i` of a wave comes in."""
    if level == YARD: return Vec3f(0.0, FOE_CENTER, 2.5) if i == 0 else Vec3f(-6.72, FOE_CENTER, 1.28)
    if i == 0: return Vec3f(0.0, FOE_CENTER, 1.0)
    return Vec3f(-6.36, FOE_CENTER, 1.64) if i == 1 else Vec3f(7.07, FOE_CENTER, 0.93)


def _next_wave(mut world: World, mut run: Run, at: Vec3f):
    """Brings in the next wave of the scene once the last one is gone. The second has one foe less, and the vault one more."""
    if run.wave == WAVES or Squad(world).count != 0: return
    run.wave += 1
    var size = Int(run.level) + 2 - Int(run.wave)
    print("WAVE", run.wave, size, at.x, at.z, run.yaw, flush=True)
    for i in range(size):
        var place = _place(run.level, i)
        var foe = sim_spawn(world, "foe", place, atan2(at.x - place.x, at.z - place.z))
        if foe: _ = world.insert(foe.value(), Foe(FOE_HEALTH, 1.0))
        print("FOE", place.x, place.z, flush=True)


def _take_hits(mut world: World, mut hits: EventReader[Hit], mut run: Run):
    """Applies the hits sent since the last call. The world changes at the flush, as the loop still reads it."""
    var left = Squad(world).count
    var commands = world.commands()
    for hit in hits.read(world):
        var foe = world.get[Foe](hit.foe).value()
        foe.health -= min(foe.health, hit.damage)
        if foe.health == 0:
            run.kills += 1
            left -= 1
            _ = commands.despawn_recursive(hit.foe)
        else:
            _ = commands.insert(hit.foe, foe)
        print("SHOT", foe.health, left, run.kills, flush=True)
    _ = world.flush_commands()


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
        var start = get_position(world, player.value()).value()
        kept = Hero(
            ThirdPersonController.spawn(start), False, world.event_reader[Hit](), Float32(run.health) / Float32(FULL_HEALTH),
        )
        var level = YARD if exit else VAULT
        if run.level != level:
            run.level = level
            run.yaw = 0.0
            run.pitch = 0.0
            run.wave = 0
            _next_wave(world, run, start)
        run.report(start, Squad(world).count)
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
        var struck = Entity.from_raw(hit.user_entity_id)
        if hit.hit != 0 and world.has[Foe](struck):
            _ = world.event_writer[Hit]().send(Hit(struck, 1))
        else:
            print("SHOT none", Squad(world).count, run.kills, flush=True)
    hero.trigger_held = trigger
    _take_hits(world, hero.hits, run)
    _next_wave(world, run, at)

    var squad = Squad(world)
    for i in range(squad.count):
        var foe = squad.foes[i]
        var stands = get_position(world, foe).value()
        var gap = _flat_distance(at, stands)
        if gap < REACH:
            run.health -= min(run.health, _blows(world, foe))
            _play_clip(world, foe, STRIKE)
        else:
            _play_clip(world, foe, WALK)
            var seen = physics_raycast(bodies, eye, stands - eye, RANGE)
            if seen.hit == 0 or Entity.from_raw(seen.user_entity_id) != foe: continue
            var step = FOE_SPEED * dt / gap
            set_position(world, foe, stands + Vec3f((at.x - stands.x) * step, 0.0, (at.z - stands.z) * step))
        set_yaw(world, foe, atan2(at.x - stands.x, at.z - stands.z))

    var cleared = squad.count == 0 and run.wave == WAVES
    _ease_bars(world, hero, run, dt)
    _draw(world, run, hero.shown_health, at, aim, cleared)
    if run.health != 0 and cleared and exit:
        if _flat_distance(at, get_position(world, exit.value()).value()) < EXIT_RADIUS:
            _ = sim_change_scene(world, "vault")
    var over = run.health == 0 or (cleared and not exit)
    var ending = StaticString("DEAD") if run.health == 0 else StaticString("WIN")
    if over: run.report(at, squad.count)
    _ = world.insert_resource(hero^)
    _ = world.insert_resource(run^)
    if over: end_run(world, ending)


def _ease_bars(mut world: World, mut hero: Hero, run: Run, dt: Float32):
    """Moves the health bars toward the health that they show."""
    hero.shown_health = ease_bar_fill(hero.shown_health, Float32(run.health) / Float32(FULL_HEALTH), BAR_RATE, dt)
    var foes = world.query[Mut[Foe]]()
    for row in foes.iter(world):
        var foe = row.get[Foe]()
        foe.shown = ease_bar_fill(foe.shown, Float32(foe.health) / Float32(FOE_HEALTH), BAR_RATE, dt)
        row.set(foe)


def _draw(mut world: World, run: Run, shown_health: Float32, at: Vec3f, aim: Vec3f, cleared: Bool):
    var squad = Squad(world)
    ref overlay = sim_hud(world).value()[]
    var canvas = HudCanvas.fit(overlay.width, overlay.height)
    var list = HudDrawList(overlay.storage(), canvas.area)
    var white = rgba8(230, 236, 255)
    var amber = rgba8(255, 200, 100)
    var green = rgba8(120, 220, 110)
    var view = sim_view_projection(world, overlay.width, overlay.height)
    var blips = Array[HudBlip, MAX_FOES + 1](fill=HudBlip(Vec3f(0.0, 0.0, 0.0), green))
    for i in range(squad.count):
        var stands = get_position(world, squad.foes[i]).value()
        blips[i] = HudBlip(stands, amber)
        var marker = project_world_marker(view, stands + Vec3f(0.0, FOE_CENTER + 0.4, 0.0), canvas.area, canvas.px(40.0))
        draw_world_marker(list, marker, canvas.px(18.0), amber)
        if marker.on_screen:
            var fill = world.get[Foe](squad.foes[i]).value().shown
            var w = canvas.px(90.0)
            var over = HudRect(marker.position.x - w * 0.5, marker.position.y - canvas.px(30.0), w, canvas.px(12.0))
            draw_bar(list, over, fill, HudBarStyle(amber, canvas.px(2.0)))
    var shown = squad.count
    var exit = find_role(world, "exit")
    if cleared and exit:
        blips[shown] = HudBlip(get_position(world, exit.value()).value(), green)
        shown += 1
    draw_minimap(
        list, canvas.place(HudAnchor.TOP_RIGHT, 220.0, 220.0, 36.0, 36.0), HudMinimap(at, aim, 12.0, heading_up=True),
        Span(blips)[:shown],
    )
    list.push(canvas.place(HudAnchor.CENTER, 36.0, 6.0), white)
    list.push(canvas.place(HudAnchor.CENTER, 6.0, 36.0), white)
    var bar = canvas.place(HudAnchor.BOTTOM_LEFT, 420.0, 36.0, 36.0, 36.0)
    draw_bar(list, bar, shown_health, HudBarStyle(green, canvas.px(4.0)))
    var text = HudText("KILLS ")
    text.append_int(Int(run.kills))
    text.append("  WAVE ")
    text.append_int(Int(run.wave))
    if cleared and exit: text.append("  EXIT OPEN")
    draw_text_ascii(list, text.view(), canvas.px(36.0), canvas.px(36.0), canvas.px(6.0), white)
    overlay.count = list.count
