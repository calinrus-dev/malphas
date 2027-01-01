"""Standalone Malphas Planar ECS Library (`malphas_ecs`, depends only on `math`).

Quick-start (safe Mojo 1.3 owned `World` + cached `Query` API, zero `unsafe`):
    from ecs import World, Entity, Mut, Read, Changed, Without, PagePtr

    var world = World.create(my_alloc, my_free)
    var e = world.spawn(Pos(0.0, 0.0, 0.0), Vel(1.0, 0.0, 0.0))
    var q = world.query[Mut[Pos], Read[Vel]]()
    for slab in q.slabs(world):
        slab.fma_all[Pos, Vel](dt)
"""

from .access import (
    ACCESS_CHANGED,
    ACCESS_MUT,
    ACCESS_OPT_READ,
    ACCESS_READ,
    ACCESS_WITH,
    ACCESS_WITHOUT,
    AccessMarker,
    Changed,
    CoreData,
    CoreDisabled,
    CoreHierarchy,
    CorePrefab,
    CoreRender,
    CoreTransform,
    CoreVelocity,
    CoreWorld,
    Mut,
    Opt,
    Read,
    With,
    Without,
    access_is_disjoint,
    assert_disjoint_access,
    ecs_make_query_typed,
)
from .api import (
    EventReader,
    Query,
    Spawner,
    StorageOrigin,
    World,
)
from .handle import (
    ChildOf,
    Commands,
    ComponentId,
    EcsError,
    EcsSparseTag,
    Entity,
    EventIter,
    EventWriter,
    OnDeletePolicy,
    RelationId,
    Res,
    ResMut,
    Sparse,
    TriggerKind,
    WorldRef,
)
from .views import (
    MutPlanar,
    MutRow,
    MutSlab,
    MutTile,
    ReadPlanar,
    ReadRow,
    ReadSlab,
    ReadTile,
)
from .saved_state import SavedState, StateReader, StateWriter
from .planar_views import add_col_4x, copy_col_4x, fma_col_4x, scale_col_4x
from .archetype import (
    ENTITY_GEN_MASK,
    INVALID_ENTITY,
    CompMask256,
    entity_generation,
    entity_index,
)
from .slab import (
    COMP_DATA,
    COMP_DISABLED,
    COMP_HIERARCHY,
    COMP_PREFAB,
    COMP_RENDER,
    COMP_TRANSFORM,
    COMP_VELOCITY,
    COMP_WORLD,
)
from .planar_meta import (
    Cold,
    PersistedComponent,
    PlanarSchema,
    PlanarView,
    RenamedComponent,
    SessionState,
    SoATileView,
)
from .planar_typed import (
    ecs_get_cold,
    ecs_get_inherited,
    ecs_get_typed,
    ecs_register_cold,
    ecs_register_typed,
    ecs_set_cold,
    ecs_set_typed,
)
from .types import (
    AllocPagesFn,
    DispatchJobsFn,
    FreePagesFn,
    PagePtr,
    PlanarSchemaInfo,
)
from .world_basis import KeepScale, LocalRotation, WorldBasis, ecs_basis_component
from .world_rotation import (
    EntityFrame, ecs_add_basis, ecs_frame, ecs_get_rotation, ecs_has_component, ecs_parent_frame, ecs_place_entity,
    ecs_set_rotation, ecs_turn_children,
)
from .world import (
    ECS_WORLD_SCHEMA_HASH,
    SNAP_FLAG_EXACT_HANDLES,
    SNAP_FLAG_HAS_GENERATIONS,
    EcsColdTag,
    EcsStatus,
    EcsWorld,
    StorageClass,
    UiAngleTag,
    UiColorTag,
    UiReadOnlyTag,
    ecs_add_relation,
    ecs_advance_epoch,
    ecs_any_dirty_channel,
    ecs_arch_blob_view,
    ecs_arch_cold_view,
    ecs_arch_planar_view,
    ecs_clear_dirty_channel,
    ecs_cmd_flush,
    ecs_cmd_push,
    ecs_despawn,
    ecs_despawn_recursive,
    ecs_events_swap_frame,
    ecs_for_each_planar,
    ecs_for_each_planar_ctx,
    ecs_get_pos_checked,
    ecs_get_resource,
    ecs_get_sparse_component,
    ecs_get_telemetry,
    ecs_has_relation,
    ecs_is_alive,
    ecs_propagate_waves,
    ecs_query_relation_sources,
    ecs_query_relation_targets,
    ecs_read_events,
    ecs_register_component,
    ecs_register_event_channel,
    ecs_register_relation,
    ecs_register_resource,
    ecs_register_world_hook,
    ecs_reparent,
    ecs_send_event,
    ecs_set_local_pos,
    ecs_set_resource,
    ecs_set_sparse_component,
    ecs_spawn_archetype,
    ecs_spawn_batch_dynamic_256,
    ecs_spawn_dynamic_archetype_256,
    ecs_transition_component,
    ecs_world_destroy,
    ecs_world_init,
    ecs_world_reset,
    ecs_world_snapshot_load,
    ecs_world_snapshot_save,
    has_struct_annotation,
    planar_col_named,
    planar_field_index,
    planar_load_tile_named,
    planar_read_row,
    planar_span_named,
    planar_store_tile_named,
    planar_write_row,
    verify_ecs_layouts,
)
