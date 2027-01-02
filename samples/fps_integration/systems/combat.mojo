"""First-person game: the player walks, turns and shoots, and waves of foes hunt a player that they see."""

from std.math import atan2, cos, sin, sqrt
from behavior import (
    BehaviorError, BehaviorTree, BehaviorTreeBuilder, Blackboard, BtHooks, BtNodeKind, BtRuntime, BtStatus,
)
from ecs import Entity, EventReader, Mut, Read, World
from gameplay import NavAgents, NavPathStatus, nav_block_bodies, nav_reachable
from hud import (
    HudAnchor, HudBarStyle, HudBlip, HudCanvas, HudDrawList, HudMinimap, HudRect, HudText, draw_bar, draw_minimap,
    draw_text_ascii, draw_world_marker, ease_bar_fill, project_world_marker, rgba8,
)
from input import INPUT_KEY_LEFT, INPUT_KEY_RIGHT, InputActionMap
from math.vec import Vec3f
from nav import NavAgentShape, NavError, NavGrid, NavNode, NavScratch
from physics import PhysicsWorld, physics_raycast
from scene.scene_components import SceneAnimator
from scene.scene_state import scene_set_camera
from sim_runtime import (
    CollisionLayers, RagdollBone, ThirdPersonController, cue_tag, find_role, get_position, set_position, set_yaw,
    sim_apply_impulse, sim_body_of, sim_change_scene, sim_crossed_cues, sim_hand_pose, sim_hud, sim_physics, sim_ragdoll_pose,
    sim_spawn, sim_view_projection, third_person_input_from_map,
)

from .controls import ACTION_FIRE
from .menu import end_run
from .run import FOE_HEALTH, FULL_HEALTH, MAX_CORPSES, MAX_FOES, Corpse, Foe, Run, Squad, VAULT, WAVES, YARD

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
comptime IDLE: UInt32 = 2  # Also of a corpse, until its bodies have all of its bones
comptime CHEST: UInt32 = 1  # A bone of a foe
comptime CORPSES: UInt32 = 2  # The collision layer of their bodies, which fall on everything
comptime SOLID: UInt32 = ~CORPSES  # What stops shots, the sight of a foe, the player and the paths of the foes
comptime FALL_TIME: Float32 = 0.15  # From the clip to the bodies
comptime PUSH: Float32 = 60.0  # Of the last shot, in N s
comptime BLOW: UInt64 = cue_tag("blow")  # The cue of the strike that hits. Its value is the damage
comptime EXIT_RADIUS: Float32 = 1.0
comptime BAR_RATE: Float32 = 8.0  # A bar covers most of the way in 1/8 s

comptime FOE_SHAPE = NavAgentShape(radius=0.5, height=1.8, step_height=0.3)
comptime SIDE: Int = 40  # Cells of 0.5 m that cover the room
comptime CELL: Float32 = 0.5
comptime CORNER = Vec3f(-10.0, 0.0, -10.0)
comptime SEARCH_TIME: Float32 = 5.0
comptime SEARCH_TURN: Float32 = 2.0  # In rad/s
comptime CLOSE: Float32 = 2.0  # To where it lost the player, from where its search time runs
comptime ARRIVED: Float32 = 0.1
comptime POST_ROOM: Float32 = 1.2  # Two foes with one post stand side by side.
# Keys of the blackboard of a foe. The first two are also conditions of its tree, and so is time left to search.
comptime NEAR: Int = 0
comptime SEEN: Int = 1
comptime LAST: Int = 2  # Where it can stand closest to the place of the player that it knows
comptime LEFT: Int = 3
comptime POST: Int = 4
comptime SENSES: UInt64 = 0b11  # Their dirty bits
# Actions of the tree
comptime ATTACK: UInt32 = 0
comptime CHASE: UInt32 = 1
comptime FOLLOW: UInt32 = 2
comptime SEARCH: UInt32 = 3
comptime RETURN: UInt32 = 4
comptime NODES: Int = 12


@fieldwise_init
struct Hit(TrivialRegisterPassable):
    """The event of a shot that hits a foe."""

    var foe: Entity
    var damage: UInt32


@fieldwise_init
struct Hero(Movable):
    """What the player keeps between ticks and no saved game has. A load starts it anew, at rest."""

    var controller: ThirdPersonController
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


