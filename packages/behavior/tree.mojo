"""Behavior tree as one flat preorder array, shared by every agent and ticked without recursion."""

from std.bit import pop_count
from std.sys import size_of
from .types import BehaviorError, BtStatus

comptime BT_MAX_PARALLEL_CHILDREN: Int = 16


enum BtNodeKind(TrivialRegisterPassable, Equatable):
    """Node types, with the meaning of `BtNode.param` for those that use it."""

    case sequence  # Runs children in order until one fails.
    case selector  # Runs children in order until one succeeds.
    case parallel  # Runs all unfinished children each tick until `param` succeed (0: all) or no longer can.
    case inverter  # Swaps success and failure of its child.
    case repeater  # Runs its child once per tick until it fails or has succeeded `param` times (0: no limit).
    case cooldown  # Fails for `param` milliseconds after each success of its child.
    case condition  # Leaf that calls the `BtHooks.condition` hook `param`.
    case action  # Leaf that calls the `BtHooks.action` hook `param`.


@fieldwise_init
struct BtNode(TrivialRegisterPassable):
    """16-byte preorder node. Its first child is the next node, and `end` is one past its subtree."""

    var kind: BtNodeKind
    var ordinal: UInt16  # Position among its siblings
    var parent: UInt16
    var end: UInt16
    var child_count: UInt16
    var param: UInt32


trait BtHooks:
    """Game callbacks of the leaves, dispatched statically. `hook` is the id given to the builder."""

    def condition(mut self, agent: Int, hook: UInt32) -> Bool: ...

    def action(mut self, agent: Int, hook: UInt32) -> BtStatus: ...

    def halted(mut self, agent: Int, hook: UInt32):
        """The tree gave up on the action `hook` after it returned `running`. Stop its path, sound or animation here."""
        ...


struct BtRuntime[capacity: Int = 32](Copyable, Movable):
    """State of one agent in one tree. Do not share a runtime between trees.

    `words[i]` belongs to node `i`: the running child of a sequence or selector, the finished (low half) and
    succeeded (high half) children of a parallel, the completed runs of a repeater, the time a cooldown ends, or 1 for
    an action that returned `running`.
    """

    var words: Array[UInt32, Self.capacity]

    def __init__(out self):
        self.words = Array[UInt32, Self.capacity](fill=0)


@fieldwise_init
struct BehaviorTree[capacity: Int = 32](Copyable, Movable):
    """Immutable tree built by `BehaviorTreeBuilder.finish`.

    `tick` takes `ref self` and inlines its steps, because a plain `self` argument copies the node array.
    """

    var nodes: Array[BtNode, Self.capacity]

    def halt[H: BtHooks](
        self, mut runtime: BtRuntime[Self.capacity], mut hooks: H, agent: Int, node: Int = 0
    ):
        """Abandon what runs under `node`, so its next tick starts from the beginning. Cooldowns keep their time.

        Calls `halted` once for each action that was running.
        """
        for i in range(node, Int(self.nodes[node].end)):
            var n = self.nodes[i]
            if n.kind == BtNodeKind.cooldown:
                continue
            if n.kind == BtNodeKind.action and runtime.words[i] != 0:
                hooks.halted(agent, n.param)
            runtime.words[i] = 0

    def tick[H: BtHooks](
        ref self, mut runtime: BtRuntime[Self.capacity], mut hooks: H, agent: Int, now_ms: UInt32
    ) -> BtStatus:
        """Advance one agent. `now_ms` is a clock that does not decrease or wrap during the life of `runtime`."""
        var node = 0
        while True:
            var status = self._descend(runtime, hooks, agent, now_ms, node)
            while True:
                if node == 0:
                    return status
                var child = node
                node = Int(self.nodes[child].parent)
                var sibling = self._complete_child(runtime, hooks, agent, node, child, now_ms, status)
                if sibling != 0:
                    node = sibling
                    break

    @always_inline
    def _descend[H: BtHooks](
        self, mut runtime: BtRuntime[Self.capacity], mut hooks: H, agent: Int, now_ms: UInt32, mut node: Int
    ) -> BtStatus:
        """Walk from `node` to the leaf to run, or to a cooldown that blocks the way, and return its status."""
        while True:
            var n = self.nodes[node]
            var word = runtime.words[node]
            match n.kind:
                case BtNodeKind.condition:
                    return BtStatus.success if hooks.condition(agent, n.param) else BtStatus.failure
                case BtNodeKind.action:
                    var status = hooks.action(agent, n.param)
                    runtime.words[node] = UInt32(status == BtStatus.running)
                    return status
                case BtNodeKind.sequence: node = max(Int(word), node + 1)
                case BtNodeKind.selector: node = max(Int(word), node + 1)
                case BtNodeKind.parallel: node = self._unfinished_child(word, node + 1, Int(n.end))
                case BtNodeKind.cooldown:
                    if now_ms < word:
                        return BtStatus.failure
                    node += 1
                case _: node += 1

    @always_inline
    def _complete_child[H: BtHooks](
        self, mut runtime: BtRuntime[Self.capacity], mut hooks: H, agent: Int, node: Int, child: Int, now_ms: UInt32,
        mut status: BtStatus,
    ) -> Int:
        """Apply the status of `child` to `node`. Returns the sibling to run next, or 0 with the status of `node`."""
        var n = self.nodes[node]
        var next = Int(self.nodes[child].end)
        if n.kind == BtNodeKind.sequence or n.kind == BtNodeKind.selector:
            var proceed = BtStatus.success if n.kind == BtNodeKind.sequence else BtStatus.failure
            if status == proceed and next < Int(n.end):
                return next
            runtime.words[node] = UInt32(child) if status == BtStatus.running else 0
        match n.kind:
            case BtNodeKind.parallel: return self._complete_parallel_child(runtime, hooks, agent, node, child, status)
            case BtNodeKind.inverter:
                if status != BtStatus.running:
                    status = BtStatus.failure if status == BtStatus.success else BtStatus.success
            case BtNodeKind.repeater:
                if status == BtStatus.failure:
                    runtime.words[node] = 0
                elif status == BtStatus.success:
                    var runs = runtime.words[node] + 1
                    var done = runs == n.param
                    runtime.words[node] = 0 if done or n.param == 0 else runs
                    status = BtStatus.success if done else BtStatus.running
            case BtNodeKind.cooldown:
                if status == BtStatus.success:
                    runtime.words[node] = now_ms + min(n.param, UInt32.max - now_ms)
            case _: pass
        return 0

    @always_inline
    def _complete_parallel_child[H: BtHooks](
        self, mut runtime: BtRuntime[Self.capacity], mut hooks: H, agent: Int, node: Int, child: Int,
        mut status: BtStatus,
    ) -> Int:
        var n = self.nodes[node]
        var finished_bit = UInt32(status != BtStatus.running) << UInt32(self.nodes[child].ordinal)
        var word = runtime.words[node] | finished_bit | (finished_bit << 16 if status == BtStatus.success else 0)
        runtime.words[node] = word
        var next = self._unfinished_child(word, Int(self.nodes[child].end), Int(n.end))
        if next < Int(n.end):
            return next

        var finished = pop_count(word & 0xFFFF)
        var succeeded = pop_count(word >> 16)
        if succeeded >= n.param:
            status = BtStatus.success
        elif finished - succeeded > UInt32(n.child_count) - n.param:
            status = BtStatus.failure
        else:
            status = BtStatus.running
            return 0
        self.halt(runtime, hooks, agent, node)
        return 0

    @always_inline
    def _unfinished_child(self, word: UInt32, first: Int, end: Int) -> Int:
        """The first child from `first` without a finished bit, or `end`."""
        var child = first
        while child < end and (word >> UInt32(self.nodes[child].ordinal)) & 1 != 0:
            child = Int(self.nodes[child].end)
        return child


