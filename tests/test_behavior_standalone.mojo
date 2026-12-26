"""Standalone isolated test suite for malphas_behavior (depends ONLY on math)."""

from std.memory import bitcast
from std.testing import assert_equal, assert_false, assert_true, TestSuite
from math import Vec3f
from behavior import (
    BehaviorError, BehaviorTree, BehaviorTreeBuilder, Blackboard, BtHooks, BtNodeKind, BtRuntime, BtStatus,
    ResponseCurve, UtilitySelector,
)

comptime S = BtStatus.success; comptime F = BtStatus.failure; comptime R = BtStatus.running
comptime Tree = BehaviorTree[16]; comptime Runtime = BtRuntime[16]


def _parse(spec: String) raises BehaviorError -> Tree:
    """Each token is a node letter and its parameter digit. `E` ends the open node."""
    var kinds = [
        BtNodeKind.sequence, BtNodeKind.selector, BtNodeKind.parallel, BtNodeKind.inverter, BtNodeKind.repeater,
        BtNodeKind.cooldown, BtNodeKind.condition, BtNodeKind.action,
    ]
    var letters = StaticString("SFPIRWCAE").as_bytes()
    var text = spec.as_bytes()
    var b = BehaviorTreeBuilder[16]()
    for i in range(0, len(text), 3):
        var k = 0
        while letters[k] != text[i]:
            k += 1
        if k == len(kinds):
            b.end()
        else:
            b.add(kinds[k], UInt32(text[i + 1] - 48))
    return b.finish()


def _tree(spec: String) raises -> Tree:
    try:
        return _parse(spec)
    except e:
        raise Error("rejected tree: ", spec)


struct Script(BtHooks):
    """Leaf `i` returns `results[i]`. `log` collects the leaves that ran as decimal digits, and `halts` those halted."""

    var results: List[BtStatus]
    var log: Int
    var halts: Int

    def __init__(out self, var results: List[BtStatus]):
        self.results = results^
        self.log = 0
        self.halts = 0

    def condition(mut self, agent: Int, hook: UInt32) -> Bool:
        return self.action(agent, hook) == S

    def action(mut self, agent: Int, hook: UInt32) -> BtStatus:
        self.log = self.log * 10 + Int(hook)
        return self.results[Int(hook)]

    def halted(mut self, agent: Int, hook: UInt32):
        self.halts = self.halts * 10 + Int(hook)


def _expect(
    tree: Tree, mut rt: Runtime, mut hooks: Script, now: UInt32, status: BtStatus, log: Int, halts: Int = 0
) raises:
    hooks.log = 0
    hooks.halts = 0
    assert_true(tree.tick(rt, hooks, 0, now) == status)
    assert_equal(hooks.log, log)
    assert_equal(hooks.halts, halts)


def _halt(tree: Tree, mut rt: Runtime, mut hooks: Script, halts: Int) raises:
    """Halts twice: the second time nothing runs any more."""
    for expected in [halts, 0]:
        hooks.halts = 0
        tree.halt(rt, hooks, 0)
        assert_equal(hooks.halts, expected)


def test_blackboard_types_and_change_tracking() raises:
    var bb = Blackboard[4]()
    assert_true(bb.set_f32(0, 1.5) and bb.set_i32(1, -7) and bb.set_bool(2, True) and bb.set_vec3(3, Vec3f(1, 2, 3)))
    assert_true(bb.get_f32(0) == 1.5 and bb.get_i32(1) == -7 and bb.get_bool(2) and bb.get_vec3(3).z == 3.0)
    assert_true(bb.scalar(1).value() == -7.0 and not bb.scalar(3))
    assert_false(bb.set_i32(0, 1) or bb.set_f32(4, 1.0) or bb.set_f32(-1, 1.0))
    assert_equal(bb.get_i32(0, 9), Int32(9))
    assert_equal(bb.take_dirty(), UInt64(0b1111))
    var seen = bb.generation
    assert_true(bb.set_f32(0, 1.5) and bb.set_i32(1, 8))
    assert_equal(bb.take_dirty(), UInt64(0b0010))
    assert_true(bb.changed_since(1, seen) and not bb.changed_since(0, seen))
    bb.reset()
    assert_equal(bb.take_dirty(), UInt64(0b1111))
    assert_true(bb.changed_since(0, seen) and not bb.scalar(0) and bb.set_i32(0, 1))


