"""The keys that the player chooses for three actions. The settings of the project keep them between sessions."""

from std.hash import Hasher
from ecs import SavedState, SessionState, StateReader, StateWriter, World
from hud import HudText
from input import (
    INPUT_CTX_GAMEPLAY, INPUT_KEY_DOWN, INPUT_KEY_ESC, INPUT_KEY_SPACE, INPUT_MOUSE_LEFT, INPUT_MOUSE_MIDDLE, INPUT_MOUSE_RIGHT,
    INPUT_PAD_BTN_A, InputActionMap,
)
from sim_runtime import (
    GAMEPLAY_ACTION_JUMP, make_third_person_input_map, sim_bind_input, sim_load_settings, sim_store_settings,
)

comptime ACTION_FIRE: Int = 2
comptime ACTION_RESTART: Int = 3
comptime ACTION_PAUSE: Int = 4
comptime ROWS: Int = 3  # Fire, jump and restart
comptime MOUSE: UInt32 = 0x100  # Added to the code of a mouse button
comptime FIXED_KEYS: StaticString = "WASDQP"  # Walk, sprint and pause


struct Controls(Movable, SavedState):
    comptime STATE_NAME: StaticString = "fps.controls"
    var codes: Array[UInt32, ROWS]

    def __init__(out self):
        self.codes = Array[UInt32, ROWS](fill=INPUT_KEY_SPACE)
        self.codes[0] = UInt32(ord("F"))
        self.codes[2] = UInt32(ord("R"))

    def __init__(out self, mut data: StateReader):
        self.codes = Array[UInt32, ROWS](fill=0)
        for row in range(ROWS): self.codes[row] = data.read[UInt32]()

    def save(self, mut data: StateWriter):
        for row in range(ROWS): data.write(self.codes[row])

    def __hash__(self, mut hasher: Some[Hasher]):
        for row in range(ROWS): self.codes[row].__hash__(hasher)

    def map(self) -> InputActionMap:
        """That of every project, with the keys of the player. A click always shoots, and gamepad A always jumps."""
        var map = make_third_person_input_map()
        var actions: Array[Int, ROWS] = [ACTION_FIRE, GAMEPLAY_ACTION_JUMP, ACTION_RESTART]
        for row in range(ROWS):
            if self.codes[row] & MOUSE != 0:
                map.clear_action_bindings(actions[row])
                _ = map.bind_mouse_action(actions[row], self.codes[row] & 0xFF)
            else:
                _ = map.rebind_key_action(actions[row], self.codes[row])
        _ = map.bind_mouse_action(ACTION_FIRE, INPUT_MOUSE_LEFT)
        _ = map.bind_gamepad_action(GAMEPLAY_ACTION_JUMP, INPUT_PAD_BTN_A)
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
        """Gives the next key to the row that waits. Two rows with one key exchange theirs, and Escape changes nothing."""
        var code = _pressed(keys)
        if not self.ready:
            self.ready = code == 0
            return
        if code == 0 and not keys.is_key_down(INPUT_KEY_ESC):
            return
        if code != 0:
            for row in range(ROWS):
                if self.controls.codes[row] == code: self.controls.codes[row] = self.controls.codes[self.waiting]
            self.controls.codes[self.waiting] = code
            var stored = sim_store_settings(world, self.controls)
            print("BOUND", self.waiting, code, "stored" if stored else "for this session", flush=True)
        self.waiting = -1
        _ = sim_bind_input(world, self.controls.map())

    def label(self, row: Int) -> HudText[32]:
        var names: Array[StaticString, ROWS] = ["FIRE  ", "JUMP  ", "RESTART  "]
        var keys: Array[StaticString, 11] = [
            "", "", "ENTER", "BACKSPACE", "DELETE", "TAB", "SPACE", "LEFT", "RIGHT", "UP", "DOWN",
        ]
        var text = HudText[32](names[row])
        var code = self.controls.codes[row]
        if row == self.waiting:
            text.append("PRESS A KEY")
        elif code & MOUSE != 0:
            text.append("MOUSE ")
            text.append_int(Int(code & 0xFF))
        elif code <= INPUT_KEY_DOWN:
            text.append(keys[Int(code)])
        else:
            var letter = Array[UInt8, 1](fill=UInt8(code))
            text.append(StringSpan(unsafe_from_utf8=Span(letter)))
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
    """A new press. X11 repeats a held key as a release and a press, which is an edge of an action that was already down."""
    return keys.action_just_pressed(action) and (keys.action_prev_mask & (UInt32(1) << UInt32(action))) == 0


def _pressed(keys: InputActionMap) -> UInt32:
    """The first key or mouse button that is down and that a row can take, or 0. Codes up to 32 after Down include the
    function keys, which belong to the host."""
    for code in range(2, ord("Z") + 1):
        if code > Int(INPUT_KEY_DOWN) and code <= 32 or not keys.is_key_down(UInt32(code)): continue
        var fixed = False
        for letter in FIXED_KEYS.as_bytes(): fixed = fixed or Int(letter) == code
        if not fixed: return UInt32(code)
    for button in [INPUT_MOUSE_MIDDLE, INPUT_MOUSE_RIGHT]:
        if keys.is_mouse_down(button): return MOUSE | button
    return 0
