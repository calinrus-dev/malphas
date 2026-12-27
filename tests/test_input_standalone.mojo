"""Standalone isolated test suite for malphas_input (zero internal dependencies)."""

from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true, TestSuite
from std.utils import StaticTuple
from input import (
    INPUT_CTX_GAMEPLAY,
    INPUT_CTX_UI,
    INPUT_DEV_MOUSE_DX,
    INPUT_DEV_SCROLL_Y,
    INPUT_EVENT_FOCUS_LOST,
    INPUT_EVENT_GAMEPAD_AXIS,
    INPUT_EVENT_GAMEPAD_BTN,
    INPUT_EVENT_GAMEPAD_CONN,
    INPUT_EVENT_KEY,
    INPUT_EVENT_KEY_UP,
    INPUT_EVENT_POINTER_BTN,
    INPUT_EVENT_POINTER_DELTA,
    INPUT_EVENT_POINTER_MOV,
    INPUT_EVENT_POINTER_SCROLL,
    INPUT_KEY_SPACE,
    INPUT_MOD_CTRL,
    INPUT_MOD_SHIFT,
    INPUT_MOUSE_LEFT,
    INPUT_MOUSE_RELEASE_BIT,
    INPUT_PAD_AXIS_COUNT,
    INPUT_PAD_AXIS_LX,
    INPUT_PAD_AXIS_LY,
    INPUT_PAD_AXIS_RT,
    INPUT_PAD_AXIS_RX,
    INPUT_PAD_BTN_A,
    INPUT_PAD_BTN_COUNT,
    INPUT_PAD_BTN_LEFT,
    INPUT_PAD_BTN_RIGHT,
    INPUT_PAD_BTN_START,
    INPUT_PAD_MAX_DEVICES,
    InputActionMap,
    InputDevice,
    RawInputEvent,
    verify_input_layouts,
)


def test_axis_excludes_only_keys_consumed_by_higher_contexts() raises:
    var inp = InputActionMap.empty()
    var w = UInt32(ord("W"))
    var s = UInt32(ord("S"))
    assert_true(inp.bind_key_action(0, w, INPUT_CTX_UI, 0, INPUT_MOD_SHIFT))
    assert_true(inp.bind_key_action(1, s, INPUT_CTX_UI, 0, 0, False))
    assert_true(inp.bind_key_axis(0, w, s))
    assert_true(inp.bind_key_axis(1, w, s, INPUT_CTX_UI))
    inp.set_context_enabled(INPUT_CTX_UI, True)
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_KEY, w, 0, 0)
    inp.evaluate(0.016)
    assert_true(inp.action_down(0))
    assert_equal(inp.axis(0), Float32(0))
    assert_equal(inp.axis(1), Float32(1))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_KEY, s, 0, 0)
    inp.evaluate(0.016)
    assert_equal(inp.axis(0), Float32(-1))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_KEY_UP, s, 0, 0)
    inp.evaluate(0.016)
    assert_equal(inp.axis(0), Float32(0))
    inp.begin_frame(0.016, INPUT_MOD_SHIFT)
    inp.evaluate(0.016)
    assert_equal(inp.axis(0), Float32(1))
    inp.set_context_enabled(INPUT_CTX_UI, False)
    inp.begin_frame(0.016, 0)
    inp.evaluate(0.016)
    assert_equal(inp.axis(0), Float32(1))


