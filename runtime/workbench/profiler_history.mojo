"""Bounded samples from editor redraws. GPU and UI counters arrive independently."""

from std.utils import StaticTuple

comptime PROFILER_SAMPLES: Int = 90


struct ProfilerHistory(Copyable, Movable):
    var gpu_ms: StaticTuple[Float32, PROFILER_SAMPLES]
    var ui_counts: StaticTuple[UInt32, PROFILER_SAMPLES]
    var cursor: Int
    var count: Int
    var last_frame: UInt64
    var gpu_peak: Float32
    var ui_peak: UInt32
    var tab: Int

    def __init__(out self):
        self.gpu_ms = StaticTuple[Float32, PROFILER_SAMPLES](fill=-1)
        self.ui_counts = StaticTuple[UInt32, PROFILER_SAMPLES](fill=0)
        self.cursor = 0
        self.count = 0
        self.last_frame = 0
        self.gpu_peak = -1
        self.ui_peak = 0
        self.tab = 0

    def record(mut self, frame: UInt64, gpu_us: Float32, valid: Bool, ui_count: UInt32):
        if self.count > 0 and frame == self.last_frame:
            return
        self.last_frame = frame
        var ms = gpu_us / Float32(1000) if valid and gpu_us >= 0 and gpu_us < 1e20 else Float32(-1)
        var lost_peak = (
            (self.gpu_ms[self.cursor] == self.gpu_peak and ms < self.gpu_peak)
            or (self.ui_counts[self.cursor] == self.ui_peak and ui_count < self.ui_peak)
        )
        self.gpu_ms[self.cursor] = ms
        self.ui_counts[self.cursor] = ui_count
        self.cursor = (self.cursor + 1) % PROFILER_SAMPLES
        self.count = min(self.count + 1, PROFILER_SAMPLES)
        self.gpu_peak = max(ms, self.gpu_peak)
        self.ui_peak = max(ui_count, self.ui_peak)
        if lost_peak and self.count == PROFILER_SAMPLES:
            self.gpu_peak = ms
            self.ui_peak = ui_count
            for i in range(PROFILER_SAMPLES):
                self.gpu_peak = max(self.gpu_peak, self.gpu_ms[i])
                self.ui_peak = max(self.ui_peak, self.ui_counts[i])

    @always_inline
    def slot(self, index: Int) -> Int:
        return (self.cursor + PROFILER_SAMPLES - self.count + index) % PROFILER_SAMPLES
