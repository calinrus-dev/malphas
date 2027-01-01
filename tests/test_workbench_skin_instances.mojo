"""A project with its own scene pack: Workbench opens it, edits each of two objects that share a skin, and shows the pose
of each in the first frame of Play and of another scene."""

from std.benchmark import keep
from std.memory import OpaquePointer
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    EVENT_KEY, EVENT_POINTER_BTN, EVENT_POINTER_MOV, EVENT_TEXT_CHAR, KEY_BACKSPACE, FRAME_FLAG_PROJECT, FrameState,
    GpuTelemetry, MESH_POOL_BUILTIN, MOUSE_LEFT, MOUSE_RELEASE_BIT,
)
from anim_runtime.skin_instances import skin_runtime_owner, skin_runtime_pose, skin_runtime_posed
from anim_runtime.skin_runtime import (
    SKIN_RUNTIME_MAX_INSTANCES, _graph_at, skin_runtime_fsm_trigger, skin_runtime_get_slot, skin_runtime_release,
    skin_runtime_state,
)
from animation import ANIM_TRIGGER_NONE
from animation.cues import CueKind
from ecs import Entity
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.planar_typed import ecs_get_typed, ecs_set_typed
from renderer.planner import DirtyXformPacket
from scene.scene_animation import AnimCues, MorphWeights, cue_tag
from scene.scene_components import ANIM_COMP_FLAG_FSM, ANIM_COMP_TRIGGER_NONE, SceneAnimator, rhi_lookup_scene_comp_ids
from scene_fixtures import disk_io, disk_remove_dir, disk_temp_dir, disk_write, run
from sim_runtime import ProjectIo, sim_change_scene
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from test_skin_runtime import (
    OFF_CLIP_COUNT, OFF_PACK_W, OFF_TAKES, OFF_TARGETS, STATE_BYTES, _f32p, _make_frame, _make_mock_state, _test_free, _u32p,
    _write_morph_clip,
)
from test_workbench_inspector import _click, _label_at, _send, _tool
from workbench.app import editor_world_destroy, editor_world_init
from workbench.ai_bridge import ai_execute_tool_json
from workbench.commands import (
    CMD_ANIM_CUE, CMD_LOAD_SCENE, CMD_PLAY_STOP, CMD_PLAY_TOGGLE, CMD_REDO, CMD_REMOVE_COMPONENT, CMD_SAVE_SCENE, CMD_UNDO,
    EditorCommand, editor_dispatch_command,
)
from workbench.state_fmt import text_span
from workbench.state import EditorWorldState

comptime RING_PACKETS = 256
comptime FIRST_INSTANCE = 16


def draw(mut s: EditorWorldState, mut f: FrameState):
    f.frame_index += 1
    _send(s, f, EVENT_POINTER_MOV, 0)


def animator(s: EditorWorldState, eid: UInt64) raises -> SceneAnimator:
    var a = SceneAnimator.default(0)
    assert_true(ecs_get_typed[SceneAnimator](s.ecs.raw(), eid, rhi_lookup_scene_comp_ids(s.ecs).animator_cid, a))
    return a


def clips(s: EditorWorldState) -> Tuple[UInt32, UInt32]:
    """The clip of the driver of the slot, and that of the instance."""
    return (skin_runtime_get_slot(s.skin, 0).active_clip, skin_runtime_get_slot(s.skin, FIRST_INSTANCE).active_clip)


def mesh_of(f: FrameState, eid: UInt64) -> UInt32:
    """The mesh in the last packet of an entity in this frame, or 0."""
    var ring = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(f.upload_ring_ptr))
    var mesh = UInt32(0)
    for i in range(Int(f.dirty_packet_count)):
        if ring[unsafe_offset=i].entity_id == entity_index(eid): mesh = ring[unsafe_offset=i].mesh_asset_id
    return mesh


def check_open(mut s: EditorWorldState, mut f: FrameState, dir: String, other: String) raises:
    """Only the project that started the host has its pack in the renderer."""
    assert_equal(s.document.project.length, Int32(len(dir.as_bytes())))
    assert_true(_tool(s, f, String('{"tool":"open_project","path":"') + dir + '"}'))
    assert_true(not _tool(s, f, String('{"tool":"open_project","path":"') + other + '"}'))
    var gpu = Pointer[GpuTelemetry, MutUntrackedOrigin](unsafe_from_address=Int(f.gpu_telemetry_ptr))
    gpu[].reserved0 = MESH_POOL_BUILTIN
    draw(s, f)
    assert_true(_tool(s, f, String('{"tool":"open_project","path":"') + other + '"}'))
    gpu[].reserved0 = 0
    draw(s, f)
    assert_true(_tool(s, f, String('{"tool":"open_project","path":"') + dir + '"}'))