def test_composites_resume_the_running_child() raises:
    var tree = _tree("F0 S0 C1 A2 A3 E0 A4 E0")
    var rt = Runtime()
    var hooks = Script([F, S, R, S, S])
    _expect(tree, rt, hooks, 0, R, 12)
    hooks.results[1] = F  # Leaf 1 has finished, so its new result waits for the next run.
    _expect(tree, rt, hooks, 0, R, 2)
    hooks.results[2] = S
    _expect(tree, rt, hooks, 0, S, 23)
    _expect(tree, rt, hooks, 0, S, 14)
    hooks.results = [F, S, R, S, F]
    _expect(tree, rt, hooks, 0, R, 12)
    _halt(tree, rt, hooks, 2)
    _expect(tree, rt, hooks, 0, R, 12)
    hooks.results[2] = F
    _expect(tree, rt, hooks, 0, F, 24)
    _halt(tree, rt, hooks, 0)  # Every action has finished.


def test_parallel_thresholds_and_halt() raises:
    # Leaf 1 finishes on the first tick with `first`, leaf 3 on the second one, and leaf 2 keeps running.
    # A decision halts the actions that still run. The last two columns are those of each tick.
    var cases = [
        ("P1 A1 S0 A2 E0 A3 E0", S, S, S, 123, 23, 2), ("P2 A1 S0 A2 E0 A3 E0", S, R, S, 23, 0, 2),
        ("P2 A1 S0 A2 E0 A3 E0", F, R, R, 23, 0, 0), ("P0 A1 S0 A2 E0 A3 E0", F, F, F, 123, 23, 2),
    ]
    for c in cases:
        var tree = _tree(c[0])
        var rt = Runtime()
        var hooks = Script([F, c[1], R, R])
        _expect(tree, rt, hooks, 0, c[2], 123, c[5])
        hooks.results[3] = S
        _expect(tree, rt, hooks, 0, c[3], c[4], c[6])
        assert_equal(rt.words[2] == 0, c[3] != R)  # The decision halts the sequence around leaf 2.
        _halt(tree, rt, hooks, 2 if c[3] == R else 0)


def test_decorators() raises:
    var tree = _tree("I0 R2 W5 A1 E0 E0 E0")
    var rt = Runtime()
    var hooks = Script([F, R])
    _expect(tree, rt, hooks, 0, R, 1)
    hooks.results[1] = S
    _expect(tree, rt, hooks, 10, R, 1)  # First of two runs, ready again at 15
    _expect(tree, rt, hooks, 14, S, 0)  # The blocked child fails the repeater, and the inverter flips it.
    _expect(tree, rt, hooks, 15, R, 1)
    _halt(tree, rt, hooks, 0)  # The leaf succeeded. The repeater around it runs, but it is not an action.
    _expect(tree, rt, hooks, 19, S, 0)  # Halting does not refresh a cooldown.
    _expect(tree, rt, hooks, 20, R, 1)
    _expect(tree, rt, hooks, 25, F, 1)
    _expect(tree, rt, hooks, UInt32.max - 2, R, 1)
    _expect(tree, rt, hooks, UInt32.max - 1, S, 0)  # The end of the cooldown saturates instead of wrapping.


def test_builder_rejects_malformed_trees() raises:
    var malformed = BehaviorError.malformed_tree
    var cases = [
        ("", malformed), ("E0", malformed), ("S0 A1", malformed), ("S0 E0", malformed), ("A1 A2", malformed),
        ("I0 A1 A2 E0", malformed), ("P3 A1 A2 E0", BehaviorError.invalid_parameter),
        ("S0 A1 A1 A1 A1 A1 A1 A1 A1 A1 A1 A1 A1 A1 A1 A1 A1", BehaviorError.capacity_exceeded),
    ]
    for c in cases:
        var rejected = False
        try:
            _ = _parse(c[0])
        except e:
            rejected = e == c[1]
        assert_true(rejected, c[0])


