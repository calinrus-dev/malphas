"""The keys and gamepad buttons that the player chooses for three actions. The settings of the project keep them between
sessions."""

from std.hash import Hasher
from ecs import SavedState, SessionState, StateReader, StateWriter, World
from hud import HudText
from input import (
    INPUT_CTX_GAMEPLAY, INPUT_KEY_DOWN, INPUT_KEY_ESC, INPUT_KEY_SPACE, INPUT_MOUSE_LEFT, INPUT_MOUSE_MIDDLE, INPUT_MOUSE_RIGHT,
    INPUT_PAD_BTN_A, INPUT_PAD_BTN_GUIDE, INPUT_PAD_BTN_UP, INPUT_PAD_MAX_DEVICES, InputActionMap,
)
from sim_runtime import (
    GAMEPLAY_ACTION_JUMP, make_third_person_input_map, sim_bind_input, sim_load_settings, sim_store_settings,
)

comptime ACTION_FIRE: Int = 2
comptime ACTION_RESTART: Int = 3
comptime ACTION_PAUSE: Int = 4
comptime ROWS: Int = 3  # Fire, jump and restart
comptime MOUSE: UInt32 = 0x100  # Added to the code of a mouse button
comptime KEY_HALF: UInt32 = 0xFFFF  # Of a code: its key or mouse button
comptime PAD_HALF: UInt32 = 0xFFFF0000  # Its gamepad button plus 1, or 0 without one
comptime PAD_A: UInt32 = (INPUT_PAD_BTN_A + 1) << 16
comptime FIXED_KEYS: StaticString = "WASDQP"  # Walk, sprint and pause


struct Controls(Movable, SavedState):
    comptime STATE_NAME: StaticString = "fps.controls"
    var codes: Array[UInt32, ROWS]

    def __init__(out self):
        self.codes = Array[UInt32, ROWS](fill=INPUT_KEY_SPACE)
        self.codes[0] = UInt32(ord("F"))
        self.codes[1] |= PAD_A
        self.codes[2] = UInt32(ord("R"))

    def __init__(out self, mut data: StateReader):
        self.codes = Array[UInt32, ROWS](fill=0)
        for row in range(ROWS): self.codes[row] = data.read[UInt32]()
        # Settings of v0.8.0 have no gamepad button. In later ones, a button can change rows but never goes away.
        if (self.codes[0] | self.codes[1] | self.codes[2]) & PAD_HALF == 0: self.codes[1] |= PAD_A

    def save(self, mut data: StateWriter):
        for row in range(ROWS): data.write(self.codes[row])

    def __hash__(self, mut hasher: Some[Hasher]):
        for row in range(ROWS): self.codes[row].__hash__(hasher)

    def map(self) -> InputActionMap:
        """That of every project, with the keys and buttons of the player. A click always shoots."""
        var map = make_third_person_input_map()
        var actions: Array[Int, ROWS] = [ACTION_FIRE, GAMEPLAY_ACTION_JUMP, ACTION_RESTART]
        for row in range(ROWS):
            var key = self.codes[row] & KEY_HALF
            if key & MOUSE != 0:
                map.clear_action_bindings(actions[row])
                _ = map.bind_mouse_action(actions[row], key & 0xFF)
            else:
                _ = map.rebind_key_action(actions[row], key)
            var pad = self.codes[row] >> 16
            if pad != 0: _ = map.bind_gamepad_action(actions[row], pad - 1)
        _ = map.bind_mouse_action(ACTION_FIRE, INPUT_MOUSE_LEFT)
        _ = map.bind_key_action(ACTION_PAUSE, UInt32(ord("P")))
        return map^