struct BehaviorTreeBuilder[capacity: Int = 32](Copyable, Movable):
    """Preorder authoring: each composite or decorator takes the nodes added until its `end`."""

    var nodes: Array[BtNode, Self.capacity]
    var count: Int
    var open: Int  # Node that receives children, -1 outside the root

    def __init__(out self):
        comptime assert size_of[BtNode]() == 16
        comptime assert 1 <= Self.capacity and Self.capacity <= 65535, "BtNode links are 16 bits wide"
        self.nodes = Array[BtNode, Self.capacity](fill=BtNode(BtNodeKind.action, 0, 0, 0, 0, 0))
        self.count = 0
        self.open = -1

    def add(mut self, kind: BtNodeKind, param: UInt32 = 0) raises BehaviorError:
        """Append a node to the open one. Every kind but the two leaves becomes the open node."""
        if self.count == Self.capacity:
            raise BehaviorError.capacity_exceeded
        if self.count > 0 and self.open < 0:
            raise BehaviorError.malformed_tree
        var node = BtNode(kind, 0, 0, UInt16(self.count + 1), 0, param)
        if self.open >= 0:
            node.parent = UInt16(self.open)
            node.ordinal = self.nodes[self.open].child_count
            self.nodes[self.open].child_count += 1
        self.nodes[self.count] = node
        if kind != BtNodeKind.condition and kind != BtNodeKind.action:
            self.open = self.count
        self.count += 1

    def end(mut self) raises BehaviorError:
        """Close the innermost open composite or decorator."""
        if self.open < 0:
            raise BehaviorError.malformed_tree
        var n = self.nodes[self.open]
        var composite = n.kind == BtNodeKind.sequence or n.kind == BtNodeKind.selector or n.kind == BtNodeKind.parallel
        if n.child_count == 0 or (not composite and n.child_count > 1):
            raise BehaviorError.malformed_tree
        if n.kind == BtNodeKind.parallel:
            if Int(n.child_count) > BT_MAX_PARALLEL_CHILDREN:
                raise BehaviorError.capacity_exceeded
            if n.param > UInt32(n.child_count):
                raise BehaviorError.invalid_parameter
            if n.param == 0:
                n.param = UInt32(n.child_count)
        n.end = UInt16(self.count)
        self.nodes[self.open] = n
        self.open = Int(n.parent) if self.open > 0 else -1

    def finish(self) raises BehaviorError -> BehaviorTree[Self.capacity]:
        if self.count == 0 or self.open >= 0:
            raise BehaviorError.malformed_tree
        return BehaviorTree[Self.capacity](self.nodes.copy())