def test_input_actions_chords_and_buffering() raises:
    verify_input_layouts()
    var inp = InputActionMap.empty()
    comptime ACT_JUMP: Int = 0
    comptime ACT_SAVE: Int = 1
    comptime ACT_FIRE: Int = 2

    assert_true(inp.bind_key_action(ACT_JUMP, INPUT_KEY_SPACE))
    assert_true(inp.bind_key_action(ACT_SAVE, UInt32(ord("s")), INPUT_CTX_GAMEPLAY, INPUT_MOD_CTRL, 0))
    assert_true(inp.bind_mouse_action(ACT_FIRE, INPUT_MOUSE_LEFT))
    inp.set_action_buffer_window(ACT_JUMP, 0.15)

    # Frame 1: Space down + Ctrl+S down + LMB down
    inp.begin_frame(0.016, INPUT_MOD_CTRL)
    var evs: List[RawInputEvent] = [
        RawInputEvent(INPUT_EVENT_KEY, 32, 0.0, 0.0),
        RawInputEvent(INPUT_EVENT_KEY, UInt32(ord("S")), 0.0, 0.0),
        RawInputEvent(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT, 10.0, 20.0),
    ]
    inp.ingest_events(evs.unsafe_ptr(), len(evs))
    inp.evaluate(0.016)

    assert_true(inp.action_down(ACT_JUMP))
    assert_true(inp.action_just_pressed(ACT_JUMP))
    assert_true(inp.action_down(ACT_SAVE))
    assert_true(inp.action_down(ACT_FIRE))

    # Frame 2: Release Space & Ctrl, verify input buffer stays hot for 0.15s
    inp.begin_frame(0.05, 0)
    inp.push_event(INPUT_EVENT_KEY_UP, INPUT_KEY_SPACE, 0.0, 0.0)
    inp.push_event(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT | INPUT_MOUSE_RELEASE_BIT, 10.0, 20.0)
    inp.evaluate(0.05)

    assert_false(inp.action_down(ACT_JUMP))
    assert_true(inp.action_just_released(ACT_JUMP))
    assert_false(inp.action_down(ACT_SAVE))  # Ctrl modifier missing
    assert_true(inp.action_buffered(ACT_JUMP))
    assert_true(inp.consume_buffered(ACT_JUMP))
    assert_false(inp.action_buffered(ACT_JUMP))

    # Live rebinding
    assert_true(inp.rebind_key_action(ACT_JUMP, UInt32(ord("K"))))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0)
    inp.evaluate(0.016)
    assert_false(inp.action_down(ACT_JUMP))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_KEY, UInt32(ord("k")), 0.0, 0.0)
    inp.evaluate(0.016)
    assert_true(inp.action_down(ACT_JUMP))


def test_buffered_press_has_one_consumer() raises:
    var delays = StaticTuple[Int, 3](0, 50, 160)
    for i in range(3):
        var delay_ms = delays[i]
        var inp = InputActionMap.empty()
        assert_true(inp.bind_key_action(0, INPUT_KEY_SPACE))
        inp.set_action_buffer_window(0, 0.15)
        inp.begin_frame(0.016, 0)
        inp.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0, 0)
        inp.evaluate(0.016)
        if delay_ms != 0:
            var dt = Float32(delay_ms) / 1000.0
            inp.begin_frame(dt, 0)
            inp.push_event(INPUT_EVENT_KEY_UP, INPUT_KEY_SPACE, 0, 0)
            inp.evaluate(dt)
        assert_equal(inp.consume_buffered(0), delay_ms < 150)
        assert_false(inp.consume_buffered(0))
        assert_equal(inp.action_just_pressed(0), delay_ms == 0)
        inp.begin_frame(0.016, 0)
        inp.push_event(INPUT_EVENT_KEY_UP, INPUT_KEY_SPACE, 0, 0)
        inp.evaluate(0.016)
        assert_false(inp.action_buffered(0))
        inp.begin_frame(0.016, 0)
        inp.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0, 0)
        inp.evaluate(0.016)
        assert_true(inp.consume_buffered(0))
        assert_false(inp.consume_buffered(0))


