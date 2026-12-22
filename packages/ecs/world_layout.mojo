from ecs.archetype import (
    CMDS_PER_WORKER,
    CMD_PAYLOAD_BYTES_PER_WORKER,
    MAX_WORKERS,
)
from ecs.registry import (
    EVENT_CHANNEL_CAP,
    MAX_EVENT_CHANNELS,
)

comptime ECS_WORLD_SCHEMA_HASH: UInt64 = 0x6563735F70757201
comptime SNAPSHOT_MAGIC: UInt64 = 0x4D414C50534E4150  # "MALPSNAP"

# Layout offsets inside POOL_ARCHETYPES_BYTES (819,200 B = 800 KiB, all 64B aligned)
comptime OFF_ARCHETYPES: Int = 0                                   # 1024 * 512 = 524,288 B
comptime OFF_ARCH_HASH: Int = 524288                               # 2048 * 2   =   4,096 B
comptime OFF_WORLD_HOOKS: Int = 528384                             #   16 * 32  =     512 B (1024 B slice)
comptime OFF_OBSERVERS: Int = 529408                               #   32 * 32  =   1,024 B
comptime OFF_COMP_REGISTRY: Int = 530432                           #  256 * 64  =  16,384 B
comptime OFF_SPARSE_POOLS: Int = 546816                            #   32 * 64  =   2,048 B
comptime OFF_RESOURCES: Int = 548864                               #   64 * 32  =   2,048 B
comptime OFF_RESOURCE_ARENA: Int = 550912                          # 16,384 B
comptime OFF_EVENT_CHANNELS: Int = 567296                          #   16 * 32  =     512 B
comptime OFF_ARENA_BLOCKS: Int = 567808                            # 2048 * 8   =  16,384 B
comptime OFF_QUERY_SCRATCH: Int = 584192                           # 64 * 1024 * 2 = 131,072 B
comptime OFF_FIELD_DESCS: Int = 715264                             # 1024 * 48  =  49,152 B
comptime OFF_SCHEDULE_SYSTEMS: Int = 764416                        #   32 * 112 =   3,584 B
comptime OFF_SCHEDULE_ORDER: Int = 768000                          #   32 * 2   =      64 B
comptime OFF_SCHEDULE_STARTS: Int = 768064                         #   33 * 2   =      66 B
comptime OFF_SCHEDULE_CTX: Int = 768192                            # 64 B
comptime OFF_WORKER_CMD_COUNTS: Int = 768256                       #   64 * 64  =   4,096 B (64B padded)
comptime OFF_DEPTH_LEVEL_PTRS: Int = 772352                        #   32 * 8   =     256 B
comptime OFF_DEPTH_LEVEL_CAPS: Int = 772608                        #   32 * 4   =     128 B
comptime OFF_DEPTH_COUNTS: Int = 772736                            #   32 * 4   =     128 B
comptime OFF_DEPTH_CLEAN: Int = 772864                             #   32 * 1   =      32 B
comptime OFF_COMP_PLANAR_LAYOUTS: Int = 772928                     #  256 * 64  =  16,384 B
comptime OFF_COMP_NAMES: Int = 789312                              #  256 * 32  =   8,192 B
comptime POOL_ARCHETYPES_BYTES: UInt64 = 819200                    # 800 KiB (797,504 B used)

comptime POOL_CMDS_BYTES: UInt64 = UInt64(MAX_WORKERS * CMDS_PER_WORKER * 48)
comptime POOL_CMD_PAYLOAD_BYTES: UInt64 = UInt64(MAX_WORKERS * CMD_PAYLOAD_BYTES_PER_WORKER)
comptime POOL_EVENTS_BYTES: UInt64 = UInt64(MAX_EVENT_CHANNELS * 2 * EVENT_CHANNEL_CAP * 32)
comptime MAX_SLAB_SCRATCH: Int = 4096
comptime SLAB_ARENA_BLOCK_BYTES: UInt64 = 65536
comptime MAX_ARENA_BLOCKS: Int = 2048


@always_inline
def fnv1a_64(bytes_ptr: Pointer[UInt8, ImmAnyOrigin], length: Int) -> UInt64:
    var h: UInt64 = 14695981039346656037
    for i in range(length):
        h ^= UInt64(bytes_ptr[unsafe_offset=i])
        h *= 1099511628211
    return h


@fieldwise_init
struct EntityTelemetry(TrivialRegisterPassable):
    var alive: UInt32
    var archetype_idx: UInt32
    var slab_bytes: UInt32
    var depth_level: UInt32
    var prefab_id: UInt32
    var has_velocity: UInt32
    var local_x: Float32
    var local_y: Float32
    var local_z: Float32
    var world_x: Float32
    var world_y: Float32
    var world_z: Float32