def check_edits(mut s: EditorWorldState, mut f: FrameState, instance: UInt64, driver: UInt64) raises:
    var id = String(entity_index(instance))
    assert_equal((skin_runtime_owner(s.ecs, s.skin, 0), skin_runtime_posed(s.skin)[0]), (driver, instance))
    assert_true(_tool(s, f, String('{"tool":"set_animation","entity_id":') + id + ',"slot":0,"action":1,"value":1}'))
    draw(s, f)
    assert_equal((animator(s, driver).clip_index, animator(s, instance).clip_index), (UInt32(0), UInt32(1)))
    assert_equal(clips(s), (UInt32(0), UInt32(1)))
    assert_true(run(s, f, CMD_UNDO))
    draw(s, f)
    assert_equal(clips(s), (UInt32(0), UInt32(0)))
    # The group of the scene has no pose, and a request without an object still edits the driver.
    assert_true(not _tool(s, f, '{"tool":"set_animation","entity_id":1,"slot":0,"action":1,"value":1}'))
    assert_true(_tool(s, f, '{"tool":"set_animation","slot":0,"action":1,"value":1}'))
    assert_equal(animator(s, driver).clip_index, UInt32(1))
    assert_true(run(s, f, CMD_UNDO))

    # The card of the Inspector edits the selected object.
    assert_true(_tool(s, f, String('{"tool":"set_selection","entity_id":') + id + "}"))
    draw(s, f)
    draw(s, f)
    var button = _label_at(s, f, "C1", Float32(f.fb_width) - s.right_w)
    assert_true(button)
    _click(s, f, button.value()[0], button.value()[1])
    assert_equal((animator(s, driver).clip_index, animator(s, instance).clip_index), (UInt32(0), UInt32(1)))


def tree_row(mut s: EditorWorldState, mut f: FrameState, eid: UInt64) raises -> Float32:
    for y in range(150, 400, 14):
        _click(s, f, 95, Float32(y))
        if s.selected_entity_id == eid: return Float32(y)
    raise Error("Missing tree row")


def card_values(s: EditorWorldState, pose: Int) -> Tuple[Float32, Float32]:
    """Speed and first weight."""
    var slot = skin_runtime_get_slot(s.skin, pose)
    return (slot.speed, slot.morph[0])


def check_card_text(mut s: EditorWorldState, mut f: FrameState, instance: UInt64, driver: UInt64) raises:
    """A click on another tree row accepts typed text for the object it was typed on, and drops untouched text."""
    var row = tree_row(s, f, instance)
    var other_row = tree_row(s, f, driver)
    var other = card_values(s, 0)
    for field in range(2):
        var before = card_values(s, FIRST_INSTANCE)
        var typed = (Float32(2), before[1]) if field == 0 else (before[0], Float32(2))
        var cursor = s.undo.cursor
        for typing in [True, False]:
            _click(s, f, 95, row)
            draw(s, f)
            var left = Float32(f.fb_width) - s.right_w
            var title = _label_at(s, f, "Animation & Morphs", left)
            assert_true(title)
            var at = _label_at(s, f, "x" if field == 0 else "M0", left, title.value()[1])
            assert_true(at)
            _click(s, f, at.value()[0], at.value()[1])
            assert_true(s.ui_ctx.input.text_edit.active)
            if typing:
                for _ in range(6): _send(s, f, EVENT_KEY, KEY_BACKSPACE)
                _send(s, f, EVENT_TEXT_CHAR, 50)
            _click(s, f, 95, other_row)
            draw(s, f)
            assert_equal(s.selected_entity_id, driver)
            assert_true(not s.ui_ctx.input.text_edit.active)
            assert_equal((card_values(s, FIRST_INSTANCE), card_values(s, 0)), (typed, other))
            assert_equal(s.undo.cursor, cursor + 1)
        assert_true(run(s, f, CMD_UNDO))
        draw(s, f)
        assert_equal(card_values(s, FIRST_INSTANCE), before)


