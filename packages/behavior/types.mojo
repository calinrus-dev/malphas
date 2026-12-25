"""Status and error types shared by the behavior tree and the utility selector."""


enum BtStatus(TrivialRegisterPassable, Equatable):
    """Result of ticking a node. `running` resumes at the same leaf on the next tick."""

    case success
    case failure
    case running


enum BehaviorError(TrivialRegisterPassable, Equatable):
    """Authoring failure of a `BehaviorTreeBuilder` or a `UtilitySelector`."""

    case capacity_exceeded
    case malformed_tree
    case invalid_parameter
