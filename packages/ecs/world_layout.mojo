from ecs.archetype import (
    CMDS_PER_WORKER,
    CMD_PAYLOAD_BYTES_PER_WORKER,
    MAX_WORKERS,
)
from ecs.registry import (
    EVENT_CHANNEL_CAP,
    MAX_EVENT_CHANNELS,
)

comptime ECS_WORLD_SCHEMA_HASH: UInt64 = 0xAA18C7E213A5E216
comptime HIERARCHY_SCHEMA_HASH: UInt64 = 0x1B751937A7B3D889
comptime SNAPSHOT_MAGIC: UInt64 = 0x4D414C50534E4150  # "MALPSNAP"

# Layout offsets inside POOL_ARCHETYPES_BYTES (790,528 B = 772 KiB, all 64B aligned)
comptime OFF_ARCHETYPES: Int = 0                                   # 1024 * 512 = 524,288 B
comptime OFF_ARCH_HASH: Int = 524288                               # 2048 * 2   =   4,096 B
comptime OFF_WORLD_HOOKS: Int = 528384                             #   16 * 32  =     512 B (1024 B slice)
comptime OFF_OBSERVERS: Int = 529408                               #   32 * 32  =   1,024 B
comptime OFF_COMP_REGISTRY: Int = 530432                           #  256 * 64  =  16,384 B
comptime OFF_SPARSE_POOLS: Int = 546816                            #   32 * 64  =   2,048 B
comptime OFF_RESOURCES: Int = 548864                               #   64 * 48  =   3,072 B
comptime OFF_EVENT_CHANNELS: Int = 551936                          #   16 * 32  =     512 B
comptime OFF_ARENA_BLOCKS: Int = 552448                            # 2048 * 8   =  16,384 B
comptime OFF_QUERY_SCRATCH: Int = 568832                           # 131,072 B without a user. Removing it would move every later offset
comptime OFF_FIELD_DESCS: Int = 699904                             # 1024 * 48  =  49,152 B
comptime OFF_WORKER_CMD_COUNTS: Int = 752896                       #   64 * 64  =   4,096 B (64B padded)
comptime OFF_DEPTH_LEVEL_PTRS: Int = 756992                        #   32 * 8   =     256 B
comptime OFF_DEPTH_LEVEL_CAPS: Int = 757248                        #   32 * 4   =     128 B
comptime OFF_DEPTH_COUNTS: Int = 757376                            #   32 * 4   =     128 B
comptime OFF_DEPTH_CLEAN: Int = 757504                             #   32 * 1   =      32 B
comptime OFF_COMP_PLANAR_LAYOUTS: Int = 757568                     #  256 * 64  =  16,384 B
comptime OFF_COMP_NAMES: Int = 773952                              #  256 * 32  =   8,192 B
comptime OFF_FIELD_DEFAULTS: Int = 782144                          # 1024 * 8   =   8,192 B
comptime POOL_ARCHETYPES_BYTES: UInt64 = 790528                    # 772 KiB (790,336 B used)

comptime POOL_CMDS_BYTES: UInt64 = UInt64(MAX_WORKERS * CMDS_PER_WORKER * 48)
comptime POOL_CMD_PAYLOAD_BYTES: UInt64 = UInt64(MAX_WORKERS * CMD_PAYLOAD_BYTES_PER_WORKER)
comptime POOL_EVENTS_BYTES: UInt64 = UInt64(MAX_EVENT_CHANNELS * 2 * EVENT_CHANNEL_CAP * 32)
comptime MAX_SLAB_SCRATCH: Int = 4096
comptime SLAB_ARENA_BLOCK_BYTES: UInt64 = 65536
comptime MAX_ARENA_BLOCKS: Int = 2048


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