def check_no_pose(mut s: EditorWorldState, mut f: FrameState, instance: UInt64, driver: UInt64) raises:
    """An object that names a missing slot has no pose, and its card does not edit the driver of slot 0."""
    _ = tree_row(s, f, instance)
    draw(s, f)
    var left = Float32(f.fb_width) - s.right_w
    var button = _label_at(s, f, "C1", left)
    assert_true(button)
    var cid = rhi_lookup_scene_comp_ids(s.ecs).animator_cid
    var a = animator(s, instance)
    a.skin_slot = 7
    assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, instance, cid, a))
    draw(s, f)
    draw(s, f)
    assert_true(_label_at(s, f, "This object has no pose of its own", left))
    assert_true(not _label_at(s, f, "C1", left))
    _click(s, f, button.value()[0], button.value()[1])
    assert_equal((animator(s, driver).clip_index, clips(s)[0]), (UInt32(0), UInt32(0)))
    a.skin_slot = 0
    assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, instance, cid, a))
    draw(s, f)


def reply(mut s: EditorWorldState, mut f: FrameState, args: String, tool: String = "set_animation") -> String:
    """The answer to a tool with these arguments."""
    var request = String('{"tool":"') + tool + '",' + args + "}"
    var bytes = request.as_bytes()
    var out = Array[UInt8, 256](fill=0)
    _ = ai_execute_tool_json(
        s, f, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr())), len(bytes),
        out.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin](), 255, _test_alloc_pages, _test_free_pages,
    )
    keep(request)
    var n = 0
    while out[n] != 0: n += 1
    return String(StringSpan(unsafe_from_utf8=Span(out)[:n]))


def refused(reason: String, tool: String = "set_animation", error: String = "command_failed") -> String:
    return String('{"ok":false,"tool":"') + tool + '","error":"' + error + '","detail":"Animation: ' + reason + '"}'


def object_arg(eid: UInt64) -> String:
    return String('"entity_id":') + String(entity_index(eid))


def cue_count(s: EditorWorldState, eid: UInt64) -> UInt32:
    var cues = s.ecs.get[AnimCues](Entity.from_raw(eid))
    return cues.value().count if cues else 0


def check_object_edits(mut s: EditorWorldState, mut f: FrameState, instance: UInt64, driver: UInt64) raises:
    """Speed, weight and cue of each object, with undo and redo. The other object keeps its own."""
    var objects: Array[UInt64, 2] = [instance, driver]
    for i in range(2):
        var eid = objects[i]; var other = objects[1 - i]
        var pose = skin_runtime_pose(s.skin, eid); var other_pose = skin_runtime_pose(s.skin, other)
        var before = card_values(s, pose); var kept = card_values(s, other_pose)
        for step in range(3):
            var want = before
            if step == 0:
                want[0] = 2.5
                assert_true(_tool(s, f, String('{"tool":"set_animation",') + object_arg(eid) + ',"action":2,"value":2.5}'))
            elif step == 1:
                want[1] = 0.75
                assert_true(_tool(s, f, String('{"tool":"set_animation",') + object_arg(eid) + ',"action":3,"value":0,"weight":0.75}'))
            else:
                var cue = EditorCommand.make(CMD_ANIM_CUE)
                cue.entity_id = eid; cue.f0 = 0.5; cue.f1 = Float32(CueKind.audio.to_u32())
                assert_true(editor_dispatch_command(s, f, cue, _test_alloc_pages, _test_free_pages).ok)
            for command in [CMD_REDO, CMD_UNDO, CMD_REDO, CMD_UNDO]:  # The first one has nothing to redo.
                _ = run(s, f, command)
                draw(s, f)
                var edited = command == CMD_REDO
                assert_equal(card_values(s, pose), want if edited else before)
                assert_equal(cue_count(s, eid), UInt32(Int(edited and step == 2)))
                assert_equal((card_values(s, other_pose), cue_count(s, other)), (kept, UInt32(0)))


def find_cue(s: EditorWorldState, eid: UInt64, tag: UInt64, kind: CueKind) raises -> Tuple[UInt32, UInt32, Float32]:
    """Clip, `payload_u32` and `payload_f32` of the cue with a tag and a kind."""
    var cues = s.ecs.get[AnimCues](Entity.from_raw(eid)).value().copy()
    for i in range(Int(cues.count)):
        if cues.tag_hash[i] == tag and cues.kind[i] == kind.to_u32():
            return (cues.clip[i], cues.payload_u32[i], cues.payload_f32[i])
    raise Error("no such cue")


