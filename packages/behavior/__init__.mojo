"""Standalone Malphas Behavior Tree & Utility AI Package (`malphas_behavior`, depends only on `math`).

Quick-start (`Hooks` implements `BtHooks`):
    from behavior import BehaviorTreeBuilder, BtNodeKind, BtRuntime
    var builder = BehaviorTreeBuilder[]()
    builder.add(BtNodeKind.sequence)
    builder.add(BtNodeKind.condition, CAN_SEE_TARGET)
    builder.add(BtNodeKind.action, CHASE)
    builder.end()
    var tree = builder.finish()  # One asset for every agent
    var status = tree.tick(runtimes[agent], hooks, agent, now_ms)
"""

from .types import BehaviorError, BtStatus
from .blackboard import Blackboard
from .tree import (
    BT_MAX_PARALLEL_CHILDREN, BehaviorTree, BehaviorTreeBuilder, BtHooks, BtNode, BtNodeKind, BtRuntime,
)
from .utility import ResponseCurve, ResponseShape, UtilitySelector
