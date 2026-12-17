"""Run an explicitly selected project's module on the disposable Play world."""

from std.sys import size_of
from std.utils import StaticTuple
from abi.host import FRAME_FLAG_PROJECT, AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from ecs.world import EcsWorld
from input import InputActionMap, RawInputEvent
from workbench.commands import CMD_OPEN_PROJECT, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command
from workbench.state import EditorWorldState, LOG_ERR, LOG_TEXT_CAP, LogLine, append_log_line, editor_set_status


comptime SystemsTick = def(UInt64, UInt64, UInt32, UInt64) thin abi("C") -> Int32


@fieldwise_init
struct ProjectIo(TrivialRegisterPassable):
    var base: HostIoTable
    var root: UInt64
    var tick: UInt64
    var generation: UInt32
    var status: Int32
    var message: StaticTuple[UInt8, 80]


def sync_project(mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    comptime assert size_of[ProjectIo]() == 136
    if (frame.frame_flags & FRAME_FLAG_PROJECT) == 0 or frame.io_table_ptr == 0:
        return
    var service = Pointer[ProjectIo, ImmutAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]
    if frame.frame_index == 0:
        var root = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(service.root))
        var cmd = EditorCommand.make(CMD_OPEN_PROJECT, CMD_SRC_HUMAN)
        while cmd.arg0 <= 240 and root[unsafe_offset=Int(cmd.arg0)] != 0:
            state.project_request[Int(cmd.arg0)] = root[unsafe_offset=Int(cmd.arg0)]
            cmd.arg0 += 1
        if not editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn).ok:
            return
    if state.systems_generation == service.generation:
        return
    state.systems_generation = service.generation
    state.layout_dirty = 1
    if service.status == 0:
        editor_set_status(state, "Project systems loaded")
    else:
        if service.status == -1:
            editor_set_status(state, "Project compilation failed", LOG_ERR)
            var n = 0
            while n < LOG_TEXT_CAP and service.message[n] != 0: n += 1
            if n > 0:
                var line = LogLine.empty()
                line.text = service.message
                line.length = UInt8(n)
                append_log_line(state, LOG_ERR, line)
        else:
            editor_set_status(state, "Could not load project systems", LOG_ERR)
        if service.tick != 0:
            editor_set_status(state, "Keeping previous project systems", LOG_ERR)


def current_project_io(state: EditorWorldState, frame: FrameState) -> Optional[ProjectIo]:
    """The module belongs only to the project selected when launching Workbench."""
    if (frame.frame_flags & FRAME_FLAG_PROJECT) == 0 or frame.io_table_ptr == 0:
        return None
    var service = Pointer[ProjectIo, ImmutAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]
    var n = Int(state.document.project.length)
    if service.root == 0 or n == 0:
        return None
    var root = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(service.root))
    for i in range(n):
        if state.document.project.root[i] != root[unsafe_offset=i]: return None
    if root[unsafe_offset=n] != 0: return None
    return service


def tick_project(mut state: EditorWorldState, frame: FrameState):
    var matched = current_project_io(state, frame)
    if not matched or matched.value().tick == 0: return
    var service = matched.value()
    var dt = frame.dt_seconds
    state.play_keys.begin_frame(dt, frame.key_modifiers)
    if state.ui_ctx.input.keyboard_consumed or state.vp_drag_mode != 0:
        state.play_keys.keys_down = StaticTuple[UInt64, 4](fill=0)
    elif frame.input_count > 0 and frame.input_events_ptr != 0:
        var raw = Pointer[RawInputEvent, ImmutAnyOrigin](unsafe_from_address=Int(frame.input_events_ptr))
        state.play_keys.ingest_events(raw, min(Int(frame.input_count), 64))
    state.play_keys.evaluate(dt)
    var tick = Pointer(to=service.tick).unsafe_bitcast[SystemsTick]()[]
    var layout = UInt64(size_of[EcsWorld]()) << 32 | UInt64(size_of[InputActionMap]())
    if tick(UInt64(Int(Pointer(to=state.ecs))), UInt64(Int(Pointer(to=state.play_keys))),
            Pointer(to=dt).unsafe_bitcast[UInt32]()[], layout) != 0:
        editor_set_status(state, "Incompatible project module", LOG_ERR)
