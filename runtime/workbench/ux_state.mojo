"""Compact zero-allocation Workbench UX state and editor shortcut constants."""

comptime LOG_FILTER_ALL: UInt32 = 0
comptime LOG_FILTER_INFO: UInt32 = 1
comptime LOG_FILTER_WARN: UInt32 = 2
comptime LOG_FILTER_ERR: UInt32 = 3

# Normalized F5 shortcut keycode (consecutive after KEY_F12 = 15, below ASCII 32).
comptime WORKBENCH_KEY_F5: UInt32 = 16
comptime WORKBENCH_X11_F5: UInt32 = 0xFFC2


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
