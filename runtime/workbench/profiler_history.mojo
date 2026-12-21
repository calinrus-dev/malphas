"""Bounded samples and subsystem memory snapshots from editor redraws."""

from std.utils import StaticTuple

comptime PROFILER_SAMPLES: Int = 90
comptime _BYTES_PER_KIB: Float32 = Float32(1024.0)
comptime _BYTES_PER_MIB: Float32 = Float32(1048576.0)


@fieldwise_init
struct SubsystemMemoryStats(TrivialRegisterPassable):
    """Zero-allocation per-frame snapshot of live GPU VRAM and CPU subsystem memory budgets."""

    # VRAM (TLSF allocator via GpuTelemetry; safe zero fallback when headless/null)
    var vram_telemetry_valid: Bool
    var vram_used_bytes: UInt64
    var vram_reserved_bytes: UInt64
    var vram_active_blocks: UInt32
    var vram_active_allocs: UInt32

    # ECS Slabs & Archetypes
    var ecs_entity_count: UInt32
    var ecs_archetype_count: UInt32
    var ecs_active_slabs: UInt32
    var ecs_slab_bytes: UInt64
    var ecs_core_bytes: UInt64
    var ecs_arena_bytes: UInt64
    var ecs_total_bytes: UInt64

    # Undo ring, checkpoints & PIE snapshots
    var undo_slot_count: UInt32
    var undo_used_bytes: UInt64
    var undo_reserved_bytes: UInt64
    var checkpoint_bytes: UInt64
    var pie_snapshot_bytes: UInt64

    # Physics, Audio, Skin & UI Arenas
    var physics_bytes: UInt64
    var physics_bodies: UInt32
    var audio_bytes: UInt64
    var skin_bytes: UInt64
    var ui_atlas_bytes: UInt64
    var ui_tree_bytes: UInt64

    # Aggregate CPU engine arena footprint
    var total_cpu_bytes: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(
            False, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0,
            0,
        )

    @always_inline
    def vram_used_mib(self) -> Float32:
        return Float32(self.vram_used_bytes) / _BYTES_PER_MIB

    @always_inline
    def vram_reserved_mib(self) -> Float32:
        return Float32(self.vram_reserved_bytes) / _BYTES_PER_MIB

    @always_inline
    def ecs_slab_kib(self) -> Float32:
        return Float32(self.ecs_slab_bytes) / _BYTES_PER_KIB

    @always_inline
    def ecs_total_mib(self) -> Float32:
        return Float32(self.ecs_total_bytes) / _BYTES_PER_MIB

    @always_inline
    def snapshot_total_bytes(self) -> UInt64:
        return self.undo_reserved_bytes + self.checkpoint_bytes + self.pie_snapshot_bytes

    @always_inline
    def physics_audio_bytes(self) -> UInt64:
        return self.physics_bytes + self.audio_bytes

    @always_inline
    def total_cpu_mib(self) -> Float32:
        return Float32(self.total_cpu_bytes) / _BYTES_PER_MIB


@fieldwise_init
struct GpuSwarmStats(TrivialRegisterPassable):
    """Zero-allocation snapshot of live GPU Swarm instance budget and utilization."""

    var active_instances: UInt32
    var budget_instances: UInt32
    var step_us: Float32
    var active: Bool

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, Float32(0.0), False)

    @always_inline
    def utilization_pct(self) -> Float32:
        if self.active_instances == 0 or self.budget_instances == 0:
            return Float32(0.0)
        var pct = Float32(self.active_instances) * Float32(100.0) / Float32(self.budget_instances)
        return min(max(pct, Float32(0.0)), Float32(100.0))


struct ProfilerHistory(Copyable, Movable):
    var gpu_ms: StaticTuple[Float32, PROFILER_SAMPLES]
    var ui_counts: StaticTuple[UInt32, PROFILER_SAMPLES]
    var cursor: Int
    var count: Int
    var last_frame: UInt64
    var gpu_peak: Float32
    var ui_peak: UInt32
    var tab: Int
    var vram_peak_bytes: UInt64
    var cpu_peak_bytes: UInt64
    var last_memory: SubsystemMemoryStats
    var swarm_peak_instances: UInt32
    var last_swarm: GpuSwarmStats

    def __init__(out self):
        self.gpu_ms = StaticTuple[Float32, PROFILER_SAMPLES](fill=-1)
        self.ui_counts = StaticTuple[UInt32, PROFILER_SAMPLES](fill=0)
        self.cursor = 0
        self.count = 0
        self.last_frame = 0
        self.gpu_peak = -1
        self.ui_peak = 0
        self.tab = 0
        self.vram_peak_bytes = 0
        self.cpu_peak_bytes = 0
        self.last_memory = SubsystemMemoryStats.empty()
        self.swarm_peak_instances = 0
        self.last_swarm = GpuSwarmStats.empty()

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
    def record_memory(mut self, stats: SubsystemMemoryStats):
        self.last_memory = stats
        if stats.vram_used_bytes > self.vram_peak_bytes:
            self.vram_peak_bytes = stats.vram_used_bytes
        if stats.total_cpu_bytes > self.cpu_peak_bytes:
            self.cpu_peak_bytes = stats.total_cpu_bytes

    @always_inline
    def record_swarm(mut self, stats: GpuSwarmStats):
        self.last_swarm = stats
        if stats.active_instances > self.swarm_peak_instances:
            self.swarm_peak_instances = stats.active_instances

    @always_inline
    def slot(self, index: Int) -> Int:
        return (self.cursor + PROFILER_SAMPLES - self.count + index) % PROFILER_SAMPLES
