"""Scene simulation step orchestration and optional Sanctum demo motion."""

from math.vec import TILE_WIDTH, TileF32
from ecs import World
from ecs.archetype import Archetype, RESIDENCY_CPU_HOT
from ecs.query import (
    SYS_GPU_FLUSH_READ,
    SYS_GPU_FLUSH_WRITE,
    SYS_INTEGRATE_READ,
    SYS_INTEGRATE_WRITE,
    SYS_PROPAGATE_READ,
    SYS_PROPAGATE_WRITE,
    can_run_in_parallel,
    sincos_tile,
    system_integrate_velocity_parallel,
)
from ecs.slab import (
    COL_VEL_Y,
    COL_YAW,
    COMP_DISABLED,
    COMP_PREFAB,
    COMP_TRANSFORM,
    COMP_VELOCITY,
    SLAB_FLAG_HAS_SYNCED_ENTS,
    slab_col_f32,
    slab_has_col,
    slab_header,
)
from ecs.types import AllocPagesFn, DispatchJobsFn, FreePagesFn
from ecs.world import MAX_SLAB_SCRATCH, ecs_mark_all_sim_dirty, ecs_propagate_waves
from scene.gpu_slots import scene_attach_gpu_slots, scene_gpu_slot_count
from scene.scene_state import scene_state_bind_hooks, scene_state_get, scene_state_init, scene_state_set


@always_inline
def arch_slab_ptrs(ref arch: Archetype) -> Span[UInt64, origin_of(arch)]:
    """Slab addresses of an archetype. Empty while it chains its slabs instead (`slab_ptrs_ptr == 0`)."""
    if arch.slab_ptrs_ptr == 0:
        return Span[UInt64, origin_of(arch)]()
    var p = Pointer[UInt64, origin_of(arch)](unsafe_from_address=Int(arch.slab_ptrs_ptr))
    return Span(unsafe_ptr=p, length=Int(arch.slab_count))


def scene_world_init(
    mut world: World, alloc_fn: AllocPagesFn, sim_running: UInt32, max_entities: Int, free_fn: FreePagesFn
) -> Int32:
    """Replaces `world` with a new one that owns its pages, with SceneState and the dense GPU slot hooks attached.

    A failure returns a negative code and leaves `world` as it was.
    """
    try:
        var fresh = World.create(alloc_fn, free_fn, max_entities)
        if not scene_state_init(fresh, sim_running):
            return -5
        if not scene_attach_gpu_slots(fresh):
            return -6
        world = fresh^
    except:
        return -1
    return 0


def scene_rebind_world_hooks(mut world: World):
    """Points the scene hooks of a persistent world at this core image. The host unmaps the old one after a reload.

    A reload of project systems clears all hooks first, so one that the engine attached elsewhere would not come back.
    """
    scene_state_bind_hooks(world)
    _ = scene_attach_gpu_slots(world)


def scene_animate_demo_slabs(world: World, sim_time: Float32, dt: Float32):
    """Applies the Sanctum showcase's bob and spin to non-physics dynamic slabs before integration."""
    comptime REQ_MASK = COMP_TRANSFORM | COMP_VELOCITY
    comptime EXCL_MASK = COMP_DISABLED | COMP_PREFAB
    var phase_base = TileF32(0.0, 0.7, 1.4, 2.1, 2.8, 3.5, 4.2, 4.9)
    var yaw_rate = TileF32(0.45, -0.55, 0.65, -0.40, 0.50, -0.60, 0.35, -0.48) * TileF32(dt)
    # Every slab repeats the same bob, so each of the at most 64 tiles needs one sine.
    var bob = Array[TileF32, 64](uninitialized=True)
    var bob_tiles = 0
    var archs = world.raw().archetypes()
    for a in range(world.archetype_count()):
        ref arch = archs[unsafe_offset=a]
        if arch.residency != RESIDENCY_CPU_HOT or (arch.comp_mask & REQ_MASK) != REQ_MASK or (arch.comp_mask & EXCL_MASK) != 0:
            continue
        var use_arr = arch.slab_ptrs_ptr != 0
        var cnt = Int(arch.slab_count)
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < cnt) if use_arr else (cur != 0):
            var s_addr = arch_slab_ptrs(arch)[s_i] if use_arr else cur
            var hdr = slab_header(s_addr)[]
            if hdr.entity_count > 0 and (hdr.slab_flags & SLAB_FLAG_HAS_SYNCED_ENTS) == 0 and slab_has_col(hdr, COL_YAW):
                var vy_p = slab_col_f32(s_addr, COL_VEL_Y)
                var yw_p = slab_col_f32(s_addr, COL_YAW)
                var tiles = (Int(hdr.entity_count) + TILE_WIDTH - 1) >> 3
                for tile in range(bob_tiles, tiles):
                    var sc = sincos_tile(TileF32(sim_time * 2.1 + Float32(tile) * 0.4) + phase_base)
                    bob[tile] = sc[0] * TileF32(0.28)
                bob_tiles = max(bob_tiles, tiles)
                for tile in range(tiles):
                    var o = tile * TILE_WIDTH
                    vy_p.unsafe_store(o, bob[tile])
                    yw_p.unsafe_store(o, yw_p.unsafe_load[width=TILE_WIDTH](o) + yaw_rate)
            if use_arr:
                s_i += 1
            else:
                cur = hdr.next_slab_ptr


def scene_step_simulation(
    mut world: World,
    dt_seconds: Float32,
    frame_index: UInt64,
    dispatch_jobs: Optional[DispatchJobsFn],
    has_dispatch: Bool,
    animate_demo: Bool = False,
) -> UInt32:
    """Advances the epoch, runs demo motion and velocity integration unless `dt_seconds` is 0, and propagates waves."""
    comptime assert not can_run_in_parallel[SYS_INTEGRATE_READ, SYS_INTEGRATE_WRITE, SYS_PROPAGATE_READ, SYS_PROPAGATE_WRITE]()
    comptime assert can_run_in_parallel[SYS_GPU_FLUSH_READ, SYS_GPU_FLUSH_WRITE, SYS_GPU_FLUSH_READ, SYS_GPU_FLUSH_WRITE]()

    _ = world.advance_epoch()
    if frame_index == 0:
        ecs_mark_all_sim_dirty(world.raw_mut())

    var st = scene_state_get(world)
    if st.sim_running != 0 and dt_seconds > 0.0:
        var dt = min(dt_seconds, Float32(0.05))
        st.sim_time += dt
        scene_state_set(world, st)
        if animate_demo:
            scene_animate_demo_slabs(world, st.sim_time, dt)
        ref raw = world.raw_mut()
        raw.last_worker_count = system_integrate_velocity_parallel(
            raw.archetypes(),
            Int(raw.archetype_count),
            raw.job_ctx(),
            raw.slab_scratch(),
            MAX_SLAB_SCRATCH,
            dt,
            raw.change_epoch,
            dispatch_jobs,
            has_dispatch,
            raw.entities_ptr,
        )

    _ = ecs_propagate_waves(world.raw_mut(), False)
    return scene_gpu_slot_count(world)
