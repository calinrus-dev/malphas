"""Align siblings or distribute their origins in selection order."""

from abi.host import AllocPagesFn, FreePagesFn
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import COMP_TRANSFORM
from ecs.world import ecs_get_telemetry, ecs_propagate_waves, ecs_set_local_pos
from workbench.hierarchy_move import tree_parent
from workbench.state import EDITOR_MODE_EDIT, LOG_ERR, EditorWorldState, editor_set_status
from workbench.tree_selection import selection_count
from workbench.undo import undo_push

comptime CMD_ALIGN: UInt16 = 45
comptime CMD_DISTRIBUTE: UInt16 = 46


@fieldwise_init
struct Arrangement(TrivialRegisterPassable):
    var valid: Bool
    var count: Int
    var low: Float32
    var high: Float32
    var target: Float32

    def spacing(self) -> Float32:
        return (self.high - self.low) / Float32(max(1, self.count - 1))


def arrangement(state: EditorWorldState, axis: Int) -> Arrangement:
    var primary = state.selected_entity_id
    var count = selection_count(state.tree_selection, state.ecs, primary)
    var result = Arrangement(False, count, 0, 0, 0)
    if count < 2 or axis < 0 or axis > 2 or state.mode != EDITOR_MODE_EDIT:
        return result
    var parent = tree_parent(state.ecs, primary)
    var ids = state.tree_selection.ids()
    for i in range(count):
        var eid = ids[unsafe_offset=i]
        var t = ecs_get_telemetry(state.ecs, eid)
        if t.alive == 0 or eid == state.ecs.root_entity_id or tree_parent(state.ecs, eid) != parent:
            return result
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
        if (state.ecs.archetypes()[unsafe_offset=Int(rec.archetype_idx)].comp_mask & COMP_TRANSFORM) == 0:
            return result
        var value = t.local_x if axis == 0 else (t.local_y if axis == 1 else t.local_z)
        if not (value > -1e20 and value < 1e20):
            return result
        if eid == primary:
            result.target = value
        result.low = value if i == 0 else min(value, result.low)
        result.high = value if i == 0 else max(value, result.high)
    result.valid = True
    return result


def arrange_selection(
    mut state: EditorWorldState, action: UInt16, axis: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var plan = arrangement(state, axis)
    var space = action == CMD_DISTRIBUTE
    if not plan.valid or plan.low == plan.high or (space and plan.count < 3) or state.undo.cursor < 0:
        return False
    var bytes = (UInt64(plan.count * 4) + 4095) & ~UInt64(4095)
    var mem = alloc_fn(bytes, 64)
    if not mem:
        editor_set_status(state, "Not enough memory to arrange selection", LOG_ERR)
        return False
    var old = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(mem.value()))
    var ids = state.tree_selection.ids()
    var serial = state.undo.serial
    var failed = state.undo.failed
    var applied = False
    for attempt in range(2):
        var changed = False
        for i in range(plan.count):
            var eid = ids[unsafe_offset=i]
            var t = ecs_get_telemetry(state.ecs, eid)
            var current = t.local_x if axis == 0 else (t.local_y if axis == 1 else t.local_z)
            var value = plan.target
            if attempt == 0:
                old[unsafe_offset=i] = current
                if space:
                    value = plan.high if i == plan.count - 1 else plan.low + Float32(i) * plan.spacing()
            else:
                value = old[unsafe_offset=i]
            if value != current:
                changed = True
                ecs_set_local_pos(state.ecs, eid, value if axis == 0 else t.local_x,
                                  value if axis == 1 else t.local_y, value if axis == 2 else t.local_z)
        if not changed:
            break
        state.ecs.waves_dirty = 1
        _ = ecs_propagate_waves(state.ecs, True)
        if attempt == 0:
            if undo_push(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn, 0, action):
                applied = True
                break
            state.undo.serial = serial
            state.undo.failed = failed
            editor_set_status(state, "History full. Selection restored", LOG_ERR)
    free_fn(mem.value(), bytes)
    if applied:
        state.layout_dirty = 1
        editor_set_status(state, "Spaced in selection order" if space else "Aligned to primary")
    return applied
