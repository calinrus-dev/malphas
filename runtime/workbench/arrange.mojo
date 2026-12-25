"""Align siblings or distribute their origins in selection order."""

from abi.host import AllocPagesFn, FreePagesFn
from ecs.archetype import entity_index
from ecs.slab import COMP_TRANSFORM
from ecs.world import ecs_get_telemetry, ecs_propagate_waves, ecs_set_local_pos
from ecs.world_layout import EntityTelemetry
from math.vec import Vec3f
from scene.scene_state import scene_root
from workbench.hierarchy_move import tree_parent
from workbench.state import EDITOR_MODE_EDIT, LOG_ERR, EditorWorldState, editor_set_status
from workbench.tree_selection import selection_count
from workbench.undo import undo_push

comptime CMD_ALIGN: UInt16 = 45
comptime CMD_DISTRIBUTE: UInt16 = 46


enum ArrangeAction(TrivialRegisterPassable, Equatable):
    """Decoded `CMD_ALIGN` or `CMD_DISTRIBUTE`."""

    case align
    case distribute


enum Axis(TrivialRegisterPassable, Equatable):
    """Decoded axis argument of an arrange command."""

    case x
    case y
    case z

    @staticmethod
    def from_int(raw: Int) -> Optional[Self]:
        match raw:
            case 0: return Axis.x
            case 1: return Axis.y
            case 2: return Axis.z
            case _: return None

    def local(self, t: EntityTelemetry) -> Float32:
        match self:
            case Axis.x: return t.local_x
            case Axis.y: return t.local_y
            case Axis.z: return t.local_z


@fieldwise_init
struct Arrangement(TrivialRegisterPassable):
    var valid: Bool
    var count: Int
    var low: Float32
    var high: Float32
    var target: Float32

    def spacing(self) -> Float32:
        return (self.high - self.low) / Float32(max(1, self.count - 1))

    def goal(self, action: ArrangeAction, i: Int) -> Float32:
        match action:
            case ArrangeAction.align: return self.target
            case ArrangeAction.distribute:
                return self.high if i == self.count - 1 else self.low + Float32(i) * self.spacing()


def arrangement(state: EditorWorldState, axis: Int) -> Arrangement:
    var primary = state.selected_entity_id
    var count = selection_count(state.tree_selection, state.ecs, primary)
    var result = Arrangement(False, count, 0, 0, 0)
    var along = Axis.from_int(axis)
    if count < 2 or not along or state.mode != EDITOR_MODE_EDIT:
        return result
    var parent = tree_parent(state.ecs, primary)
    var ids = state.tree_selection.ids()
    for i in range(count):
        var eid = ids[unsafe_offset=i]
        var t = ecs_get_telemetry(state.ecs, eid)
        if t.alive == 0 or eid == scene_root(state.ecs) or tree_parent(state.ecs, eid) != parent:
            return result
        var rec = state.ecs.entities()[unsafe_offset=Int(entity_index(eid))]
        if (state.ecs.archetypes()[unsafe_offset=Int(rec.archetype_idx)].comp_mask & COMP_TRANSFORM) == 0:
            return result
        var value = along.value().local(t)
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
    var kind = ArrangeAction.distribute if action == CMD_DISTRIBUTE else ArrangeAction.align
    if not plan.valid or plan.low == plan.high or (kind == ArrangeAction.distribute and plan.count < 3) or state.undo.cursor < 0:
        return False
    var bytes = (UInt64(plan.count * 4) + 4095) & ~UInt64(4095)
    var mem = alloc_fn(bytes, 64)
    if not mem:
        editor_set_status(state, "Not enough memory to arrange selection", LOG_ERR)
        return False
    var old = Span(unsafe_ptr=mem.value().unsafe_bitcast[Float32](), length=plan.count)
    var along = Axis.from_int(axis).value()
    var ids = state.tree_selection.ids()
    var applied = False
    for attempt in range(2):
        var changed = False
        for i in range(plan.count):
            var eid = ids[unsafe_offset=i]
            var t = ecs_get_telemetry(state.ecs, eid)
            var current = along.local(t)
            if attempt == 0:
                old[i] = current
            var value = plan.goal(kind, i) if attempt == 0 else old[i]
            if value != current:
                changed = True
                var at = Vec3f(t.local_x, t.local_y, t.local_z)
                match along:
                    case Axis.x: at.x = value
                    case Axis.y: at.y = value
                    case Axis.z: at.z = value
                ecs_set_local_pos(state.ecs, eid, at.x, at.y, at.z)
        if not changed:
            break
        state.ecs.waves_dirty = 1
        _ = ecs_propagate_waves(state.ecs, True)
        if attempt == 0:
            if undo_push(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn, 0, action):
                applied = True
                break
            editor_set_status(state, "History full. Selection restored", LOG_ERR)
    free_fn(mem.value(), bytes)
    if applied:
        state.layout_dirty = 1
        match kind:
            case ArrangeAction.align: editor_set_status(state, "Aligned to primary")
            case ArrangeAction.distribute: editor_set_status(state, "Spaced in selection order")
    return applied
