# `malphas_behavior` (`packages/behavior`)

Standalone freestanding Mojo 1.3.0 game AI library (depends only on `math`): shared flat behavior trees with per-agent runtime state and cancellation hooks, typed blackboards, and utility scoring with hysteresis.

## Quick Start

```mojo
from behavior import BehaviorTreeBuilder, BtHooks, BtNodeKind, BtRuntime

var builder = BehaviorTreeBuilder[]()
builder.add(BtNodeKind.sequence)
builder.add(BtNodeKind.condition, CAN_SEE_TARGET)
builder.add(BtNodeKind.action, CHASE)
builder.end()
var tree = builder.finish()  # Shared immutable tree asset for all agents
var status = tree.tick(runtimes[agent], hooks, agent, now_ms)
```

Implement `BtHooks` with three methods: `condition(agent, hook)`, `action(agent, hook)`, and `halted(agent, hook)` (invoked when `tree.halt(runtime, hooks, agent)` cancels a running action or a parallel node completes early).

## Main Exports

- Core status and errors (`types.mojo`): `BtStatus`, `BehaviorError`.
- Behavior trees (`tree.mojo`): `BehaviorTree`, `BehaviorTreeBuilder`, `BtHooks`, `BtNode`, `BtNodeKind`, `BtRuntime`, `BT_MAX_PARALLEL_CHILDREN`.
- Blackboard and utility AI (`blackboard.mojo`, `utility.mojo`): `Blackboard[capacity]`, `ResponseShape`, `ResponseCurve`, `UtilitySelector` (`score[capacity]`, `select[capacity]`).

## Test and Build

```bash
pixi run test-standalone
```

Verified at `-O0` and `-O3` with `--Werror` (`tests/test_behavior_standalone.mojo`), and wired into the guard AI of `samples/playable_slice/`.

## Limits

- Tree time uses integer milliseconds (`now_ms`) supplied by the caller; there is no internal wall-clock access.
- Fixed-capacity flat storage means trees and blackboards never allocate during ticks; node and key capacities are checked up front.