struct Mind(BtHooks, Copyable, Movable):
    """What one foe knows and wants. The leaves of the tree call it."""

    var foe: Entity
    var level: UInt32
    var board: Blackboard[5]
    var at: Vec3f
    var goal: Vec3f
    var yaw: Optional[Float32]  # None until it first turns
    var clip: UInt32
    var dt: Float32
    var stuck: Bool  # No path leads to its goal

    def __init__(out self, foe: Entity, level: UInt32, at: Vec3f):
        """Its post is the closest place where a foe comes in, which for a new foe is where it stands."""
        self.foe = foe
        self.level = level
        self.board = Blackboard[5]()
        self.at = at
        self.goal = at
        self.yaw = None
        self.clip = WALK
        self.dt = 0.0
        self.stuck = False
        var post = 0
        for i in range(1, Int(level) + 1):
            if _flat_distance(at, _place(level, i)) < _flat_distance(at, _place(level, post)): post = i
        _ = self.board.set_i32(POST, Int32(post))

    def condition(mut self, agent: Int, hook: UInt32) -> Bool:
        return self.board.get_f32(LEFT) > 0.0 if hook == UInt32(LEFT) else self.board.get_bool(Int(hook))

    def action(mut self, agent: Int, hook: UInt32) -> BtStatus:
        if hook == ATTACK:
            self.clip = STRIKE
        elif hook == CHASE:
            self.goal = self.board.get_vec3(LAST)
        elif hook == FOLLOW:
            self.goal = self.board.get_vec3(LAST)
            var gap = _flat_distance(self.at, self.goal)
            # Another foe can stand on that place, so half of the search time is enough to get there.
            if gap < ARRIVED or ((gap < CLOSE or self.stuck) and self._wait() < 0.5 * SEARCH_TIME):
                self.goal = self.at
                return BtStatus.success
        elif hook == SEARCH:
            self.yaw = self.yaw.or_else(Float32(0.0)) + SEARCH_TURN * self.dt
            if self._wait() == 0.0: return BtStatus.success
        else:
            var post = _place(self.level, Int(self.board.get_i32(POST)))
            if _flat_distance(self.at, post) > POST_ROOM: self.goal = post
        return BtStatus.running

    def halted(mut self, agent: Int, hook: UInt32):
        pass  # Each tick gives the foe a new goal and clip.

    def _wait(mut self) -> Float32:
        """Spends one tick of the search time and returns what is left."""
        var left = max(self.board.get_f32(LEFT) - self.dt, Float32(0.0))
        _ = self.board.set_f32(LEFT, left)
        return left


struct Hunt(Movable):
    """The minds of the foes and the crowd that they walk in. Like `Hero`, a saved game does not have it."""

    var tree: BehaviorTree[NODES]
    var runtimes: Array[BtRuntime[NODES], MAX_FOES]
    var minds: Array[Mind, MAX_FOES]  # Free without a foe
    var agents: NavAgents[MAX_FOES]

    def __init__(out self) raises BehaviorError:
        var builder = BehaviorTreeBuilder[NODES]()
        builder.add(BtNodeKind.selector)
        builder.add(BtNodeKind.sequence)
        builder.add(BtNodeKind.condition, UInt32(NEAR))
        builder.add(BtNodeKind.action, ATTACK)
        builder.end()
        builder.add(BtNodeKind.sequence)
        builder.add(BtNodeKind.condition, UInt32(SEEN))
        builder.add(BtNodeKind.action, CHASE)
        builder.end()
        builder.add(BtNodeKind.sequence)
        builder.add(BtNodeKind.condition, UInt32(LEFT))
        builder.add(BtNodeKind.action, FOLLOW)
        builder.add(BtNodeKind.action, SEARCH)
        builder.end()
        builder.add(BtNodeKind.action, RETURN)
        builder.end()
        self.tree = builder.finish()
        self.runtimes = Array[BtRuntime[NODES], MAX_FOES](fill=BtRuntime[NODES]())
        self.minds = Array[Mind, MAX_FOES](fill=Mind(Entity.INVALID, YARD, Vec3f(0.0, 0.0, 0.0)))
        self.agents = NavAgents[MAX_FOES](neighbor_range=2.0)

    def muster(mut self, world: World, squad: Squad, level: UInt32) raises NavError:
        """Lets the dead go, and gives a mind to each foe without one."""
        for m in range(MAX_FOES):
            var foe = self.minds[m].foe
            if foe.is_valid() and not world.has[Foe](foe):
                self.agents.remove(UInt64(m + 1))
                self.minds[m].foe = Entity.INVALID
        for i in range(squad.count):
            var foe = squad.foes[i]
            var known = False
            for m in range(MAX_FOES):
                known |= self.minds[m].foe == foe
            if known: continue
            var at = get_position(world, foe).value()
            var m = 0
            while self.minds[m].foe.is_valid(): m += 1
            self.agents.add(UInt64(m + 1), at, FOE_SHAPE.radius, FOE_SPEED)
            self.minds[m] = Mind(foe, level, at)
            self.runtimes[m] = BtRuntime[NODES]()


