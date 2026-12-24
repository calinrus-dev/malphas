"""Compact zero-allocation Workbench UX state."""

comptime LOG_FILTER_ALL: UInt32 = 0
comptime LOG_FILTER_INFO: UInt32 = 1
comptime LOG_FILTER_WARN: UInt32 = 2
comptime LOG_FILTER_ERR: UInt32 = 3


@fieldwise_init
struct WorkbenchUxState(TrivialRegisterPassable):
    """Persistent Workbench UX preferences (console level filter + quick-start banner state)."""

    var log_filter: UInt32
    var welcome_dismissed: UInt8
    var welcome_forced: UInt8
    var pad0: UInt16

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(LOG_FILTER_ALL, 0, 0, 0)
