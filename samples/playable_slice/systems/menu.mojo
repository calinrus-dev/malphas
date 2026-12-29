"""Pause menu: P or Start opens it, and the pointer, the keyboard or a gamepad chooses a button. Prints a line at each change."""

from ecs import World
from hud import HudAnchor, HudButton, HudCanvas, HudDrawList, draw_button
from input import INPUT_PAD_BTN_START, INPUT_PAD_MAX_DEVICES, InputActionMap
from scene.scene_state import scene_capture_pointer
from sim_runtime import sim_change_scene, sim_hud, sim_request_quit

from .readout import PANEL

comptime RESUME: UInt32 = 1
comptime RESPAWN: UInt32 = 2
comptime NEW_GAME: UInt32 = 3
comptime QUIT: UInt32 = 4


@fieldwise_init
struct SliceMenu(Movable):
    """What the menu keeps between ticks. It is a resource of the world, so a restart closes it."""

    var open: Bool
    var toggle_held: Bool
    var respawn: Bool
    var focused: UInt32


def tick_menu(mut world: World, keys: InputActionMap) -> Optional[Bool]:
    """None while the menu has the tick, also in the one that closes it. Later, whether the player asked to respawn."""
    if not sim_hud(world):
        return False
    var kept = world.take_resource[SliceMenu]()
    if not kept:
        kept = SliceMenu(False, False, False, 0)
    var menu = kept.take()
    var toggle = keys.is_key_down(UInt32(ord("P")))
    for pad in range(INPUT_PAD_MAX_DEVICES):
        toggle = toggle or (keys.gamepad_buttons[pad] >> INPUT_PAD_BTN_START) & 1 != 0
    var was_open = menu.open
    if toggle and not menu.toggle_held:
        menu.open = not was_open
        menu.focused = 0
        print(StaticString("MENU open") if menu.open else StaticString("MENU resume"), flush=True)
    menu.toggle_held = toggle

    if menu.open:
        var chosen = _show(world, menu)
        if chosen != 0:
            menu.open = False
            menu.respawn = chosen == RESPAWN
            if chosen == NEW_GAME and sim_change_scene(world, "main"):
                print("MENU new game", flush=True)  # If the scene does not load, the game goes on with the menu closed.
            elif chosen == QUIT:
                sim_request_quit(world)
                print("MENU quit", flush=True)
            else:
                print(StaticString("MENU respawn") if menu.respawn else StaticString("MENU resume"), flush=True)
    if menu.open != was_open:
        scene_capture_pointer(world, not menu.open)
    var result = Optional[Bool](None)
    if not was_open and not menu.open:
        result = menu.respawn
        menu.respawn = False
    _ = world.insert_resource(menu^)
    return result


def _show(mut world: World, mut menu: SliceMenu) -> UInt32:
    """Draws the buttons and returns the one chosen in this tick, or 0."""
    ref overlay = sim_hud(world).value()[]
    var canvas = HudCanvas.fit(overlay.width, overlay.height)
    var panel = canvas.place(HudAnchor.CENTER, 560.0, 540.0, 0.0, 60.0)  # RESPAWN is in the middle of the screen.
    var margin = canvas.px(40.0)
    var width = panel.w - 2.0 * margin
    var height = canvas.px(100.0)
    var step = canvas.px(120.0)
    var resume = HudButton(RESUME, panel.place(HudAnchor.TOP, width, height, 0.0, margin), True)
    var respawn = HudButton(RESPAWN, panel.place(HudAnchor.TOP, width, height, 0.0, margin + step), True)
    var new_game = HudButton(NEW_GAME, panel.place(HudAnchor.TOP, width, height, 0.0, margin + 2.0 * step), True)
    var quit = HudButton(QUIT, panel.place(HudAnchor.BOTTOM, width, height, 0.0, margin), True)
    var buttons: Array[HudButton, 4] = [resume, respawn, new_game, quit]
    var chosen = overlay.choose(Span(buttons))  # Before drawing, so that the new focus shows in this tick
    var focus = overlay.focus
    if focus.focused != menu.focused:
        menu.focused = focus.focused
        print("MENU focus", focus.focused, flush=True)

    var list = HudDrawList(overlay.storage(), canvas.area)
    list.push(panel, PANEL)
    draw_button(list, resume, "RESUME", focus, canvas.px(6.0))
    draw_button(list, respawn, "RESPAWN", focus, canvas.px(6.0))
    draw_button(list, new_game, "NEW GAME", focus, canvas.px(6.0))
    draw_button(list, quit, "QUIT", focus, canvas.px(6.0))
    overlay.count = list.count
    return chosen
