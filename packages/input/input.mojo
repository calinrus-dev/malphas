"""Freestanding data-oriented Action/Axis Input Map with context layers, chords, deadzones, and input buffering.

Zero internal engine dependencies (Layer 0): compiles in strict isolation and
consumes the 16-byte Stolas/Malphas InputEvent ABI layout directly.
"""

from std.math import sqrt
from std.sys import size_of
from std.utils import StaticTuple

# Wire-compatible event kinds (matches Stolas / Malphas C11 ABI)
comptime INPUT_EVENT_NONE: UInt32 = 0
comptime INPUT_EVENT_POINTER_MOV: UInt32 = 1
comptime INPUT_EVENT_POINTER_BTN: UInt32 = 2
comptime INPUT_EVENT_KEY: UInt32 = 3
comptime INPUT_EVENT_RESIZE: UInt32 = 4
comptime INPUT_EVENT_TEXT_CHAR: UInt32 = 5
comptime INPUT_EVENT_POINTER_SCROLL: UInt32 = 6
comptime INPUT_EVENT_KEY_UP: UInt32 = 7
comptime INPUT_EVENT_FOCUS_LOST: UInt32 = 8

# Cross-platform key codes (letters use ASCII 'A'..'Z', digits '0'..'9')
comptime INPUT_KEY_NONE: UInt32 = 0
comptime INPUT_KEY_ESC: UInt32 = 1
comptime INPUT_KEY_ENTER: UInt32 = 2
comptime INPUT_KEY_BACKSPACE: UInt32 = 3
comptime INPUT_KEY_DELETE: UInt32 = 4
comptime INPUT_KEY_TAB: UInt32 = 5
comptime INPUT_KEY_SPACE: UInt32 = 6
comptime INPUT_KEY_LEFT: UInt32 = 7
comptime INPUT_KEY_RIGHT: UInt32 = 8
comptime INPUT_KEY_UP: UInt32 = 9
comptime INPUT_KEY_DOWN: UInt32 = 10
comptime INPUT_KEY_HOME: UInt32 = 11
comptime INPUT_KEY_END: UInt32 = 12
comptime INPUT_KEY_F1: UInt32 = 13
comptime INPUT_KEY_F11: UInt32 = 14
comptime INPUT_KEY_F12: UInt32 = 15
comptime INPUT_KEY_F5: UInt32 = 16

# Modifier bitmask
comptime INPUT_MOD_SHIFT: UInt32 = 1
comptime INPUT_MOD_CTRL: UInt32 = 2
comptime INPUT_MOD_ALT: UInt32 = 4

# Mouse button codes
comptime INPUT_MOUSE_LEFT: UInt32 = 1
comptime INPUT_MOUSE_MIDDLE: UInt32 = 2
comptime INPUT_MOUSE_RIGHT: UInt32 = 3
comptime INPUT_MOUSE_RELEASE_BIT: UInt32 = 0x100

# Default priority context IDs (higher ID = higher priority when active)
comptime INPUT_CTX_GAMEPLAY: UInt32 = 0
comptime INPUT_CTX_UI: UInt32 = 1
comptime INPUT_CTX_MENU: UInt32 = 2
comptime MAX_INPUT_CONTEXTS: Int = 8

comptime MAX_INPUT_ACTIONS: Int = 32
comptime MAX_INPUT_ACTION_BINDINGS: Int = 64
comptime MAX_INPUT_AXES: Int = 16
comptime MAX_INPUT_AXIS_BINDINGS: Int = 48


enum InputDevice(TrivialRegisterPassable, Equatable):
    """Source that a binding reads."""

    case key
    case mouse_btn
    case mouse_dx
    case mouse_dy
    case scroll_y


comptime INPUT_DEV_KEY = InputDevice.key
comptime INPUT_DEV_MOUSE_BTN = InputDevice.mouse_btn
comptime INPUT_DEV_MOUSE_DX = InputDevice.mouse_dx
comptime INPUT_DEV_MOUSE_DY = InputDevice.mouse_dy
comptime INPUT_DEV_SCROLL_Y = InputDevice.scroll_y