def check_cue_authoring(mut s: EditorWorldState, mut f: FrameState, instance: UInt64, driver: UInt64) raises:
    """`+Cue` marks the clip on screen of the selected object, with the name that was typed, and `add_cue` any clip."""
    _ = tree_row(s, f, instance)
    draw(s, f)
    var left = Float32(f.fb_width) - s.right_w
    var cursor = s.undo.cursor
    assert_equal(skin_runtime_get_slot(s.skin, skin_runtime_pose(s.skin, instance)).active_clip, UInt32(1))
    for named in [False, True]:
        if named:
            var field = _label_at(s, f, "Name of a custom cue", left)
            assert_true(field)
            _click(s, f, field.value()[0], field.value()[1])
            for code in [98, 108, 111, 119]: _send(s, f, EVENT_TEXT_CHAR, UInt32(code))  # blow
        var button = _label_at(s, f, "+Cue", left)
        assert_true(button)
        _click(s, f, button.value()[0], button.value()[1])
        draw(s, f)
    assert_equal((cue_count(s, instance), cue_count(s, driver), s.undo.cursor), (UInt32(2), UInt32(0), cursor + 2))
    assert_equal(find_cue(s, instance, cue_tag("cue_default"), CueKind.audio), (UInt32(2), UInt32(0), Float32(0.0)))
    assert_equal(find_cue(s, instance, cue_tag("blow"), CueKind.custom), (UInt32(2), UInt32(0), Float32(0.0)))
    assert_true(_label_at(s, f, "C1 cst t=", left))

    var target = object_arg(instance)
    var step = target + ',"time":0.42,"kind":"custom","name":"step","value":10,"weight":0.5'
    assert_true(_tool(s, f, String('{"tool":"add_cue",') + step + "}"))
    assert_equal(find_cue(s, instance, cue_tag("step"), CueKind.custom), (UInt32(0), UInt32(10), Float32(0.5)))
    assert_true(_tool(s, f, String('{"tool":"add_cue",') + target + ',"clip":0,"time":0.1,"kind":"vfx"}'))
    assert_equal(find_cue(s, instance, cue_tag("cue_default"), CueKind.vfx), (UInt32(1), UInt32(0), Float32(0.0)))
    assert_equal(s.undo.cursor, cursor + 4)
    assert_equal(reply(s, f, step + ',"clip":2', "add_cue"), refused("Unknown clip", "add_cue"))
    assert_equal(
        reply(s, f, '"entity_id":1,"time":0.1,"kind":"audio"', "add_cue"),
        refused("Add Animation to this object first", "add_cue", "invalid_entity"))
    for args in ['"time":0.1,"kind":"custom"', '"time":0.1,"kind":"music"', '"kind":"audio"', '"time":0.1,"kind":"audio","clip":-1']:
        assert_equal(reply(s, f, target + "," + args, "add_cue"), '{"ok":false,"error":"unknown_or_malformed_tool"}')
    assert_equal((cue_count(s, instance), s.undo.cursor), (UInt32(4), cursor + 4))
    for _ in range(4): assert_true(run(s, f, CMD_UNDO))
    draw(s, f)
    assert_equal(cue_count(s, instance), UInt32(0))