def test_curves_are_monotonic_and_bounded() raises:
    var curves = [
        ResponseCurve.linear(2.0, -0.5), ResponseCurve.power(2), ResponseCurve.power(5), ResponseCurve.logistic(),
        ResponseCurve.step(0.5), ResponseCurve.smoothstep(0.2, 0.8),
    ]
    for c in curves:
        for i in range(256):
            var y0 = c.eval(Float32(i) / 256.0)
            var y1 = c.eval(Float32(i + 1) / 256.0)
            assert_true(0.0 <= y0 and y0 <= y1 and y1 <= 1.0)
            assert_true(c.inverted().eval(Float32(i) / 256.0) >= c.inverted().eval(Float32(i + 1) / 256.0))
        assert_true(c.eval(0.0) < 0.01 and c.eval(1.0) > 0.99)
    assert_equal(ResponseCurve.power(2).eval(0.5), Float32(0.25))


# Blackboard keys, then the goals of the selector, which are also hooks of the tree.
comptime POS = 0; comptime DISTANCE = 1; comptime HEALTH = 2; comptime GOAL = 3
comptime FLEE = 0; comptime FIGHT = 1; comptime PATROL = 2; comptime CHASE = 3


def _ai() raises -> UtilitySelector[]:
    try:
        var ai = UtilitySelector[](0.1)
        _ = ai.add_action()  # FLEE
        ai.consider(HEALTH, ResponseCurve.logistic(12.0, 0.4).inverted().scaled(0.9, 0.07), 0.0, 100.0)
        ai.consider(DISTANCE, ResponseCurve.power(2), 40.0, 0.0)
        _ = ai.add_action(0.7)  # FIGHT
        ai.consider(DISTANCE, ResponseCurve.linear(), 50.0, 0.0)
        _ = ai.add_action(0.2)  # PATROL
        return ai^
    except e:
        raise Error("rejected selector")


def test_selector_hysteresis_and_vetoes() raises:
    var ai = _ai()
    var bb = Blackboard[4]()
    assert_equal(ai.select(bb), PATROL)  # Absent keys veto the others.
    assert_true(bb.set_i32(HEALTH, 100))
    for start in range(FIGHT, PATROL + 1):
        var goal = start
        for i in range(64):  # FIGHT swings between 0.17 and 0.25 around the 0.2 of PATROL.
            assert_true(bb.set_f32(DISTANCE, Float32(38 - 6 * (i % 2))))
            goal = ai.select(bb, goal)
            assert_equal(goal, start)
    assert_true(bb.set_f32(DISTANCE, 25.0))
    assert_equal(ai.select(bb, PATROL), FIGHT)
    assert_true(bb.set_f32(DISTANCE, Float32(0.0) / Float32(0.0)))
    assert_equal(ai.select(bb, FIGHT), PATROL)


struct Swarm(BtHooks):
    """Agents that chase and strike a target at the origin, and retreat when hurt. They stay on the X axis and move
    by powers of two, because `Vec3f.dot` rounds differently once -O3 fuses its products."""

    var boards: List[Blackboard[4]]

    def __init__(out self, agents: Int):
        self.boards = List[Blackboard[4]](length=agents, fill=Blackboard[4]())
        for i in range(agents):
            _ = self.boards[i].set_vec3(POS, Vec3f(Float32(i * 73 % 997) / 7.0 - 71.0, 0.0, 0.0))
            _ = self.boards[i].set_i32(HEALTH, Int32(20 + i % 81))

    def condition(mut self, agent: Int, hook: UInt32) -> Bool:
        return self.boards[agent].get_i32(GOAL) == Int32(hook)

    def action(mut self, agent: Int, hook: UInt32) -> BtStatus:
        ref bb = self.boards[agent]
        var health = bb.get_i32(HEALTH)
        if hook == FIGHT:
            _ = bb.set_i32(HEALTH, health - 9)
            return S
        var stride = Float32(0.5 if hook == FLEE else (-0.5 if hook == CHASE else 0.125))
        _ = bb.set_vec3(POS, bb.get_vec3(POS) + bb.get_vec3(POS).normalized() * stride)
        if hook == FLEE:
            _ = bb.set_i32(HEALTH, health + 2)
            return S if health > 80 else R
        return R if hook == CHASE and bb.get_f32(DISTANCE) > 3.0 else S

    def halted(mut self, agent: Int, hook: UInt32):
        pass

    def step(mut self, tree: Tree, ai: UtilitySelector[], mut runtime: Runtime, agent: Int, now: UInt32) -> BtStatus:
        ref bb = self.boards[agent]
        _ = bb.set_f32(DISTANCE, bb.get_vec3(POS).length())
        var goal = Int(bb.get_i32(GOAL, -1))
        var picked = ai.select(bb, goal)
        if picked != goal:
            _ = bb.set_i32(GOAL, Int32(picked))
            tree.halt(runtime, self, agent)
        return tree.tick(runtime, self, agent, now)


