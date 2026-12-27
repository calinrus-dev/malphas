"""Values that a callee writes to a stack local through an untracked pointer must survive -O3.

Mojo 1.3 emits `tail call` for an untracked pointer to a local, so LLVM may fold the later read. -O0 hides it.
"""
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import assert_equal, assert_true

from abi.host import AiBridgeTable, AiStatus, FrameState, GlbImport, HostIoTable, HostRenderTable
from ecs import World
from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD
from ecs.world import EcsWorld, ecs_query_relation_targets, ecs_spawn_archetype, ecs_world_init
from malphas_ecs_handle import has_children, parent_of
from sim_runtime.project_runtime import _sim_parent
from ui.ui import UIPrimitive, UiRect, ui_begin_frame
from workbench.color_dialog import _hex, _number
from workbench.mesh_edits import _cmd_duplicate_entity
from workbench.rotation import turns_alone
from workbench.state import EditorWorldState, ui_label_bytes
from workbench.state_fmt import LabelText
from workbench.tool_args import json_text

comptime PRIM_BYTES = 64 * 64


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(align), size)
    _ = external_call["memset", Int](p, Int32(0), size)
    return p


def _free(p: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](p)


def _stored_parent(world: EcsWorld, eid: UInt64) -> UInt64:
    """Queries into heap memory. This second caller also keeps LLVM from inlining the query and hiding the fault."""
    var out = _alloc(64, 64).value().unsafe_bitcast[UInt64]()
    var parent = out[] if ecs_query_relation_targets(world, eid, world.childof_rel_id, out, 1) > 0 else INVALID_ENTITY
    _free(out.unsafe_bitcast[NoneType](), 64)
    return parent


def test_relations(mut state: EditorWorldState) raises:
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY | COMP_RENDER
    var root = ecs_spawn_archetype(state.ecs.raw_mut(), _alloc, _free, mask, 0, INVALID_ENTITY, 1, 2, 3)
    var child = ecs_spawn_archetype(state.ecs.raw_mut(), _alloc, _free, mask, 0, root, 4, 5, 6)

    assert_equal(_sim_parent(state.ecs, child), root, "_sim_parent of a child")
    assert_equal(_sim_parent(state.ecs, root), INVALID_ENTITY, "_sim_parent of a root")
    assert_equal(parent_of(state.ecs.raw(), child), root, "parent_of a child")
    assert_equal(parent_of(state.ecs.raw(), root), 0, "parent_of a root")
    assert_true(has_children(state.ecs.raw(), root) and not has_children(state.ecs.raw(), child), "has_children")
    assert_true(turns_alone(state.ecs, child) and not turns_alone(state.ecs, root), "turns_alone")
    var copy = _cmd_duplicate_entity(state, child, _alloc, _free)
    assert_equal(_stored_parent(state.ecs.raw(), copy), root, "parent of a duplicated child")
    copy = _cmd_duplicate_entity(state, root, _alloc, _free)
    assert_equal(_stored_parent(state.ecs.raw(), copy), INVALID_ENTITY, "parent of a duplicated root")


def test_dialog_text(mut state: EditorWorldState) raises:
    var mem = _alloc(PRIM_BYTES, 64).value()
    var rect = UiRect(0, 0, 200, 20)
    ui_begin_frame(state.ui_ctx, 320, 100, 1, mem.unsafe_bitcast[UIPrimitive](), 64, None, 0, 0)
    _hex(state.ui_ctx, rect, 0x12AB9FFF, 0xFFFFFFFF)
    _number(state.ui_ctx, rect, 27.25, 2)
    var drawn = state.ui_ctx.prim_count
    var th = state.ui_ctx.theme
    var hex = StaticString("#12AB9F").as_bytes()
    var number = StaticString("27.25").as_bytes()
    ui_label_bytes(state.ui_ctx, rect, hex.unsafe_ptr().as_unsafe_any_origin(), 7, 0xFFFFFFFF, th.font_md, False, True)
    ui_label_bytes(state.ui_ctx, rect, number.unsafe_ptr().as_unsafe_any_origin(), 5, th.text_primary, th.font_md, True)
    assert_true(drawn > 0)
    assert_equal(state.ui_ctx.prim_count, 2 * drawn)
    var bytes = drawn * 64
    assert_equal(external_call["memcmp", Int32](mem, mem.unsafe_bitcast[UInt8]().unsafe_offset(bytes), bytes), 0)
    _free(mem, PRIM_BYTES)