def check_refusals(mut s: EditorWorldState, mut f: FrameState, instance: UInt64, driver: UInt64) raises:
    """The reply and the status line give the reason, and nothing changes."""
    var before = (clips(s), s.undo.cursor)
    var no_pose = refused("This object has no pose of its own")
    var conflict = refused("entity_id and slot name different skins")
    assert_equal(reply(s, f, '"entity_id":1,"action":1,"value":1'), no_pose)
    assert_equal(StringSpan(unsafe_from_utf8=text_span(s.status_buf, Int(s.status_len))), "Animation: This object has no pose of its own")
    for eid in [instance, driver]:
        assert_equal(reply(s, f, object_arg(eid) + ',"slot":1,"action":1,"value":1'), conflict)
        assert_equal(
            reply(s, f, object_arg(eid) + ',"action":1,"value":9'), refused("Clip rejected (unknown clip, or FSM in control)"))
    assert_equal(reply(s, f, '"slot":5,"action":1,"value":1'), refused("No such slot"))
    assert_equal(reply(s, f, '"slot":0,"action":3,"value":9'), refused("Unknown morph target"))
    for args in ['6,"bone"', '6,"x"', '6,"y"', '6,"z"', '5,"bone"']:  # 10000e35 is infinite as Float32
        assert_equal(
            reply(s, f, String('"slot":0,"value":1,"weight":0.5,"action":') + args + ":10000e35"),
            '{"ok":false,"tool":"set_animation","error":"non_finite_value"}')
    assert_equal((clips(s), s.undo.cursor), before)

    assert_true(_tool(s, f, '{"tool":"spawn_primitive","kind":"first"}'))
    var dead = s.selected_entity_id
    assert_true(_tool(s, f, '{"tool":"delete_entity"}'))
    for id in [object_arg(dead), String('"entity_id":4000')]:
        assert_equal(reply(s, f, id + ',"slot":0,"action":1,"value":1'), '{"ok":false,"error":"invalid_entity"}')
    draw(s, f)
    assert_equal(clips(s), before[0])


def check_full_pool(mut s: EditorWorldState, mut f: FrameState, instance: UInt64, driver: UInt64) raises:
    """The object that finds no free instance has no pose until another one gives its own back."""
    var last = instance
    for _ in range(SKIN_RUNTIME_MAX_INSTANCES):
        assert_true(_tool(s, f, String('{"tool":"duplicate_entity",') + object_arg(instance) + "}"))
        last = s.selected_entity_id
        draw(s, f)
    var posed = skin_runtime_posed(s.skin)
    for i in range(SKIN_RUNTIME_MAX_INSTANCES): assert_true(posed[i] != INVALID_ENTITY and posed[i] != last)
    assert_equal(skin_runtime_owner(s.ecs, s.skin, 0), driver)
    var edit = object_arg(last) + ',"slot":0,"action":1,"value":1'
    assert_equal(reply(s, f, edit), refused("This object has no pose of its own"))
    assert_true(_tool(s, f, String('{"tool":"delete_entity",') + object_arg(instance) + "}"))
    assert_true(_tool(s, f, String('{"tool":"set_animation",') + edit + "}"))
    draw(s, f)
    assert_equal(skin_runtime_get_slot(s.skin, skin_runtime_pose(s.skin, last)).active_clip, UInt32(1))


