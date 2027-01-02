"""The CONTROLS screen of samples/fps_integration rebinds keys and gamepad buttons, and reads the settings of v0.8.0. An older save
of the run is refused."""

from std.ffi import external_call
from std.memory import OpaquePointer
from std.sys import size_of
from std.testing import TestSuite, assert_equal, assert_true

from ecs import StateReader, StateWriter, World
from input import (
    INPUT_EVENT_GAMEPAD_BTN, INPUT_EVENT_KEY, INPUT_KEY_SPACE, INPUT_PAD_BTN_A, INPUT_PAD_BTN_GUIDE, INPUT_PAD_BTN_RB,
    INPUT_PAD_BTN_UP, InputActionMap,
)
from scene.scene_runtime import scene_world_init
from sim_runtime import GAMEPLAY_ACTION_JUMP
from systems.controls import ACTION_FIRE, ACTION_RESTART, Bound, Controls
from systems.run import Run


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(64), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _acts(controls: Controls, button: UInt32) -> UInt32:
    """Which of fire, jump and restart a gamepad button starts, as bits 0 to 2."""
    var map = controls.map()
    map.push_event(INPUT_EVENT_GAMEPAD_BTN, button, 1.0, 0.0)
    map.evaluate(0.0)
    return (
        UInt32(map.action_down(ACTION_FIRE)) | UInt32(map.action_down(GAMEPLAY_ACTION_JUMP)) << 1
        | UInt32(map.action_down(ACTION_RESTART)) << 2
    )


def _press(mut world: World, mut bound: Bound, row: Int, kind: UInt32, code: UInt32) raises:
    """Chooses a row and holds one key or button until the screen has answered."""
    bound.wait_for(world, row)
    var keys = InputActionMap.empty()
    bound.listen(world, keys)  # The key that chose the row is up.
    keys.push_event(kind, code, 1.0, 0.0)
    bound.listen(world, keys)


def test_settings_without_a_gamepad_jump_with_a() raises:
    var page = _alloc(64, 64).value()
    var bytes = page.unsafe_bitcast[UInt8]()
    var data = StateWriter(bytes, 64, 0)
    for key in [UInt32(ord("K")), INPUT_KEY_SPACE, UInt32(ord("M"))]: data.write(key)
    var reader = StateReader(bytes, data.size, True)
    var old = Controls(reader)
    assert_true(reader.ok and reader.remaining == 0)
    assert_equal(size_of[Controls](), 12)
    assert_equal((old.codes[0], old.codes[2]), (UInt32(ord("K")), UInt32(ord("M"))))
    assert_equal(_acts(old, INPUT_PAD_BTN_A), UInt32(2))
    _free(page, 64)


def test_a_row_takes_a_button_and_keeps_its_key() raises:
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 256, _free), Int32(0))
    var bound = Bound(Controls(), -1, False)
    _press(world, bound, 0, INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_RB)
    assert_equal(bound.waiting, -1)
    assert_equal(bound.controls.codes[0] & 0xFFFF, UInt32(ord("F")))
    assert_equal((_acts(bound.controls, INPUT_PAD_BTN_RB), _acts(bound.controls, INPUT_PAD_BTN_A)), (UInt32(1), UInt32(2)))

    # The button of another row changes places, and the keys stay.
    _press(world, bound, 0, INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A)
    assert_equal((_acts(bound.controls, INPUT_PAD_BTN_RB), _acts(bound.controls, INPUT_PAD_BTN_A)), (UInt32(2), UInt32(1)))
    _press(world, bound, 2, INPUT_EVENT_KEY, UInt32(ord("F")))
    assert_equal((bound.controls.codes[0] & 0xFFFF, bound.controls.codes[2]), (UInt32(ord("R")), UInt32(ord("F"))))
    assert_equal(_acts(bound.controls, INPUT_PAD_BTN_A), UInt32(1))

    for button in [INPUT_PAD_BTN_GUIDE, INPUT_PAD_BTN_UP]:
        _press(world, bound, 1, INPUT_EVENT_GAMEPAD_BTN, button)
        assert_equal(bound.waiting, 1)
    world.destroy_in_place()


def test_a_save_from_before_the_waves_is_refused() raises:
    """Its `fps.run` has 23 bytes, one fewer than now. The engine drops a state that reads past its end."""
    var page = _alloc(64, 64).value()
    var bytes = page.unsafe_bitcast[UInt8]()
    var data = StateWriter(bytes, 64, 0)
    Run().save(data)
    assert_equal(data.size, 24)
    for size in [24, 23]:
        var reader = StateReader(bytes, size, True)
        _ = Run(reader)
        assert_equal(reader.ok, size == 24)
    _free(page, 64)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