def _host_read(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64, size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    """The only file is `a`, which holds `text`."""
    size[] = 4 if path[] == 97 else 0
    if size[] == 0:
        return -1
    if cap < 4:
        return -2
    _ = external_call["memcpy", Int](dst, StaticString("text").unsafe_ptr(), UInt64(4))
    return 0


def _host_write(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32) abi("C") -> Int32:
    return Int32(path[] == 0 and size == 0 and flags == 1)


def _host_reply(
    ctx: OpaquePointer[MutUntrackedOrigin], status: OpaquePointer[MutUntrackedOrigin], text: Pointer[UInt8, MutUntrackedOrigin], cap: UInt32,
) abi("C") -> Int32:
    status.unsafe_bitcast[AiStatus]()[].response_seq = cap
    text[] = 104
    return 1


def _host_tool(
    ctx: OpaquePointer[MutUntrackedOrigin], id: Pointer[UInt32, MutUntrackedOrigin], json: Pointer[UInt8, MutUntrackedOrigin], cap: UInt32,
) abi("C") -> Int32:
    id[] = cap + 1
    json[] = 123
    return 1


def _host_drop(ctx: OpaquePointer[MutUntrackedOrigin], path: Pointer[UInt8, MutUntrackedOrigin], cap: UInt32) abi("C") -> Int32:
    path[] = 47
    return Int32(cap)


def _host_import(
    ctx: OpaquePointer[MutUntrackedOrigin], path: Optional[Pointer[UInt8, ImmAnyOrigin]], mesh: UInt32,
    into: OpaquePointer[MutUntrackedOrigin],
) abi("C") -> Int32:
    into.unsafe_bitcast[GlbImport]()[].instance_count = UInt32(path.value()[]) if path else mesh
    return 0


def test_host_accessors() raises:
    var frame = _alloc(192, 64).value().unsafe_bitcast[FrameState]()
    assert_true(not frame[].io_table() and not frame[].ai_bridge() and not frame[].gpu_telemetry())
    assert_equal(len(frame[].input_events()), 0)

    var io = _alloc(64, 64).value().unsafe_bitcast[HostIoTable]()
    io[].read_file_fn = _host_read
    io[].write_file_fn = _host_write
    frame[].io_table_ptr = UInt64(Int(io))
    var files = frame[].io_table().value()
    var text = LabelText[8]()
    var size = UInt64(0)
    assert_equal(files.read_file(StaticString("a\0").unsafe_ptr(), Span(text.bytes), size), 0)
    text.length = Int(size)
    assert_true(text == "text", "read_file")
    assert_equal(files.file_size(StaticString("a\0").unsafe_ptr()), 4)
    assert_equal(files.file_size(StaticString("b\0").unsafe_ptr()), 0)
    assert_true(files.can_create_only())

    var bridge = _alloc(64, 64).value().unsafe_bitcast[AiBridgeTable]()
    bridge[].poll_state = _host_reply
    bridge[].poll_tool_req = _host_tool
    bridge[].take_drop = _host_drop
    frame[].ai_bridge_ptr = UInt64(Int(bridge))
    var agent = frame[].ai_bridge().value()
    var status = AiStatus.empty()
    var reply = LabelText[8]()
    assert_equal(agent.poll_reply(Span(reply.bytes), status), 1)
    assert_true(status.response_seq == 8 and reply.bytes[0] == 104, "poll_reply")
    var id = UInt32(0)
    var call = LabelText[8]()
    assert_true(agent.next_tool_request(Span(call.bytes), id))
    assert_true(id == 9 and call.bytes[0] == 123, "next_tool_request")
    var drop = LabelText[8]()
    assert_true(agent.next_drop(Span(drop.bytes)) == 8 and drop.bytes[0] == 47, "next_drop")

    var render = _alloc(64, 64).value().unsafe_bitcast[HostRenderTable]()
    render[].import_glb = _host_import
    io[].render_table_ptr = UInt64(Int(render))
    var pools = frame[].render_table().value()
    assert_equal(pools.load_glb(StaticString("a\0").unsafe_ptr())[1].instance_count, 97, "load_glb")
    assert_equal(pools.glb_of(5).value().instance_count, 5, "glb_of")
    _free(render.unsafe_bitcast[NoneType](), 64)
    _free(bridge.unsafe_bitcast[NoneType](), 64)
    _free(io.unsafe_bitcast[NoneType](), 64)
    _free(frame.unsafe_bitcast[NoneType](), 192)


def test_inline_text() raises:
    var request = StaticString('{"role":"spin","bad":3}')
    assert_true(json_text[8](request.unsafe_ptr(), request.byte_length(), "role") == "spin", "json_text")
    assert_equal(json_text[8](request.unsafe_ptr(), request.byte_length(), "bad").length, 0)
    var label = LabelText[12]()
    label.text("W"); label.u64(12); label.i32(-3); label.f32(1.5, 1)
    assert_true(label == "W12-31.5", "numbers")
    label.text(" is cut")
    assert_true(label == "W12-31.5 is ", "capacity")


def main() raises:
    var state = EditorWorldState()
    var raw = EcsWorld.empty()
    assert_equal(ecs_world_init(raw, _alloc, 1024, _free), 0)
    state.ecs = World.from_raw(raw^)
    test_relations(state)
    test_dialog_text(state)
    test_host_accessors()
    test_inline_text()
    state.ecs.destroy_in_place()
    print("PASS O3 OUT-PARAMETERS")