def test_input_context_priority_and_axes() raises:
    var inp = InputActionMap.empty()
    comptime ACT_GAME_SPACE: Int = 0
    comptime ACT_UI_CONFIRM: Int = 1
    comptime AXIS_X: Int = 0
    comptime AXIS_Y: Int = 1
    comptime AXIS_LOOK_X: Int = 2
    comptime AXIS_ZOOM: Int = 3

    assert_true(inp.bind_key_action(ACT_GAME_SPACE, INPUT_KEY_SPACE, INPUT_CTX_GAMEPLAY, 0, 0, True))
    assert_true(inp.bind_key_action(ACT_UI_CONFIRM, INPUT_KEY_SPACE, INPUT_CTX_UI, 0, 0, True))
    assert_true(inp.bind_key_axis(AXIS_X, UInt32(ord("D")), UInt32(ord("A"))))
    assert_true(inp.bind_key_axis(AXIS_Y, UInt32(ord("W")), UInt32(ord("S"))))
    assert_true(inp.bind_pointer_axis(AXIS_LOOK_X, INPUT_DEV_MOUSE_DX, INPUT_CTX_GAMEPLAY, 0.5, 1.0))
    assert_true(inp.bind_pointer_axis(AXIS_ZOOM, INPUT_DEV_SCROLL_Y, INPUT_CTX_GAMEPLAY, 1.0, 0.0))

    # Enable UI context: Space should be consumed by UI and blocked from Gameplay
    inp.set_context_enabled(INPUT_CTX_UI, True)
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0)
    inp.push_event(INPUT_EVENT_KEY, UInt32(ord("W")), 0.0, 0.0)
    inp.push_event(INPUT_EVENT_KEY, UInt32(ord("D")), 0.0, 0.0)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 100.0, 50.0)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 110.0, 50.0)
    inp.push_event(INPUT_EVENT_POINTER_SCROLL, 0, 0.0, 2.0)
    inp.evaluate(0.016)

    assert_true(inp.action_down(ACT_UI_CONFIRM))
    assert_false(inp.action_down(ACT_GAME_SPACE))

    # 2D diagonal movement clamped to unit circle (0.7071, 0.7071)
    var move = inp.axis_2d(AXIS_X, AXIS_Y, True)
    assert_almost_equal(move[0], Float32(0.70710678), atol=1e-4)
    assert_almost_equal(move[1], Float32(0.70710678), atol=1e-4)
    assert_almost_equal(inp.axis(AXIS_LOOK_X), Float32(5.0), atol=1e-4)
    assert_almost_equal(inp.axis(AXIS_ZOOM), Float32(2.0), atol=1e-4)

    # Deadzone filter on tiny mouse delta (0.5 <= deadzone 1.0 -> 0)
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 110.5, 50.0)
    inp.evaluate(0.016)
    assert_almost_equal(inp.axis(AXIS_LOOK_X), Float32(0.0), atol=1e-6)


def test_pointer_axis_reads_its_device() raises:
    var inp = InputActionMap.empty()
    var devices = [InputDevice.mouse_dx, InputDevice.mouse_dy, InputDevice.scroll_y, InputDevice.mouse_btn]
    for i in range(len(devices)):
        assert_true(inp.bind_pointer_axis(i, devices[i]))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 10.0, 20.0)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 13.0, 25.0)
    inp.push_event(INPUT_EVENT_POINTER_SCROLL, 0, 0.0, 2.0)
    inp.push_event(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT, 13.0, 25.0)
    inp.evaluate(0.016)
    var expected: List[Float32] = [3.0, 5.0, 2.0, 0.0]
    for i in range(len(expected)):
        assert_equal(inp.axis(i), expected[i])


def test_taps_keep_both_edges_and_respect_context_priority() raises:
    var inp = InputActionMap.empty()
    assert_true(inp.bind_key_action(0, INPUT_KEY_SPACE))
    assert_true(inp.bind_key_action(1, INPUT_KEY_SPACE, INPUT_CTX_UI, INPUT_MOD_CTRL))
    assert_true(inp.bind_mouse_action(2, INPUT_MOUSE_LEFT))
    inp.set_context_enabled(INPUT_CTX_UI, True)
    inp.set_action_buffer_window(0, 0.15)
    for action in range(2):
        inp.begin_frame(0.016, INPUT_MOD_CTRL if action == 1 else UInt32(0))
        inp.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0, 0)
        inp.push_event(INPUT_EVENT_KEY_UP, INPUT_KEY_SPACE, 0, 0)
        inp.push_event(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT, 0, 0)
        inp.push_event(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT | INPUT_MOUSE_RELEASE_BIT, 0, 0)
        inp.evaluate(0.016)
        for i in range(3):
            assert_equal(inp.action_just_pressed(i), i == action or i == 2)
            assert_equal(inp.action_just_released(i), i == action or i == 2)
            assert_false(inp.action_down(i))
        inp.begin_frame(0.016, 0)
        inp.evaluate(0.016)
        assert_true(inp.action_buffered(0))
        assert_equal(inp.action_edge_pressed_mask | inp.action_edge_released_mask, UInt32(0))


