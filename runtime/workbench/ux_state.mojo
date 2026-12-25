"""Compact zero-allocation Workbench UX state."""

from std.utils import StaticTuple
from workbench.state_types import LOG_ERR, LOG_INFO, LOG_WARN


enum LogFilter(TrivialRegisterPassable, Equatable):
    """Severity shown in the Console."""

    case all
    case info
    case warn
    case err

    def accepts(self, level: UInt8) -> Bool:
        match self:
            case LogFilter.all: return True
            case LogFilter.info: return level == LOG_INFO
            case LogFilter.warn: return level == LOG_WARN
            case LogFilter.err: return level == LOG_ERR

    def to_u32(self) -> UInt32:
        match self:
            case LogFilter.all: return 0
            case LogFilter.info: return 1
            case LogFilter.warn: return 2
            case LogFilter.err: return 3


@fieldwise_init
struct WorkbenchUxState(TrivialRegisterPassable):
    """Persistent Workbench UX preferences (console level filter + quick-start banner state)."""

    var log_filter: LogFilter
    var pad0: StaticTuple[UInt8, 3]
    var welcome_dismissed: UInt8
    var welcome_forced: UInt8
    var pad1: UInt16

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(LogFilter.all, StaticTuple[UInt8, 3](fill=0), 0, 0, 0)