@fieldwise_init
struct RawInputEvent(Copyable, Movable, TrivialRegisterPassable):
    """Binary-compatible 16-byte input event matching StolasInputEvent / MalphasInputEvent."""

    var kind: UInt32
    var code: UInt32
    var x: Float32
    var y: Float32


@fieldwise_init
struct ActionBinding(Copyable, Movable, TrivialRegisterPassable):
    var action_id: UInt16
    var context_id: UInt8
    var device: InputDevice
    var code: UInt32
    var req_mods: UInt8
    var forbid_mods: UInt8
    var consume: UInt8
    var active: UInt8

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, INPUT_DEV_KEY, 0, 0, 0, 0, 0)

    def matches_modifiers(self, mods: UInt32) -> Bool:
        return (mods & UInt32(self.req_mods)) == UInt32(self.req_mods) and (mods & UInt32(self.forbid_mods)) == 0


@fieldwise_init
struct AxisBinding(Copyable, Movable, TrivialRegisterPassable):
    var axis_id: UInt16
    var context_id: UInt8
    var device: InputDevice
    var pos_code: UInt32
    var neg_code: UInt32
    var scale: Float32
    var deadzone: Float32
    var active: UInt8
    var pad0: UInt8
    var pad1: UInt16

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, INPUT_DEV_KEY, 0, 0, 1.0, 0.0, 0, 0, 0)


def input_normalize_key_code(code: UInt32) -> UInt32:
    """Normalizes ASCII lowercase letters and space to canonical Stolas/Malphas key codes."""
    if code == 32:
        return INPUT_KEY_SPACE
    if code >= 97 and code <= 122:
        return code - 32
    return code


def verify_input_layouts():
    comptime assert size_of[RawInputEvent]() == 16, "RawInputEvent must be 16 bytes"
    comptime assert size_of[ActionBinding]() == 12, "ActionBinding must be 12 bytes"
    comptime assert size_of[AxisBinding]() == 24, "AxisBinding must be 24 bytes"