def check_paused_trigger(mut s: EditorWorldState, mut f: FrameState, instance: UInt64, driver: UInt64) raises:
    """A trigger that an agent fires before the first tick of Play or of another scene acts in that tick, in place of a
    saved one. The other object still starts anew."""
    f.dt_seconds = 1.0 / 60.0
    for run_index in range(4):
        assert_true(run(s, f, CMD_PLAY_TOGGLE))
        if run_index >= 2:
            draw(s, f)
            assert_true(sim_change_scene(s.ecs, "main"))
            draw(s, f)
        assert_true(run(s, f, CMD_PLAY_TOGGLE))
        assert_equal(s.clock.ticks, UInt64(0))
        var a = animator(s, driver)
        a.flags = ANIM_COMP_FLAG_FSM
        if run_index % 2 == 1: a.fsm_trigger = 0  # As saved with the scene
        var cid = rhi_lookup_scene_comp_ids(s.ecs).animator_cid
        assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, driver, cid, a))
        var target = object_arg(driver) if run_index % 2 == 0 else String('"slot":0')
        assert_true(_tool(s, f, String('{"tool":"set_animation",') + target + ',"action":4,"value":1}'))
        var b = animator(s, instance)
        assert_equal(b.clip_index, UInt32(1))
        b.clip_index = 0; b.blend_duration = 0.5
        assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, instance, cid, b))
        draw(s, f)
        assert_true(_tool(s, f, '{"tool":"play_step"}'))
        draw(s, f)
        assert_equal(s.clock.ticks, UInt64(1))
        assert_equal(_graph_at(s.skin, 0)[].fsm.current_state, 1, String("run ", run_index))
        assert_equal(animator(s, driver).fsm_trigger, ANIM_COMP_TRIGGER_NONE)
        assert_equal(skin_runtime_state(s.skin, FIRST_INSTANCE)[11], Float32(0.0), String("run ", run_index))
        assert_true(run(s, f, CMD_PLAY_STOP))
        draw(s, f)

    # An object with its FSM off refuses a trigger, and its component does not keep it.
    assert_true(run(s, f, CMD_PLAY_TOGGLE))
    assert_true(run(s, f, CMD_PLAY_TOGGLE))
    var cid = rhi_lookup_scene_comp_ids(s.ecs).animator_cid
    for flags in [UInt32(0), ANIM_COMP_FLAG_FSM]:
        var a = animator(s, instance)
        a.flags = flags
        assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, instance, cid, a))
        var args = object_arg(instance) + ',"action":4,"value":1'
        if flags == 0:
            assert_equal(reply(s, f, args), refused("FSM is disabled"))
        else:
            assert_true(_tool(s, f, String('{"tool":"set_animation",') + args + "}"))
        assert_equal(animator(s, instance).fsm_trigger, UInt32(1) if flags != 0 else ANIM_COMP_TRIGGER_NONE)

    # Without an object only the slot can hold the trigger.
    for eid in [instance, driver]: assert_true(s.ecs.remove[SceneAnimator](Entity.from_raw(eid)))
    assert_true(_tool(s, f, '{"tool":"set_animation","slot":0,"action":4,"value":1}'))
    assert_true(_tool(s, f, '{"tool":"play_step"}'))
    draw(s, f)
    assert_equal((s.clock.ticks, _graph_at(s.skin, 0)[].fsm.current_state), (UInt64(1), 1))
    assert_true(run(s, f, CMD_PLAY_STOP))
    draw(s, f)

    # After tick 0, which rewinds the poses, a trigger queued with the FSM off does not fire once it is on.
    assert_true(run(s, f, CMD_PLAY_TOGGLE))
    assert_true(run(s, f, CMD_PLAY_TOGGLE))
    for tick in range(3):
        var a = animator(s, instance)
        a.clip_index = 0  # The FSM starts in the state of this clip
        a.flags = ANIM_COMP_FLAG_FSM if tick == 2 else UInt32(0)
        assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, instance, cid, a))
        if tick == 1: skin_runtime_fsm_trigger(s.skin, FIRST_INSTANCE, 1)  # As a gameplay cue does
        assert_true(_tool(s, f, '{"tool":"play_step"}'))
        draw(s, f)
        assert_equal((s.clock.ticks, skin_runtime_pose(s.skin, instance)), (UInt64(tick + 1), FIRST_INSTANCE))
    var graph = _graph_at(s.skin, FIRST_INSTANCE)
    assert_equal((graph[].fsm_enabled, graph[].fsm.current_state), (UInt32(1), 0))
    assert_equal(graph[].fsm.pending_trigger, ANIM_TRIGGER_NONE)
    assert_true(run(s, f, CMD_PLAY_STOP))
    draw(s, f)


def check_first_frames(mut s: EditorWorldState, mut f: FrameState, instance: UInt64) raises:
    f.dt_seconds = 0.004  # Less than a tick
    assert_true(run(s, f, CMD_PLAY_TOGGLE))
    for scene in range(2):
        draw(s, f)
        assert_equal(s.clock.ticks, UInt64(1 - scene))
        assert_equal(clips(s), (UInt32(0), UInt32(1)))
        assert_equal((skin_runtime_posed(s.skin)[0], mesh_of(f, instance)), (instance, s.skin.first_mesh))
        if scene == 0:
            assert_true(sim_change_scene(s.ecs, "main"))
            f.dt_seconds = 1.0 / 60.0
    # A system that picks the clip in the first tick starts it at once, as in a scene that no frame has shown.
    var a = animator(s, instance)
    a.clip_index = 0
    a.blend_duration = 0.5
    var cid = rhi_lookup_scene_comp_ids(s.ecs).animator_cid
    assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, instance, cid, a))
    draw(s, f)
    assert_equal((s.clock.ticks, clips(s)[1]), (UInt64(1), UInt32(0)))
    assert_equal(skin_runtime_state(s.skin, FIRST_INSTANCE)[11], Float32(0.0))
    assert_true(run(s, f, CMD_PLAY_STOP))