@fieldwise_init
struct Bound(Movable, SessionState):
    """Holds the `Controls`, which as a resource of their own would go into the saved games."""

    var controls: Controls
    var waiting: Int  # Row that takes the next key, or -1
    var ready: Bool  # The key that chose the row is up again

    def wait_for(mut self, mut world: World, row: Int):
        """No action answers until the player has pressed a key, so Enter and R can be chosen too."""
        self.waiting = row
        self.ready = False
        var silent = self.controls.map()
        silent.set_context_enabled(INPUT_CTX_GAMEPLAY, False)
        _ = sim_bind_input(world, silent)
        print("BIND", row, flush=True)

    def listen(mut self, mut world: World, keys: InputActionMap):
        """Gives the next key or gamepad button to the row that waits, which keeps its other half. Two rows with the same one
        exchange theirs, and Escape changes nothing."""
        var code = _pressed(keys)
        if not self.ready:
            self.ready = code == 0
            return
        if code == 0 and not keys.is_key_down(INPUT_KEY_ESC):
            return
        if code != 0:
            var half = PAD_HALF if code & PAD_HALF != 0 else KEY_HALF
            var old = self.controls.codes[self.waiting] & half
            for row in range(ROWS):
                if self.controls.codes[row] & half == code: self.controls.codes[row] ^= code ^ old
            self.controls.codes[self.waiting] = self.controls.codes[self.waiting] & ~half | code
            var stored = sim_store_settings(world, self.controls)
            print("BOUND", self.waiting, code, "stored" if stored else "for this session", flush=True)
        self.waiting = -1
        _ = sim_bind_input(world, self.controls.map())

    def label(self, row: Int) -> HudText[32]:
        var names: Array[StaticString, ROWS] = ["FIRE  ", "JUMP  ", "RESTART  "]
        var keys: Array[StaticString, 11] = [
            "", "", "ENTER", "BACKSPACE", "DELETE", "TAB", "SPACE", "LEFT", "RIGHT", "UP", "DOWN",
        ]
        var pads: Array[StaticString, 12] = ["", "A", "B", "X", "Y", "LB", "RB", "BACK", "START", "GUIDE", "LS", "RS"]
        var text = HudText[32](names[row])
        var code = self.controls.codes[row] & KEY_HALF
        if row == self.waiting:
            text.append("PRESS A KEY")
            return text^
        if code & MOUSE != 0:
            text.append("MOUSE ")
            text.append_int(Int(code & 0xFF))
        elif code <= INPUT_KEY_DOWN:
            text.append(keys[Int(code)])
        else:
            var letter = Array[UInt8, 1](fill=UInt8(code))
            text.append(StringSpan(unsafe_from_utf8=Span(letter)))
        var pad = self.controls.codes[row] >> 16
        if pad != 0 and pad <= INPUT_PAD_BTN_UP:
            text.append("  ")
            text.append(pads[Int(pad)])
        return text^


def take_bound(mut world: World) -> Bound:
    """The controls of the session. The first tick reads them from the settings, and the host keeps the map from then on."""
    var kept = world.take_resource[Bound]()
    if kept: return kept.take()
    var stored = sim_load_settings[Controls](world)
    var bound = Bound(stored.take() if stored else Controls(), -1, False)
    _ = sim_bind_input(world, bound.controls.map())
    return bound^


def pressed(keys: InputActionMap, action: Int) -> Bool:
    return keys.action_just_pressed(action)


def _pressed(keys: InputActionMap) -> UInt32:
    """The first key, mouse button or gamepad button that is down and that a row can take, or 0. Codes up to 32 after Down
    include the function keys, which belong to the host. The D-pad walks, and GUIDE belongs to the system."""
    for code in range(2, ord("Z") + 1):
        if code > Int(INPUT_KEY_DOWN) and code <= 32 or not keys.is_key_down(UInt32(code)): continue
        var fixed = False
        for letter in FIXED_KEYS.as_bytes(): fixed = fixed or Int(letter) == code
        if not fixed: return UInt32(code)
    for button in [INPUT_MOUSE_MIDDLE, INPUT_MOUSE_RIGHT]:
        if keys.is_mouse_down(button): return MOUSE | button
    for pad in range(INPUT_PAD_MAX_DEVICES):
        for button in range(Int(INPUT_PAD_BTN_UP)):
            if button != Int(INPUT_PAD_BTN_GUIDE) and (keys.gamepad_buttons[pad] >> UInt32(button)) & 1 != 0:
                return UInt32(button + 1) << 16
    return 0