struct InputActionMap(Copyable, Movable):
    """Zero-allocation context-layered input map with chords, axes, deadzones, and buffering."""

    var keys_down: StaticTuple[UInt64, 4]
    var keys_prev: StaticTuple[UInt64, 4]
    var mouse_down: UInt32
    var mouse_prev: UInt32
    var modifiers: UInt32
    var active_ctx_mask: UInt32
    var pointer_valid: UInt32
    var mouse_x: Float32
    var mouse_y: Float32
    var mouse_dx: Float32
    var mouse_dy: Float32
    var scroll_x: Float32
    var scroll_y: Float32

    var action_bindings: StaticTuple[ActionBinding, MAX_INPUT_ACTION_BINDINGS]
    var action_consumed_mask: UInt32
    var action_binding_count: Int
    var axis_bindings: StaticTuple[AxisBinding, MAX_INPUT_AXIS_BINDINGS]
    var axis_binding_count: Int

    var action_down_mask: UInt32
    var action_prev_mask: UInt32
    var action_edge_pressed_mask: UInt32
    var action_edge_released_mask: UInt32
    var action_hold_sec: StaticTuple[Float32, MAX_INPUT_ACTIONS]
    var action_buffer_window: StaticTuple[Float32, MAX_INPUT_ACTIONS]
    var action_buffer_rem: StaticTuple[Float32, MAX_INPUT_ACTIONS]
    var axis_values: StaticTuple[Float32, MAX_INPUT_AXES]

    def __init__(out self):
        self.keys_down = StaticTuple[UInt64, 4](UInt64(0))
        self.keys_prev = StaticTuple[UInt64, 4](UInt64(0))
        self.mouse_down = 0
        self.mouse_prev = 0
        self.modifiers = 0
        self.active_ctx_mask = 1 << INPUT_CTX_GAMEPLAY
        self.pointer_valid = 0
        self.mouse_x = 0.0
        self.mouse_y = 0.0
        self.mouse_dx = 0.0
        self.mouse_dy = 0.0
        self.scroll_x = 0.0
        self.scroll_y = 0.0
        self.action_bindings = StaticTuple[ActionBinding, MAX_INPUT_ACTION_BINDINGS](
            ActionBinding.empty()
        )
        self.action_consumed_mask = 0
        self.action_binding_count = 0
        self.axis_bindings = StaticTuple[AxisBinding, MAX_INPUT_AXIS_BINDINGS](
            AxisBinding.empty()
        )
        self.axis_binding_count = 0
        self.action_down_mask = 0
        self.action_prev_mask = 0
        self.action_edge_pressed_mask = 0
        self.action_edge_released_mask = 0
        self.action_hold_sec = StaticTuple[Float32, MAX_INPUT_ACTIONS](Float32(0.0))
        self.action_buffer_window = StaticTuple[Float32, MAX_INPUT_ACTIONS](Float32(0.0))
        self.action_buffer_rem = StaticTuple[Float32, MAX_INPUT_ACTIONS](Float32(0.0))
        self.axis_values = StaticTuple[Float32, MAX_INPUT_AXES](Float32(0.0))

    @staticmethod
    def empty() -> Self:
        return Self()

    def set_context_enabled(mut self, ctx_id: UInt32, enabled: Bool):
        if Int(ctx_id) >= MAX_INPUT_CONTEXTS:
            return
        var bit = UInt32(1) << ctx_id
        if enabled:
            self.active_ctx_mask |= bit
        else:
            self.active_ctx_mask &= ~bit

    def is_context_enabled(self, ctx_id: UInt32) -> Bool:
        if Int(ctx_id) >= MAX_INPUT_CONTEXTS:
            return False
        return (self.active_ctx_mask & (UInt32(1) << ctx_id)) != 0

    def set_action_buffer_window(mut self, action_id: Int, window_sec: Float32):
        if action_id >= 0 and action_id < MAX_INPUT_ACTIONS:
            self.action_buffer_window[action_id] = max(window_sec, Float32(0.0))

    def bind_key_action(
        mut self,
        action_id: Int,
        key_code: UInt32,
        ctx_id: UInt32 = INPUT_CTX_GAMEPLAY,
        req_mods: UInt32 = 0,
        forbid_mods: UInt32 = 0,
        consume: Bool = True,
    ) -> Bool:
        if action_id < 0 or action_id >= MAX_INPUT_ACTIONS:
            return False
        if Int(ctx_id) >= MAX_INPUT_CONTEXTS or self.action_binding_count >= MAX_INPUT_ACTION_BINDINGS:
            return False
        var norm = input_normalize_key_code(key_code)
        self.action_bindings[self.action_binding_count] = ActionBinding(
            UInt16(action_id),
            UInt8(ctx_id),
            INPUT_DEV_KEY,
            norm,
            UInt8(req_mods & 0x7),
            UInt8(forbid_mods & 0x7),
            UInt8(1 if consume else 0),
            1,
        )
        self.action_binding_count += 1
        return True

    def bind_mouse_action(
        mut self,
        action_id: Int,
        mouse_btn: UInt32,
        ctx_id: UInt32 = INPUT_CTX_GAMEPLAY,
        req_mods: UInt32 = 0,
        forbid_mods: UInt32 = 0,
        consume: Bool = True,
    ) -> Bool:
        if action_id < 0 or action_id >= MAX_INPUT_ACTIONS:
            return False
        if Int(ctx_id) >= MAX_INPUT_CONTEXTS or self.action_binding_count >= MAX_INPUT_ACTION_BINDINGS:
            return False
        self.action_bindings[self.action_binding_count] = ActionBinding(
            UInt16(action_id),
            UInt8(ctx_id),
            INPUT_DEV_MOUSE_BTN,
            mouse_btn & 0x1F,
            UInt8(req_mods & 0x7),
            UInt8(forbid_mods & 0x7),
            UInt8(1 if consume else 0),
            1,
        )
        self.action_binding_count += 1
        return True

    def clear_action_bindings(mut self, action_id: Int):
        var write_idx = 0
        for i in range(self.action_binding_count):
            if Int(self.action_bindings[i].action_id) != action_id:
                if write_idx != i:
                    self.action_bindings[write_idx] = self.action_bindings[i]
                write_idx += 1
        self.action_binding_count = write_idx

    def rebind_key_action(
        mut self,
        action_id: Int,
        new_key_code: UInt32,
        ctx_id: UInt32 = INPUT_CTX_GAMEPLAY,
        req_mods: UInt32 = 0,
        forbid_mods: UInt32 = 0,
    ) -> Bool:
        self.clear_action_bindings(action_id)
        return self.bind_key_action(action_id, new_key_code, ctx_id, req_mods, forbid_mods, True)

    def bind_key_axis(
        mut self,
        axis_id: Int,
        pos_key: UInt32,
        neg_key: UInt32,
        ctx_id: UInt32 = INPUT_CTX_GAMEPLAY,
        scale: Float32 = 1.0,
        deadzone: Float32 = 0.0,
    ) -> Bool:
        if axis_id < 0 or axis_id >= MAX_INPUT_AXES:
            return False
        if Int(ctx_id) >= MAX_INPUT_CONTEXTS or self.axis_binding_count >= MAX_INPUT_AXIS_BINDINGS:
            return False
        self.axis_bindings[self.axis_binding_count] = AxisBinding(
            UInt16(axis_id),
            UInt8(ctx_id),
            INPUT_DEV_KEY,
            input_normalize_key_code(pos_key),
            input_normalize_key_code(neg_key),
            scale,
            max(deadzone, Float32(0.0)),
            1,
            0,
            0,
        )
        self.axis_binding_count += 1
        return True

    def bind_pointer_axis(
        mut self,
        axis_id: Int,
        device: InputDevice,
        ctx_id: UInt32 = INPUT_CTX_GAMEPLAY,
        scale: Float32 = 1.0,
        deadzone: Float32 = 0.0,
    ) -> Bool:
        if axis_id < 0 or axis_id >= MAX_INPUT_AXES:
            return False
        if Int(ctx_id) >= MAX_INPUT_CONTEXTS or self.axis_binding_count >= MAX_INPUT_AXIS_BINDINGS:
            return False
        self.axis_bindings[self.axis_binding_count] = AxisBinding(
            UInt16(axis_id),
            UInt8(ctx_id),
            device,
            0,
            0,
            scale,
            max(deadzone, Float32(0.0)),
            1,
            0,
            0,
        )
        self.axis_binding_count += 1
        return True

    def _set_key(mut self, code: UInt32, down: Bool):
        var norm = input_normalize_key_code(code)
        if norm >= 256:
            return
        var word = Int(norm >> 6)
        var bit = UInt64(1) << UInt64(norm & 63)
        if ((self.keys_down[word] & bit) != 0) == down:
            return
        if down:
            self.keys_down[word] |= bit
        else:
            self.keys_down[word] &= ~bit
        self._resolve_actions()

    def release_all(mut self):
        """Release held keys and buttons. The next pointer event starts a new delta."""
        self.keys_down = StaticTuple[UInt64, 4](fill=0)
        self.mouse_down = 0
        self.pointer_valid = 0
        self._resolve_actions()

    def is_key_down(self, code: UInt32) -> Bool:
        var norm = input_normalize_key_code(code)
        if norm >= 256:
            return False
        var word = Int(norm >> 6)
        var bit = UInt64(1) << UInt64(norm & 63)
        return (self.keys_down[word] & bit) != 0

    def _axis_key_down(self, code: UInt32, ctx: UInt8) -> Bool:
        """A consuming action masks this direction only in lower priority contexts."""
        if code == 0 or not self.is_key_down(code):
            return False
        if (self.active_ctx_mask >> (UInt32(ctx) + 1)) == 0:
            return True
        for i in range(self.action_binding_count):
            var b = self.action_bindings[i]
            if b.device != INPUT_DEV_KEY or b.code != code or b.active == 0 or b.consume == 0:
                continue
            if b.context_id > ctx and self.is_context_enabled(UInt32(b.context_id)) and b.matches_modifiers(self.modifiers):
                return False
        return True

    def is_mouse_down(self, btn: UInt32) -> Bool:
        if btn >= 32:
            return False
        return (self.mouse_down & (UInt32(1) << btn)) != 0

    def begin_frame(mut self, dt_sec: Float32, modifiers: UInt32):
        self.action_consumed_mask = 0
        for w in range(4):
            self.keys_prev[w] = self.keys_down[w]
        self.mouse_prev = self.mouse_down
        self.action_prev_mask = self.action_down_mask
        self.action_edge_pressed_mask = 0
        self.action_edge_released_mask = 0
        self.modifiers = modifiers
        self.mouse_dx = 0.0
        self.mouse_dy = 0.0
        self.scroll_x = 0.0
        self.scroll_y = 0.0
        var dt = max(dt_sec, Float32(0.0))
        for i in range(MAX_INPUT_ACTIONS):
            if self.action_buffer_rem[i] > 0.0:
                self.action_buffer_rem[i] = max(self.action_buffer_rem[i] - dt, Float32(0.0))

    def push_event(mut self, kind: UInt32, code: UInt32, x: Float32, y: Float32):
        if kind == INPUT_EVENT_KEY:
            self._set_key(code, True)
        elif kind == INPUT_EVENT_KEY_UP:
            self._set_key(code, False)
        elif kind == INPUT_EVENT_POINTER_MOV:
            if self.pointer_valid != 0:
                self.mouse_dx += x - self.mouse_x
                self.mouse_dy += y - self.mouse_y
            self.mouse_x = x
            self.mouse_y = y
            self.pointer_valid = 1
        elif kind == INPUT_EVENT_POINTER_BTN:
            var released = (code & INPUT_MOUSE_RELEASE_BIT) != 0
            var btn = code & 0xFF
            if btn == 4:
                if not released:
                    self.scroll_y += 1.0
            elif btn == 5:
                if not released:
                    self.scroll_y -= 1.0
            elif btn < 32:
                var bit = UInt32(1) << btn
                if ((self.mouse_down & bit) == 0) == released:
                    return
                if released:
                    self.mouse_down &= ~bit
                else:
                    self.mouse_down |= bit
                    # A touch lands without a move: its jump from the last contact is not a drag.
                    self.mouse_x = x
                    self.mouse_y = y
                    self.pointer_valid = 1
                self._resolve_actions()
        elif kind == INPUT_EVENT_POINTER_SCROLL:
            self.scroll_x += x
            self.scroll_y += y
        elif kind == INPUT_EVENT_FOCUS_LOST:
            self.release_all()

    def ingest_events(
        mut self,
        events: Pointer[RawInputEvent, _],
        count: Int,
    ):
        for i in range(count):
            var ev = events[unsafe_offset=i]
            self.push_event(ev.kind, ev.code, ev.x, ev.y)

    def _resolve_actions(mut self):
        """Accumulate edges of the combined action across all bindings in priority order."""
        var next_down: UInt32 = 0
        var consumed_keys = StaticTuple[UInt64, 4](UInt64(0))
        var consumed_mouse: UInt32 = 0

        for rev in range(MAX_INPUT_CONTEXTS):
            var ctx = UInt32(MAX_INPUT_CONTEXTS - 1 - rev)
            if not self.is_context_enabled(ctx):
                continue
            for bi in range(self.action_binding_count):
                var b = self.action_bindings[bi]
                if b.active == 0 or UInt32(b.context_id) != ctx:
                    continue
                if not b.matches_modifiers(self.modifiers):
                    continue

                var matched = False
                if b.device == INPUT_DEV_KEY and b.code < 256:
                    var w = Int(b.code >> 6)
                    var bit = UInt64(1) << UInt64(b.code & 63)
                    if (self.keys_down[w] & bit) != 0 and (consumed_keys[w] & bit) == 0:
                        matched = True
                        if b.consume != 0:
                            consumed_keys[w] |= bit
                elif b.device == INPUT_DEV_MOUSE_BTN and b.code < 32:
                    var bit = UInt32(1) << b.code
                    if (self.mouse_down & bit) != 0 and (consumed_mouse & bit) == 0:
                        matched = True
                        if b.consume != 0:
                            consumed_mouse |= bit

                if matched:
                    next_down |= UInt32(1) << UInt32(b.action_id)

        self.action_edge_pressed_mask |= next_down & ~self.action_down_mask
        self.action_edge_released_mask |= self.action_down_mask & ~next_down
        self.action_down_mask = next_down

    def evaluate(mut self, dt_sec: Float32):
        """Resolve context and modifier changes even on empty frames. Advance timers and axes once."""
        self._resolve_actions()
        var dt = max(dt_sec, Float32(0.0))
        for i in range(MAX_INPUT_ACTIONS):
            var bit = UInt32(1) << UInt32(i)
            if (self.action_edge_pressed_mask & ~self.action_consumed_mask & bit) != 0 and self.action_buffer_window[i] > 0.0:
                self.action_buffer_rem[i] = self.action_buffer_window[i]
            if (self.action_down_mask & bit) != 0:
                self.action_hold_sec[i] = dt if (self.action_edge_pressed_mask & bit) != 0 else self.action_hold_sec[i] + dt
            else:
                self.action_hold_sec[i] = 0.0

        for a in range(MAX_INPUT_AXES):
            self.axis_values[a] = 0.0

        for bi in range(self.axis_binding_count):
            var ab = self.axis_bindings[bi]
            if ab.active == 0 or not self.is_context_enabled(UInt32(ab.context_id)):
                continue
            var raw: Float32 = 0.0
            match ab.device:
                case InputDevice.key:
                    if self._axis_key_down(ab.pos_code, ab.context_id):
                        raw += 1.0
                    if self._axis_key_down(ab.neg_code, ab.context_id):
                        raw -= 1.0
                case InputDevice.mouse_dx:
                    raw = self.mouse_dx
                case InputDevice.mouse_dy:
                    raw = self.mouse_dy
                case InputDevice.scroll_y:
                    raw = self.scroll_y
                case InputDevice.mouse_btn:
                    pass

            var mag = abs(raw)
            if mag <= ab.deadzone:
                raw = 0.0
            elif ab.deadzone > 0.0 and ab.device == INPUT_DEV_KEY:
                raw = Float32(1.0) if raw > 0.0 else Float32(-1.0)
            self.axis_values[Int(ab.axis_id)] += raw * ab.scale

    def action_down(self, action_id: Int) -> Bool:
        if action_id < 0 or action_id >= MAX_INPUT_ACTIONS:
            return False
        return (self.action_down_mask & (UInt32(1) << UInt32(action_id))) != 0

    def action_just_pressed(self, action_id: Int) -> Bool:
        if action_id < 0 or action_id >= MAX_INPUT_ACTIONS:
            return False
        return (self.action_edge_pressed_mask & (UInt32(1) << UInt32(action_id))) != 0

    def action_just_released(self, action_id: Int) -> Bool:
        if action_id < 0 or action_id >= MAX_INPUT_ACTIONS:
            return False
        return (self.action_edge_released_mask & (UInt32(1) << UInt32(action_id))) != 0

    def action_buffered(self, action_id: Int) -> Bool:
        if action_id < 0 or action_id >= MAX_INPUT_ACTIONS:
            return False
        if (self.action_consumed_mask & (UInt32(1) << UInt32(action_id))) != 0:
            return False
        return self.action_just_pressed(action_id) or self.action_buffer_rem[action_id] > 0.0

    def consume_buffered(mut self, action_id: Int) -> Bool:
        """Claim a press without clearing the edge observed by other readers."""
        if not self.action_buffered(action_id):
            return False
        self.action_consumed_mask |= UInt32(1) << UInt32(action_id)
        self.action_buffer_rem[action_id] = 0.0
        return True

    def axis(self, axis_id: Int) -> Float32:
        if axis_id < 0 or axis_id >= MAX_INPUT_AXES:
            return 0.0
        return self.axis_values[axis_id]

    def axis_2d(
        self,
        x_axis_id: Int,
        y_axis_id: Int,
        clamp_unit: Bool = True,
    ) -> Tuple[Float32, Float32]:
        var x = self.axis(x_axis_id)
        var y = self.axis(y_axis_id)
        if clamp_unit:
            var len2 = x * x + y * y
            if len2 > 1.0:
                var inv = Float32(1.0) / sqrt(len2)
                x *= inv
                y *= inv
        return (x, y)