def check_live_weights(mut s: EditorWorldState, mut f: FrameState, driver: UInt64, mock: Int, tbl: Int) raises:
    """The first edit of a face that a clip moves keeps the weights on screen. Without the component the clip moves it again,
    also after Undo and Redo, and in the saved scene."""
    _write_morph_clip(mock, 3)
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tbl + 32)[] += 1
    for _ in range(6): draw(s, f)
    var pose = skin_runtime_pose(s.skin, driver)
    var live = skin_runtime_get_slot(s.skin, pose).morph
    assert_true(live[0] > 0.0 and live[0] < 0.25)
    assert_equal(live[4], Float32(0.25))
    assert_true(_tool(s, f, String('{"tool":"set_animation",') + object_arg(driver) + ',"action":3,"value":7,"weight":-1}'))
    draw(s, f)
    var edited = skin_runtime_get_slot(s.skin, pose).morph
    for t in range(8): assert_equal(edited[t], live[t] if t < 7 else Float32(-1.0))

    var object = Entity.from_raw(driver)
    var remove = EditorCommand.make(CMD_REMOVE_COMPONENT)
    remove.entity_id = driver
    remove.arg0 = UInt32(rhi_lookup_scene_comp_ids(s.ecs).morphs_cid)
    assert_true(editor_dispatch_command(s, f, remove, _test_alloc_pages, _test_free_pages).ok)
    for step in range(4):
        if step == 1: assert_true(run(s, f, CMD_UNDO))
        if step == 2: assert_true(run(s, f, CMD_REDO))
        if step == 3:
            assert_true(run(s, f, CMD_SAVE_SCENE))
            assert_true(run(s, f, CMD_LOAD_SCENE))
        draw(s, f)
        assert_equal(s.ecs.has[MorphWeights](object), step == 1, String("step ", step))
        assert_true(s.ecs.has[SceneAnimator](object))
        var last = skin_runtime_get_slot(s.skin, skin_runtime_pose(s.skin, driver)).morph[7]
        assert_equal(last, Float32(-1.0) if step == 1 else Float32(0.25), String("step ", step))


def check_paused_drag(mut s: EditorWorldState, mut f: FrameState, driver: UInt64) raises:
    """A weight that is dragged in the Inspector shows before the button is up, also in paused Play."""
    assert_true(_tool(s, f, String('{"tool":"set_selection",') + object_arg(driver) + "}"))
    for _ in range(2): assert_true(run(s, f, CMD_PLAY_TOGGLE))
    assert_true(_tool(s, f, String('{"tool":"set_animation",') + object_arg(driver) + ',"action":3,"value":0,"weight":0.5}'))
    draw(s, f)
    draw(s, f)
    var left = Float32(f.fb_width) - s.right_w
    var title = _label_at(s, f, "Morph weights", left)
    assert_true(title)
    var label = _label_at(s, f, "W0", left, title.value()[1])
    assert_true(label)
    var x = left + s.right_w * 0.6
    var y = label.value()[1]
    _send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT, x, y)
    _send(s, f, EVENT_POINTER_MOV, 0, x + 20, y)
    var dragged = s.ecs.get[MorphWeights](Entity.from_raw(driver)).value().w0
    assert_true(dragged > 0.5)
    assert_equal(skin_runtime_get_slot(s.skin, skin_runtime_pose(s.skin, driver)).morph[0], dragged)
    _send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x + 20, y)
    assert_equal(s.clock.ticks, UInt64(0))
    assert_true(run(s, f, CMD_PLAY_STOP))
    draw(s, f)


def check_card_limits(mut s: EditorWorldState, mut f: FrameState, driver: UInt64, mock: Int, tbl: Int) raises:
    """The card shows all 8 weights and all 16 clips of a skin. The first edit of a weight keeps the others of the pack."""
    _u32p(mock, OFF_TARGETS)[] = 8; _u32p(mock, OFF_CLIP_COUNT)[] = 16
    for t in range(8): _f32p(mock, OFF_PACK_W)[unsafe_offset=t] = Float32(t) / 8.0
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tbl + 32)[] += 1
    assert_true(_tool(s, f, String('{"tool":"set_selection",') + object_arg(driver) + "}"))
    draw(s, f)
    draw(s, f)
    var left = Float32(f.fb_width) - s.right_w
    for label in ["C15", "M0", "M7"]: assert_true(_label_at(s, f, label, left), String(label))
    var button = _label_at(s, f, "C6", left).value()
    _click(s, f, button[0], button[1])
    assert_equal(animator(s, driver).clip_index, UInt32(6))
    draw(s, f)
    # An edit keeps the weights on screen, which are those of the pack once the 0.25 s of the transition are over.
    assert_true(skin_runtime_get_slot(s.skin, skin_runtime_pose(s.skin, driver)).morph[0] > 0.0)
    for _ in range(16): draw(s, f)
    assert_true(_tool(s, f, String('{"tool":"set_animation",') + object_arg(driver) + ',"action":3,"value":7,"weight":-1}'))
    draw(s, f)
    var weights = skin_runtime_get_slot(s.skin, skin_runtime_pose(s.skin, driver)).morph
    for t in range(8): assert_equal(weights[t], Float32(t) / 8.0 if t < 7 else Float32(-1.0))