def _mix(hash: UInt64, value: UInt32) -> UInt64:
    return (hash ^ UInt64(value)) * 0x100000001B3


def test_swarm_checksum() raises:
    var tree = _tree("F0 S0 C0 A0 E0 S0 C1 A3 W4 A1 E0 E0 R4 A2 E0 E0")
    var ai = _ai()
    for reverse in range(2):  # Agents share only the tree and the selector, so their order cannot matter.
        var swarm = Swarm(4096)
        var runtimes = List[Runtime](length=4096, fill=Runtime())
        var checksum = UInt64(0)  # A sum of hashes, which the order of the agents does not change
        for tick in range(120):
            for i in range(4096):
                var agent = 4095 - i if reverse == 1 else i
                var status = swarm.step(tree, ai, runtimes[agent], agent, UInt32(tick))
                checksum += _mix(_mix(UInt64(tick), UInt32(agent)), UInt32(status == S) + 2 * UInt32(status == R))
        for i in range(4096):
            for goal in range(3):
                checksum = _mix(checksum, bitcast[DType.uint32, 1](ai.score(goal, swarm.boards[i])))
            for key in range(4):
                checksum = _mix(checksum, swarm.boards[i].slots[key][0])
        assert_equal(checksum, UInt64(0x6045424A1BDE8132))



struct CooldownHooks(BtHooks):
    var hits: Int
    def __init__(out self):
        self.hits = 0
    def condition(mut self, agent: Int, hook: UInt32) -> Bool:
        return True
    def action(mut self, agent: Int, hook: UInt32) -> BtStatus:
        self.hits += 1
        return S
    def halted(mut self, agent: Int, hook: UInt32):
        pass


def _cooldown_tree() raises -> BehaviorTree[8]:
    try:
        var bc = BehaviorTreeBuilder[8]()
        bc.add(BtNodeKind.cooldown, 100)
        bc.add(BtNodeKind.action, 0)
        bc.end()
        return bc.finish()
    except e:
        raise Error("cooldown tree rejected")


def test_curve_power_extremes_consider_overflow_parallel_cap_and_halt_cooldown() raises:
    assert_equal(ResponseCurve.power(0).eval(0.0), Float32(1.0))
    assert_equal(ResponseCurve.power(3).eval(0.5), Float32(0.125))
    var huge = ResponseCurve.power(UInt32(1_000_000_000))
    assert_equal(huge.eval(0.5), Float32(0.0))
    assert_equal(huge.eval(1.0), Float32(1.0))
    var huge_max = ResponseCurve.power(UInt32.max)
    assert_equal(huge_max.eval(0.5), Float32(0.0))
    assert_equal(huge_max.eval(1.0), Float32(1.0))

    var sel_err = False
    try:
        var ai = UtilitySelector[]()
        _ = ai.add_action()
        ai.consider(0, ResponseCurve.linear(), Float32(-3.0e38), Float32(3.0e38))
    except e:
        sel_err = e == BehaviorError.invalid_parameter
    assert_true(sel_err)

    try:
        var b16 = BehaviorTreeBuilder[32]()
        b16.add(BtNodeKind.parallel, 0)
        for _ in range(16):
            b16.add(BtNodeKind.action, 0)
        b16.end()
        _ = b16.finish()
    except e:
        raise Error("parallel 16 rejected")

    var par_err = False
    try:
        var b17 = BehaviorTreeBuilder[32]()
        b17.add(BtNodeKind.parallel, 0)
        for _ in range(17):
            b17.add(BtNodeKind.action, 0)
        b17.end()
    except e:
        par_err = e == BehaviorError.capacity_exceeded
    assert_true(par_err)

    var ctree = _cooldown_tree()
    var rt = BtRuntime[8]()
    var hooks = CooldownHooks()
    assert_true(ctree.tick(rt, hooks, 0, 10) == S)
    assert_equal(hooks.hits, 1)
    ctree.halt(rt, hooks, 0)
    assert_true(ctree.tick(rt, hooks, 0, 50) == F)
    assert_equal(hooks.hits, 1)
    assert_true(ctree.tick(rt, hooks, 0, 110) == S)
    assert_equal(hooks.hits, 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
