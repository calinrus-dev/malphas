"""Reads that once went through an untracked pointer to a stack local must return what was written at -O3.

Mojo 1.3 marks such a call `tail call`, so LLVM may assume that the callee leaves the local alone. -O0 hides it.
"""
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import assert_equal, assert_true

from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD
from ecs.world import ecs_spawn_archetype, ecs_world_destroy, ecs_world_init
from ecs.world_rotation import _parent_of
from ui.ui import UIPrimitive, UiRect, ui_begin_frame
from workbench.color_dialog import _hex, _number
from workbench.mesh_edits import _cmd_duplicate_entity
from workbench.rotation import turns_alone
from workbench.state import EditorWorldState, ui_label_bytes

comptime PRIM_BYTES = 64 * 64


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(align), size)
    _ = external_call["memset", Int](p, Int32(0), size)
    return p


def _free(p: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](p)


def test_parent_and_children(mut state: EditorWorldState) raises:
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY | COMP_RENDER
    var root = ecs_spawn_archetype(state.ecs, _alloc, _free, mask, 0, INVALID_ENTITY, 1, 2, 3)
    var child = ecs_spawn_archetype(state.ecs, _alloc, _free, mask, 0, root, 4, 5, 6)
    assert_equal(_parent_of(state.ecs, _cmd_duplicate_entity(state, child, _alloc, _free)), root)
    assert_equal(_parent_of(state.ecs, _cmd_duplicate_entity(state, root, _alloc, _free)), INVALID_ENTITY)
    assert_true(not turns_alone(state.ecs, root))
    assert_true(turns_alone(state.ecs, child))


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
    assert_equal(drawn, 12)
    assert_equal(state.ui_ctx.prim_count, 24)
    var bytes = drawn * 64
    assert_equal(external_call["memcmp", Int32](mem, mem.unsafe_bitcast[UInt8]().unsafe_offset(bytes), bytes), 0)
    _free(mem, PRIM_BYTES)


def main() raises:
    var state = EditorWorldState()
    assert_equal(ecs_world_init(state.ecs, _alloc, 1024, _free), 0)
    test_parent_and_children(state)
    test_dialog_text(state)
    ecs_world_destroy(state.ecs, _free)
    print("PASS O3 OUT-PARAMETERS")