def _move_foes(
    mut world: World, bodies: PhysicsWorld, mut hunt: Hunt, mut run: Run, squad: Squad, player: Entity, at: Vec3f,
    eye: Vec3f, dt: Float32,
) raises NavError:
    """Lets each foe choose what it does, and then moves all of them at once."""
    hunt.muster(world, squad, run.level)
    var skip = Array[UInt64, MAX_FOES + 1](fill=sim_body_of(bodies, player))
    for i in range(squad.count):
        skip[i] = sim_body_of(bodies, squad.foes[i])
    var cells = Array[UInt32, SIDE * SIDE](fill=0)
    var nodes = Array[NavNode, SIDE * SIDE](fill=NavNode.empty())
    var grid = NavGrid(Span(cells), SIDE, SIDE, CORNER, CELL)
    nav_block_bodies(grid, bodies, FOE_SHAPE, Span(skip), SOLID)
    grid.build()
    var scratch = NavScratch(Span(nodes))

    for m in range(MAX_FOES):
        ref mind = hunt.minds[m]
        if not mind.foe.is_valid(): continue
        mind.at = get_position(world, mind.foe).value()
        mind.goal = mind.at
        mind.clip = WALK
        mind.dt = dt
        var near = _flat_distance(at, mind.at) < REACH
        var ray = physics_raycast(bodies, eye, mind.at - eye, RANGE, SOLID)
        var seen = ray.hit != 0 and Entity.from_raw(ray.user_entity_id) == mind.foe
        _ = mind.board.set_bool(NEAR, near)
        _ = mind.board.set_bool(SEEN, seen)
        if near or seen:
            _ = mind.board.set_vec3(LAST, nav_reachable(grid, mind.at, at))
            _ = mind.board.set_f32(LEFT, SEARCH_TIME)
        # The tree goes on with a running action. A change in what the foe senses makes it choose again.
        if mind.board.take_dirty() & SENSES != 0: hunt.tree.halt(hunt.runtimes[m], mind, m)
        _ = hunt.tree.tick(hunt.runtimes[m], mind, m, 0)
        if mind.clip == STRIKE: run.health -= min(run.health, _blows(world, mind.foe))
        mind.stuck = hunt.agents.send(UInt64(m + 1), mind.goal, grid, scratch) == NavPathStatus.unreachable
    hunt.agents.step(grid, dt)

    for m in range(MAX_FOES):
        ref mind = hunt.minds[m]
        if not mind.foe.is_valid(): continue
        var to = hunt.agents.position(UInt64(m + 1)).value()
        to.y = mind.at.y
        var moved = _flat_distance(to, mind.at)
        if moved > 0.0: set_position(world, mind.foe, to)
        var walks = moved > 0.5 * FOE_SPEED * dt
        _play_clip(world, mind.foe, IDLE if mind.clip == WALK and not walks else mind.clip)
        if mind.board.get_bool(NEAR) or mind.board.get_bool(SEEN):
            mind.yaw = atan2(at.x - mind.at.x, at.z - mind.at.z)
        elif walks:
            mind.yaw = atan2(to.x - mind.at.x, to.z - mind.at.z)
        if mind.yaw: set_yaw(world, mind.foe, mind.yaw.value())


def _tick_foes(
    mut world: World, bodies: PhysicsWorld, mut run: Run, squad: Squad, player: Entity, at: Vec3f, eye: Vec3f, dt: Float32
):
    if not world.resource[Hunt]():
        try:
            if not world.insert_resource(Hunt()): return
        except:
            print("FOES error: malformed tree")
            return
    var kept = world.take_resource[Hunt]()
    var hunt = kept.take()
    try:
        _move_foes(world, bodies, hunt, run, squad, player, at, eye, dt)
    except error:
        print("FOES error", error)
    _ = world.insert_resource(hunt^)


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


