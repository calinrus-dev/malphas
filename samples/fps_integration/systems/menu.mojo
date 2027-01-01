"""Title and pause menu, also after a win or a death. Prints a line at each change."""

from ecs import World
from hud import HudAnchor, HudButton, HudCanvas, HudDrawList, draw_button, draw_text_ascii, rgba8
from input import InputActionMap
from scene.scene_state import scene_capture_pointer
from sim_runtime import (
    SaveResult, find_role, get_position, sim_change_scene, sim_hud, sim_load_game, sim_request_quit, sim_save_game,
    sim_save_result,
)

from .run import Run, Squad

comptime BOOT: Int = 0  # Before the first tick of a world
comptime TITLE: Int = 1
comptime PAUSE: Int = 2
comptime PLAY: Int = 3
comptime CONTINUE: UInt32 = 1  # RESUME in the pause menu
comptime NEW_GAME: UInt32 = 2  # SAVE in the pause menu
comptime QUIT: UInt32 = 3


@fieldwise_init
struct Menu(Movable):
    var screen: Int
    var toggle_held: Bool
    var saving: Bool
    var loading: Bool
    var heading: StaticString
    var focused: UInt32


def tick_menu(mut world: World, keys: InputActionMap) -> Bool:
    """Whether the game runs in this tick. It does not in the one that closes the menu."""
    if not sim_hud(world):
        return False
    var kept = world.take_resource[Menu]()
    var menu = kept.take() if kept else Menu(BOOT, False, False, False, "FPS INTEGRATION", 0)
    var toggle = keys.is_key_down(UInt32(ord("P")))
    var was = menu.screen
    if not world.resource[Run]():
        menu.screen = TITLE
    elif was == BOOT or was == TITLE:
        menu.screen = PLAY
    elif toggle and not menu.toggle_held:
        menu.screen = PLAY if was == PAUSE else PAUSE
        menu.heading = "PAUSED"
    menu.toggle_held = toggle

    if menu.saving and sim_save_result(world) != SaveResult.none:
        menu.saving = False
        menu.heading = StaticString("SAVED") if sim_save_result(world) == SaveResult.done else StaticString("SAVE FAILED")
        print("MENU", menu.heading, flush=True)
    if menu.loading:  # A game that loads brings a world without this menu.
        menu.loading = False
        menu.heading = "LOAD FAILED"
        print("MENU", menu.heading, flush=True)
    if menu.screen != PLAY:
        var chosen = _show(world, menu)
        if chosen == QUIT:
            sim_request_quit(world)
        elif menu.screen == PAUSE:
            if chosen == CONTINUE: menu.screen = PLAY
            if chosen == NEW_GAME:
                menu.saving = sim_save_game(world, "slot1")
                if not menu.saving:
                    menu.heading = "SAVE FAILED"
                    print("MENU", menu.heading, flush=True)
                var left = Squad(world).count
                var at = get_position(world, find_role(world, "player").value()).value()
                world.resource[Run]().value().get().report(at, left)
        elif chosen == CONTINUE:
            _ = sim_load_game(world, "slot1")  # Also False for a slot that has already failed.
            menu.loading = True
        elif chosen == NEW_GAME and sim_change_scene(world, "yard"):
            _ = world.insert_resource(Run())
    if menu.screen != was:
        scene_capture_pointer(world, menu.screen == PLAY)
        print("MENU", "title" if menu.screen == TITLE else "pause" if menu.screen == PAUSE else "play", flush=True)
    var runs = menu.screen == PLAY and was != PAUSE
    _ = world.insert_resource(menu^)
    return runs


def end_run(mut world: World, heading: StaticString):
    """Back to the title, which shows how the game ended."""
    _ = world.take_resource[Run]()
    world.resource_mut[Menu]().value().get().heading = heading
    print(heading, flush=True)


def _show(mut world: World, mut menu: Menu) -> UInt32:
    """Draws the buttons and returns the one chosen in this tick, or 0."""
    ref overlay = sim_hud(world).value()[]
    var canvas = HudCanvas.fit(overlay.width, overlay.height)
    var buttons: Array[HudButton, 3] = [
        HudButton(CONTINUE, canvas.place(HudAnchor.CENTER, 560.0, 110.0, 0.0, -140.0), True),
        HudButton(NEW_GAME, canvas.place(HudAnchor.CENTER, 560.0, 110.0), True),
        HudButton(QUIT, canvas.place(HudAnchor.CENTER, 560.0, 110.0, 0.0, 140.0), True),
    ]
    var chosen = overlay.choose(Span(buttons))
    if overlay.focus.focused != menu.focused:
        menu.focused = overlay.focus.focused
        print("MENU focus", menu.focused, flush=True)
    var list = HudDrawList(overlay.storage(), canvas.area)
    var pixel = canvas.px(6.0)
    draw_text_ascii(list, menu.heading, buttons[0].rect.x, canvas.px(230.0), pixel, rgba8(255, 200, 100))
    draw_button(list, buttons[0], "RESUME" if menu.screen == PAUSE else "CONTINUE", overlay.focus, pixel)
    draw_button(list, buttons[1], "SAVE" if menu.screen == PAUSE else "NEW GAME", overlay.focus, pixel)
    draw_button(list, buttons[2], "QUIT", overlay.focus, pixel)
    overlay.count = list.count
    return chosen
