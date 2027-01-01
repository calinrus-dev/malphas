"""Standalone isolated test suite for malphas_behavior (depends ONLY on math)."""

from std.memory import bitcast
from std.testing import assert_equal, assert_false, assert_true, TestSuite
from math import Vec3f
from behavior import (
    BehaviorError, BehaviorTree, BehaviorTreeBuilder, Blackboard, BtHooks, BtNodeKind, BtRuntime, BtStatus,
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
    assert_true(bb.get_f32(1, 9.0) == 9.0 and bb.get_f32(3, 9.0) == 9.0)  # Keys of another type
    assert_false(bb.set_i32(0, 1) or bb.set_f32(4, 1.0) or bb.set_f32(-1, 1.0))
    assert_equal(bb.get_i32(0, 9), Int32(9))
    assert_equal(bb.take_dirty(), UInt64(0b1111))
    var seen = bb.generation
    assert_true(bb.set_f32(0, 1.5) and bb.set_i32(1, 8))
    assert_equal(bb.take_dirty(), UInt64(0b0010))
    assert_true(bb.changed_since(1, seen) and not bb.changed_since(0, seen))
    bb.reset()
    assert_equal(bb.take_dirty(), UInt64(0b1111))
    assert_true(bb.changed_since(0, seen) and bb.get_f32(0, 9.0) == 9.0 and bb.set_i32(0, 1))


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


def test_parallel_cap_and_halt_cooldown() raises:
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
