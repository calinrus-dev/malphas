"""Agents on a grid baked from physics bodies: around a wall, past each other, in and out of the crowd."""

from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from gameplay import NavAgents, nav_block_bodies
from math import Vec3f
from nav import NavAgentShape, NavError, NavGrid, NavNode, NavPathStatus, NavScratch
from physics import (
    INVALID_BODY, SHAPE_PLANE, BodyDesc, PhysicsWorld, physics_body_of, physics_despawn_body, physics_spawn_body,
    physics_world_destroy, physics_world_init,
)

comptime DT: Float32 = 1.0 / 60.0
comptime SIDE: Int = 32
comptime AGENT = NavAgentShape(radius=0.4, height=1.8, step_height=0.3)
comptime SPEED: Float32 = 2.0
comptime WALL: UInt64 = 7


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _room() raises -> PhysicsWorld:
    """A floor, and a wall of 1 x 6 m in the middle that belongs to the entity `WALL`."""
    var world = PhysicsWorld.empty()
    assert_equal(physics_world_init(world, _alloc, 64), Int32(0))
    _ = physics_spawn_body(world, BodyDesc.static_box(Vec3f(0.0, -0.5, 0.0), Vec3f(8.0, 0.5, 8.0), user_entity_id=1))
    _ = physics_spawn_body(world, BodyDesc.static_box(Vec3f(0.0, 1.0, 0.0), Vec3f(0.5, 1.0, 3.0), user_entity_id=WALL))
    return world^


def _grid[origin: MutOrigin](cells: Span[UInt32, origin]) raises -> NavGrid[origin]:
    """16 m square around the origin, still without `build`."""
    return NavGrid(cells, SIDE, SIDE, Vec3f(-8.0, 0.0, -8.0), 0.5)


def _at[capacity: Int](agents: NavAgents[capacity], key: UInt64) raises -> Vec3f:
    var at = agents.position(key)
    assert_true(Bool(at), String("no agent ", key))
    return at.value()


def test_path_around_a_wall_never_enters_its_box() raises:
    var room = _room()
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var skip: List[UInt64] = [physics_body_of(room, 1)]
    var grid = _grid(Span(cells))
    nav_block_bodies(grid, room, AGENT, Span(skip))
    grid.build()
    var scratch = NavScratch(Span(nodes))
    var agents = NavAgents[1](neighbor_range=2.0)
    agents.add(1, Vec3f(-5.0, 0.0, 0.0), AGENT.radius, SPEED)
    # The second goal lies inside the wall, so the agent stops beside it.
    for goal in [Vec3f(5.0, 0.0, 0.0), Vec3f(0.2, 0.0, 0.0)]:
        var status = agents.send(1, goal, grid, scratch)
        assert_true(status == (NavPathStatus.found if goal.x == 5.0 else NavPathStatus.unreachable))
        for _ in range(600):
            agents.step(grid, DT)
            var at = _at(agents, 1)
            # The wall grown by the agent radius, less 1 mm of line-test rounding.
            assert_true(abs(at.x) >= 0.899 or abs(at.z) >= 3.399, String("in the wall at ", at.x, " ", at.z))
        var gap = _at(agents, 1).distance(goal)
        assert_true(gap < 0.1 if goal.x == 5.0 else gap < 1.3, String("stopped ", gap, " m from the goal"))
    physics_world_destroy(room, _free)


def test_agent_walks_out_of_an_obstacle() raises:
    var room = _room()
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var skip: List[UInt64] = [physics_body_of(room, 1)]
    var grid = _grid(Span(cells))
    nav_block_bodies(grid, room, AGENT, Span(skip))
    grid.build()
    var scratch = NavScratch(Span(nodes))
    var agents = NavAgents[1](neighbor_range=2.0)
    agents.add(1, Vec3f(0.7, 0.0, 0.0), AGENT.radius, SPEED)
    assert_true(agents.send(1, Vec3f(5.0, 0.0, 2.0), grid, scratch) == NavPathStatus.start_blocked)
    for _ in range(600):
        _ = agents.send(1, Vec3f(5.0, 0.0, 2.0), grid, scratch)
        agents.step(grid, DT)
    assert_true(_at(agents, 1).distance(Vec3f(5.0, 0.0, 2.0)) < 0.1)
    physics_world_destroy(room, _free)


def test_wall_across_the_grid_keeps_an_agent_on_its_side() raises:
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var grid = _grid(Span(cells))
    grid.block_aabb(Vec3f(-0.5, 0.0, -8.0), Vec3f(0.5, 2.0, 8.0), AGENT)
    grid.build()
    var scratch = NavScratch(Span(nodes))
    var agents = NavAgents[1](neighbor_range=2.0)
    agents.add(1, Vec3f(-5.0, 0.0, 0.0), AGENT.radius, SPEED)
    assert_true(agents.send(1, Vec3f(5.0, 0.0, 3.0), grid, scratch) == NavPathStatus.unreachable)
    for _ in range(600):
        agents.step(grid, DT)
    var at = _at(agents, 1)
    assert_true(-1.6 < at.x < -0.899 and abs(at.z - 3.0) < 0.5, String("stopped at ", at.x, " ", at.z))
    assert_true(agents.send(1, Vec3f(-5.0, 0.0, 0.0), grid, scratch) == NavPathStatus.found)
    assert_true(agents.send(2, Vec3f(-5.0, 0.0, 0.0), grid, scratch) == NavPathStatus.unreachable)  # No such agent