def _fall(mut world: World, foe: Entity, place: Vec3f, yaw: Float32, aim: Vec3f, kill: UInt32):
    """Leaves a corpse in place of a foe, pushed along the shot, and removes the oldest one beyond `MAX_CORPSES`."""
    var body = sim_spawn(world, "fallen", place, yaw)
    if not body: return
    _ = sim_hand_pose(world, foe, body.value())
    _play_clip(world, body.value(), IDLE)
    _ = world.insert(body.value(), Corpse(kill))
    var oldest = Entity.INVALID
    var oldest_kill = ~UInt32(0)
    var corpse_count = 0
    var corpses = world.query[Read[Corpse]]()
    for row in corpses.read_iter(world):
        corpse_count += 1
        var k = row.get[Corpse]().kill
        if k <= oldest_kill:
            oldest_kill = k
            oldest = row.entity()
    if corpse_count <= MAX_CORPSES: oldest = Entity.INVALID
    var chest = Entity.INVALID
    var commands = world.commands()
    var limbs = world.query[Read[RagdollBone]]()
    for row in limbs.read_iter(world):
        var bone = row.get[RagdollBone]()
        if bone.weight != 0.0: continue  # Of an older corpse
        _ = commands.insert(row.entity(), CollisionLayers(CORPSES, ~UInt32(0)))
        if bone.bone == CHEST: chest = row.entity()
    _ = world.flush_commands()
    if chest.is_valid(): _ = sim_apply_impulse(world, chest, aim * PUSH)
    if oldest.is_valid(): _ = world.despawn_recursive(oldest)


def loosen_corpses(mut world: World, dt: Float32):
    """Hands the bones of new corpses over to their bodies."""
    var limbs = world.query[Mut[RagdollBone]]()
    for row in limbs.iter(world):
        var bone = row.get[RagdollBone]()
        if bone.weight == 1.0: continue
        bone.weight = min(bone.weight + dt / FALL_TIME, Float32(1.0))
        row.set(bone)


def _take_hits(mut world: World, mut hits: EventReader[Hit], mut run: Run, aim: Vec3f):
    """Applies the hits sent since the last call. The world changes at the flush, as the loop still reads it."""
    var left = Squad(world).count
    var places = Array[Vec3f, MAX_FOES](fill=Vec3f(0.0, 0.0, 0.0))
    var yaws = Array[Float32, MAX_FOES](fill=0.0)
    var gone = Array[Entity, MAX_FOES](fill=Entity.INVALID)
    var dead = 0
    var commands = world.commands()
    for hit in hits.read(world):
        var foe = world.get[Foe](hit.foe).value()
        foe.health -= min(foe.health, hit.damage)
        if foe.health == 0:
            run.kills += 1
            left -= 1
            gone[dead] = hit.foe
            if sim_ragdoll_pose(world, hit.foe, places[dead], yaws[dead]): dead += 1
            _ = commands.despawn_recursive(hit.foe)
        else:
            _ = commands.insert(hit.foe, foe)
        print("SHOT", foe.health, left, run.kills, flush=True)
    _ = world.flush_commands()
    for i in range(dead): _fall(world, gone[i], places[i], yaws[i], aim, run.kills - UInt32(dead - 1 - i))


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
            ThirdPersonController.spawn(start), world.event_reader[Hit](), Float32(run.health) / Float32(FULL_HEALTH),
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
    hero.controller.step(bodies, Vec3f(-s, 0.0, -c), Vec3f(c, 0.0, -s), inp, dt, mask=SOLID)
    var at = hero.controller.body.position
    set_position(world, player.value(), at)
    var eye = at + Vec3f(0.0, EYE_HEIGHT, 0.0)
    var aim = Vec3f(-s * cos(run.pitch), -sin(run.pitch), -c * cos(run.pitch))
    var focus = eye + aim * EYE_ARM
    scene_set_camera(world, run.yaw, run.pitch, EYE_ARM, focus.x, focus.y, focus.z)

    if keys.action_just_pressed(ACTION_FIRE):
        var hit = physics_raycast(bodies, eye, aim, RANGE, SOLID)
        var struck = Entity.from_raw(hit.user_entity_id)
        if hit.hit != 0 and world.has[Foe](struck):
            _ = world.event_writer[Hit]().send(Hit(struck, 1))
        else:
            print("SHOT none", Squad(world).count, run.kills, flush=True)
    _take_hits(world, hero.hits, run, aim)
    _next_wave(world, run, at)

    var squad = Squad(world)
    _tick_foes(world, bodies, run, squad, player.value(), at, eye, dt)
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
    overlay.anchor_count = 0
    for i in range(squad.count):
        var stands = get_position(world, squad.foes[i]).value()
        blips[i] = HudBlip(stands, amber)
        var point = stands + Vec3f(0.0, FOE_CENTER + 0.4, 0.0)
        var marker = project_world_marker(view, point, canvas.area, canvas.px(40.0))
        var first = list.count
        draw_world_marker(list, marker, canvas.px(18.0), amber)
        if marker.on_screen:
            var fill = world.get[Foe](squad.foes[i]).value().shown
            var w = canvas.px(90.0)
            var over = HudRect(marker.position.x - w * 0.5, marker.position.y - canvas.px(30.0), w, canvas.px(12.0))
            draw_bar(list, over, fill, HudBarStyle(amber, canvas.px(2.0)))
            overlay.anchor(point, first, list.count - first)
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