def test_another_binding_keeps_the_action_held() raises:
    var inp = InputActionMap.empty()
    assert_true(inp.bind_key_action(0, INPUT_KEY_SPACE))
    assert_true(inp.bind_mouse_action(0, INPUT_MOUSE_LEFT))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0, 0)
    inp.evaluate(0.016)
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0, 0)
    inp.push_event(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT, 0, 0)
    inp.push_event(INPUT_EVENT_KEY_UP, INPUT_KEY_SPACE, 0, 0)
    inp.evaluate(0.016)
    assert_true(inp.action_down(0))
    assert_false(inp.action_just_pressed(0))
    assert_false(inp.action_just_released(0))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT | INPUT_MOUSE_RELEASE_BIT, 0, 0)
    inp.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0, 0)
    inp.evaluate(0.016)
    assert_true(inp.action_down(0) and inp.action_just_released(0) and inp.action_just_pressed(0))
    assert_almost_equal(inp.action_hold_sec[0], Float32(0.016), atol=1e-5)


def test_focus_loss_releases_held_input() raises:
    var inp = InputActionMap.empty()
    var w = UInt32(ord("W"))
    assert_true(inp.bind_key_action(0, w))
    assert_true(inp.bind_key_axis(0, w, UInt32(ord("S"))))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_KEY, w, 0, 0)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 10, 10)
    inp.push_event(INPUT_EVENT_POINTER_BTN, 1, 10, 10)
    inp.evaluate(0.016)
    assert_true(inp.action_down(0) and inp.is_mouse_down(1))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_FOCUS_LOST, 0, 10, 10)
    inp.evaluate(0.016)
    assert_true(inp.action_just_released(0) and not inp.is_mouse_down(1))
    assert_equal(inp.axis(0), Float32(0))
    # The pointer comes back far away, which is not a movement.
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 500, 300)
    assert_equal(inp.mouse_dx, Float32(0))
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 503, 300)
    assert_equal(inp.mouse_dx, Float32(3))


def test_a_touch_far_from_the_last_one_is_not_a_drag() raises:
    var inp = InputActionMap.empty()
    inp.push_event(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT, 10, 10)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 14, 10)
    assert_equal(inp.mouse_dx, Float32(4))
    inp.push_event(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT | INPUT_MOUSE_RELEASE_BIT, 14, 10)
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT, 500, 300)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 503, 298)
    assert_equal(inp.mouse_dx, Float32(3))
    assert_equal(inp.mouse_dy, Float32(-2))


def test_captured_motion_turns_without_moving_the_pointer() raises:
    var inp = InputActionMap.empty()
    assert_true(inp.bind_pointer_axis(0, InputDevice.mouse_dx) and inp.bind_pointer_axis(1, InputDevice.mouse_dy))
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 100, 50)
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_POINTER_DELTA, 0, 900, -20)  # Farther than any window is wide.
    inp.push_event(INPUT_EVENT_POINTER_BTN, INPUT_MOUSE_LEFT, 100, 50)
    inp.push_event(INPUT_EVENT_POINTER_DELTA, 0, 0.5, -4)
    inp.evaluate(0.016)
    assert_equal((inp.axis(0), inp.axis(1)), (Float32(900.5), Float32(-24)))
    assert_equal((inp.mouse_x, inp.mouse_y), (Float32(100), Float32(50)))
    # The release puts the pointer somewhere else, which is not a movement.
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 400, 300)
    inp.push_event(INPUT_EVENT_POINTER_MOV, 0, 402, 300)
    assert_equal((inp.mouse_dx, inp.mouse_dy), (Float32(2), Float32(0)))