def test_long_path_to_the_closest_place_is_truncated() raises:
    """A box stands between the agent and the closest place, so the path there has a corner."""
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var grid = _grid(Span(cells))
    grid.block_aabb(Vec3f(-0.5, 0.0, -8.0), Vec3f(0.5, 2.0, 8.0), AGENT)
    grid.block_aabb(Vec3f(-4.0, 0.0, -2.0), Vec3f(-3.0, 2.0, 2.0), AGENT)
    grid.build()
    var scratch = NavScratch(Span(nodes))
    var start = Vec3f(-6.0, 0.0, 0.0)
    var goal = Vec3f(5.0, 0.0, 0.0)
    var short = NavAgents[1, 1](neighbor_range=2.0)
    short.add(1, start, AGENT.radius, SPEED)
    assert_true(short.send(1, goal, grid, scratch) == NavPathStatus.truncated)
    var long = NavAgents[1](neighbor_range=2.0)
    long.add(1, start, AGENT.radius, SPEED)
    assert_true(long.send(1, goal, grid, scratch) == NavPathStatus.unreachable)


def test_grid_without_an_open_cell_holds_an_agent() raises:
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var grid = _grid(Span(cells))
    grid.block_aabb(Vec3f(-8.0, 0.0, -8.0), Vec3f(8.0, 2.0, 8.0), AGENT)
    grid.build()
    var scratch = NavScratch(Span(nodes))
    var agents = NavAgents[1](neighbor_range=2.0)
    var start = Vec3f(-5.0, 0.0, 0.0)
    agents.add(1, start, AGENT.radius, SPEED)
    assert_true(agents.send(1, Vec3f(5.0, 0.0, 0.0), grid, scratch) == NavPathStatus.start_blocked)
    for _ in range(60):
        agents.step(grid, DT)
    assert_equal(_at(agents, 1).distance(start), 0.0)


def test_skip_leaves_out_the_bodies_of_an_entity() raises:
    var room = _room()
    _ = physics_spawn_body(room, BodyDesc.static_box(Vec3f(5.0, 1.0, 5.0), Vec3f(0.5, 1.0, 0.5)))  # Of no entity
    # A plane in the slot of a box that went away has no box of its own.
    var gone = physics_spawn_body(room, BodyDesc.static_box(Vec3f(-5.0, 1.0, 5.0), Vec3f(0.5, 1.0, 0.5)))
    assert_true(physics_despawn_body(room, gone))
    var plane = BodyDesc.static_box(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0))
    plane.shape_kind = SHAPE_PLANE
    _ = physics_spawn_body(room, plane)
    assert_equal(room.plane_count, 1)

    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var wall_body = physics_body_of(room, WALL)
    for skipped in [INVALID_BODY, wall_body]:
        var skip: List[UInt64] = [INVALID_BODY, skipped]
        var grid = _grid(Span(cells))
        nav_block_bodies(grid, room, AGENT, Span(skip))
        grid.build()
        assert_equal(grid.is_open(grid.cell_at(Vec3f(0.0, 0.0, 0.0))), skipped == wall_body)
        assert_false(grid.is_open(grid.cell_at(Vec3f(5.0, 0.0, 5.0))))
        assert_true(grid.is_open(grid.cell_at(Vec3f(-5.0, 0.0, 5.0))))
    physics_world_destroy(room, _free)


def test_agents_leave_while_the_others_walk() raises:
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var grid = _grid(Span(cells))
    grid.build()
    var scratch = NavScratch(Span(nodes))
    var agents = NavAgents[3](neighbor_range=2.0)
    for i in range(3):
        var z = Float32(3 * i) - 3.0
        agents.add(UInt64(10 * (i + 1)), Vec3f(-5.0, 0.0, z), AGENT.radius, SPEED)
        _ = agents.send(UInt64(10 * (i + 1)), Vec3f(5.0, 0.0, z), grid, scratch)
    var full = False
    try:
        agents.add(40, Vec3f(0.0, 0.0, 7.0), AGENT.radius, SPEED)
    except error:
        full = error == NavError.storage_too_small
    assert_true(full and not agents.position(40))

    for _ in range(60):
        agents.step(grid, DT)
    var last = _at(agents, 30)
    agents.remove(10)
    agents.remove(10)  # It has gone.
    assert_false(Bool(agents.position(10)))
    assert_equal(_at(agents, 30).distance(last), 0.0)
    agents.add(40, Vec3f(-5.0, 0.0, -3.0), AGENT.radius, SPEED)  # Idle in the room that it left
    for _ in range(400):
        agents.step(grid, DT)
    assert_true(_at(agents, 20).distance(Vec3f(5.0, 0.0, 0.0)) < 0.1)
    assert_true(_at(agents, 30).distance(Vec3f(5.0, 0.0, 3.0)) < 0.1)
    assert_equal(_at(agents, 40).distance(Vec3f(-5.0, 0.0, -3.0)), 0.0)


def test_two_agents_meet_head_on() raises:
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var grid = _grid(Span(cells))
    grid.build()
    var scratch = NavScratch(Span(nodes))
    var agents = NavAgents[2](neighbor_range=2.0)
    var ends: List[Vec3f] = [Vec3f(-4.0, 0.0, 0.0), Vec3f(4.0, 0.0, 0.0)]
    for i in range(2):
        agents.add(UInt64(i + 1), ends[i], AGENT.radius, SPEED)
        _ = agents.send(UInt64(i + 1), ends[1 - i], grid, scratch)
    var closest = Float32.max
    for _ in range(600):
        agents.step(grid, DT)
        closest = min(closest, _at(agents, 1).distance(_at(agents, 2)))
    assert_true(2.0 * AGENT.radius - 1e-4 < closest < 2.0, String("closest ", closest))
    for i in range(2):
        assert_true(_at(agents, UInt64(i + 1)).distance(ends[1 - i]) < 0.1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