def main() raises:
    var track = _trk_begin()
    var dir = disk_temp_dir(); var other = disk_temp_dir(); var root = dir + "\0"
    var manifest = List[UInt8]()
    manifest.extend(StaticString("schema=1\nscenes=main\nassets=a\nsystems=s\nwidth=1280\nheight=720\npak=bars\n").as_bytes())
    var mock = _make_mock_state(); var tbl = 0; var addr = 0
    _ = _make_frame(mock, tbl, addr)
    _u32p(mock, OFF_TAKES)[] = 1
    var io = ProjectIo(disk_io(), UInt64(Int(root.as_bytes().unsafe_ptr())), 0, 0, 0, StaticTuple[UInt8, 80](fill=0))
    io.base.render_table_ptr = UInt64(tbl)
    var gpu = GpuTelemetry.empty()
    gpu.mesh_count = 3
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    f.gpu_telemetry_ptr = UInt64(Int(Pointer(to=gpu)))
    f.fb_width = 1440; f.fb_height = 2400
    f.dt_seconds = 1.0 / 60.0
    var cells = _test_alloc_pages(16384 * 64, 64).value()
    f.ui_primitives_ptr = UInt64(Int(cells))
    var ring = _test_alloc_pages(RING_PACKETS * 80, 64).value()
    f.upload_ring_ptr = UInt64(Int(ring))
    f.upload_ring_capacity = RING_PACKETS

    # Two objects with the skin of the slot. The last one drives it.
    var ids = List[UInt64]()
    for folder in [other, dir]:
        disk_write(folder + "/malphas.project", manifest)
        var author = EditorWorldState()
        assert_equal(editor_world_init(author, _test_alloc_pages, _test_free_pages), Int32(0))
        assert_true(_tool(author, f, '{"tool":"new_scene"}'))
        ids.clear()
        for _ in range(2):
            assert_true(_tool(author, f, '{"tool":"spawn_primitive","kind":"first"}'))
            assert_true(_tool(author, f, '{"tool":"add_animation"}'))
            ids.append(author.selected_entity_id)
        var bytes = folder.as_bytes()
        for i in range(len(bytes)): author.document.project.root[i] = bytes[i]
        author.document.project.length = Int32(len(bytes))
        assert_true(_tool(author, f, '{"tool":"save_scene","name":"main"}'))
        editor_world_destroy(author, _test_free_pages)

    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    f.frame_flags = FRAME_FLAG_PROJECT
    f.frame_index = 0
    _send(s, f, EVENT_POINTER_MOV, 0)
    check_open(s, f, dir, other)
    draw(s, f)
    check_edits(s, f, ids[0], ids[1])
    check_card_text(s, f, ids[0], ids[1])
    check_no_pose(s, f, ids[0], ids[1])
    check_object_edits(s, f, ids[0], ids[1])
    check_cue_authoring(s, f, ids[0], ids[1])
    check_refusals(s, f, ids[0], ids[1])
    assert_true(run(s, f, CMD_SAVE_SCENE))
    check_first_frames(s, f, ids[0])
    check_paused_trigger(s, f, ids[0], ids[1])
    check_live_weights(s, f, ids[1], mock, tbl)
    check_paused_drag(s, f, ids[1])
    check_full_pool(s, f, ids[0], ids[1])
    check_card_limits(s, f, ids[1], mock, tbl)

    skin_runtime_release(s.skin, f, _test_free_pages)
    editor_world_destroy(s, _test_free_pages)
    for folder in [dir, other]: disk_remove_dir(folder, ["main.mscene", "malphas.project"])
    _test_free_pages(cells, 16384 * 64)
    _test_free_pages(ring, RING_PACKETS * 80)
    keep(root); keep(io); keep(gpu)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=addr), 48)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
    print("PASS WORKBENCH SKIN INSTANCES")