def test_a_button_of_any_gamepad_drives_its_action() raises:
    var inp = InputActionMap.empty()
    assert_true(inp.bind_gamepad_action(0, INPUT_PAD_BTN_A))
    assert_true(inp.bind_gamepad_action(1, INPUT_PAD_BTN_A, INPUT_CTX_UI))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_CONN, 0, 1, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_CONN, 2, 1, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 1, 0)
    inp.evaluate(0.016)
    assert_equal(inp.gamepad_connected, UInt32(5))
    assert_true(inp.action_just_pressed(0) and inp.action_down(0))
    # Pad 2 takes over from pad 0, which is neither a press nor a release.
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 1, 2)
    inp.push_event(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 0, 0)
    inp.evaluate(0.016)
    assert_true(inp.action_down(0))
    assert_false(inp.action_just_pressed(0) or inp.action_just_released(0))
    # The UI context consumes the button before gameplay sees it.
    inp.set_context_enabled(INPUT_CTX_UI, True)
    inp.begin_frame(0.016, 0)
    inp.evaluate(0.016)
    assert_true(inp.action_just_pressed(1) and inp.action_just_released(0))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 0, 2)
    inp.evaluate(0.016)
    assert_true(inp.action_just_released(1) and not inp.action_down(1))


def test_gamepad_axes_scale_ignore_drift_and_follow_the_farthest_pad() raises:
    var inp = InputActionMap.empty()
    assert_true(inp.bind_gamepad_axis(0, INPUT_PAD_AXIS_LX))
    assert_true(inp.bind_gamepad_axis(1, INPUT_PAD_AXIS_LY, -1.0, 0.25))
    assert_true(inp.bind_gamepad_axis(2, INPUT_PAD_AXIS_RT, 2.0, 0.0))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_LX, 0.5, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_LY, -1.0, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_RT, 0.75, 0)
    inp.evaluate(0.016)
    var expected: List[Float32] = [0.5, 1.0, 1.5]
    for i in range(len(expected)):
        assert_equal(inp.axis(i), expected[i])
    # A stick keeps its value without new events. The dead zone includes its edge.
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_LY, 0.25, 0)
    inp.evaluate(0.016)
    assert_equal(inp.axis(0), Float32(0.5))
    assert_equal(inp.axis(1), Float32(0))
    # Two pads do not add up. The one pushed farther counts, also the other way.
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_LX, -0.75, 3)
    inp.evaluate(0.016)
    assert_equal(inp.axis(0), Float32(-0.75))


def test_gamepad_buttons_drive_an_axis() raises:
    var inp = InputActionMap.empty()
    assert_true(inp.bind_gamepad_button_axis(0, INPUT_PAD_BTN_RIGHT, INPUT_PAD_BTN_LEFT))
    assert_true(inp.bind_gamepad_button_axis(1, INPUT_PAD_BTN_START, INPUT_PAD_BTN_A, scale=2.0))
    assert_true(inp.bind_gamepad_action(0, INPUT_PAD_BTN_RIGHT, INPUT_CTX_UI))
    # Opposite sides cancel out, also from two pads. A has code 0, which for a key means unbound.
    var events: List[RawInputEvent] = [
        RawInputEvent(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_RIGHT, 1.0, 1.0),
        RawInputEvent(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_LEFT, 1.0, 3.0),
        RawInputEvent(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_RIGHT, 0.0, 1.0),
        RawInputEvent(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 1.0, 0.0),
    ]
    var x: List[Float32] = [1.0, 0.0, -1.0, -1.0]
    var y: List[Float32] = [0.0, 0.0, 0.0, -2.0]
    for i in range(len(events)):
        inp.begin_frame(0.016, 0)
        inp.push_event(events[i].kind, events[i].code, events[i].x, events[i].y)
        inp.evaluate(0.016)
        assert_equal(inp.axis(0), x[i])
        assert_equal(inp.axis(1), y[i])
    # The UI context consumes one side before gameplay sees it.
    inp.set_context_enabled(INPUT_CTX_UI, True)
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_RIGHT, 1, 1)
    inp.evaluate(0.016)
    assert_equal(inp.axis(0), Float32(-1))
    inp.set_context_enabled(INPUT_CTX_UI, False)
    inp.begin_frame(0.016, 0)
    inp.evaluate(0.016)
    assert_equal(inp.axis(0), Float32(0))


def test_disconnect_and_focus_loss_release_a_gamepad() raises:
    var inp = InputActionMap.empty()
    assert_true(inp.bind_gamepad_action(0, INPUT_PAD_BTN_START))
    assert_true(inp.bind_gamepad_axis(0, INPUT_PAD_AXIS_RX))
    var causes: List[RawInputEvent] = [
        RawInputEvent(INPUT_EVENT_GAMEPAD_CONN, 1, 0.0, 0.0),
        RawInputEvent(INPUT_EVENT_FOCUS_LOST, 0, 0.0, 0.0),
    ]
    for i in range(len(causes)):
        inp.begin_frame(0.016, 0)
        inp.push_event(INPUT_EVENT_GAMEPAD_CONN, 1, 1, 0)
        inp.push_event(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_START, 1, 1)
        inp.push_event(INPUT_EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_RX, 1, 1)
        inp.evaluate(0.016)
        assert_true(inp.action_just_pressed(0))
        assert_equal(inp.axis(0), Float32(1))
        inp.begin_frame(0.016, 0)
        inp.push_event(causes[i].kind, causes[i].code, causes[i].x, causes[i].y)
        # Stolas sends the releases after the disconnect. They do not bring the pad back.
        inp.push_event(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_START, 0, 1)
        inp.push_event(INPUT_EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_RX, 0, 1)
        inp.evaluate(0.016)
        assert_true(inp.action_just_released(0) and not inp.action_down(0))
        assert_equal(inp.axis(0), Float32(0))
        assert_equal(inp.gamepad_connected, UInt32(0) if i == 0 else UInt32(2))


def test_a_map_made_after_the_connect_event_hears_the_gamepad() raises:
    var inp = InputActionMap.empty()
    assert_true(inp.bind_gamepad_action(0, INPUT_PAD_BTN_A))
    inp.begin_frame(0.016, 0)
    inp.push_event(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 1, 3)
    inp.evaluate(0.016)
    assert_true(inp.action_just_pressed(0))
    assert_equal(inp.gamepad_connected, UInt32(8))


def test_gamepad_codes_out_of_range_change_nothing() raises:
    var inp = InputActionMap.empty()
    assert_false(inp.bind_gamepad_action(0, UInt32(INPUT_PAD_BTN_COUNT)))
    assert_false(inp.bind_gamepad_axis(0, UInt32(INPUT_PAD_AXIS_COUNT)))
    assert_false(inp.bind_gamepad_button_axis(0, UInt32(INPUT_PAD_BTN_COUNT), INPUT_PAD_BTN_LEFT))
    assert_false(inp.bind_gamepad_button_axis(0, INPUT_PAD_BTN_RIGHT, UInt32(INPUT_PAD_BTN_COUNT)))
    var pads: List[Float32] = [-1.0, 4.0, Float32(0.0) / Float32(0.0)]
    for i in range(len(pads)):
        inp.push_event(INPUT_EVENT_GAMEPAD_BTN, INPUT_PAD_BTN_A, 1, pads[i])
        inp.push_event(INPUT_EVENT_GAMEPAD_AXIS, INPUT_PAD_AXIS_LX, 1, pads[i])
    inp.push_event(INPUT_EVENT_GAMEPAD_CONN, UInt32(INPUT_PAD_MAX_DEVICES), 1, 0)
    assert_equal(inp.gamepad_connected, UInt32(0))
    inp.push_event(INPUT_EVENT_GAMEPAD_BTN, UInt32(INPUT_PAD_BTN_COUNT), 1, 3)
    inp.push_event(INPUT_EVENT_GAMEPAD_AXIS, UInt32(INPUT_PAD_AXIS_COUNT), 1, 3)
    for pad in range(INPUT_PAD_MAX_DEVICES):
        assert_equal(inp.gamepad_buttons[pad], UInt32(0))
    for i in range(INPUT_PAD_MAX_DEVICES * INPUT_PAD_AXIS_COUNT):
        assert_equal(inp.gamepad_axes[i], Float32(0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
