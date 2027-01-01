"""Title, pause and controls menus, also after a win or a death. Prints a line at each change."""

from ecs import World
from hud import HudAnchor, HudButton, HudCanvas, HudDrawList, HudText, draw_button, draw_text_ascii, rgba8
from input import InputActionMap
from scene.scene_state import scene_capture_pointer
from sim_runtime import (
    SaveResult, find_role, get_position, sim_change_scene, sim_hud, sim_load_game, sim_request_quit, sim_save_game,
    sim_save_result,
)

from .controls import ACTION_PAUSE, ACTION_RESTART, ROWS, Bound, take_bound
from .run import Run, Squad

comptime BOOT: Int = 0  # Before the first tick of a world
comptime TITLE: Int = 1
comptime PAUSE: Int = 2
comptime PLAY: Int = 3
comptime CONTROLS: Int = 4
comptime CONTINUE: UInt32 = 1  # RESUME in the pause menu
comptime NEW_GAME: UInt32 = 2  # SAVE in the pause menu
comptime OPEN_CONTROLS: UInt32 = 3
comptime QUIT: UInt32 = 4
comptime FIRST_ROW: UInt32 = 5  # Of the controls
comptime BACK: UInt32 = FIRST_ROW + UInt32(ROWS)
comptime GAME_NAME: StaticString = "FPS INTEGRATION"


@fieldwise_init
struct Menu(Movable):
    var screen: Int
    var back: Int  # Where the controls return to
    var saving: Bool
    var loading: Bool
    var heading: StaticString
    var focused: UInt32


def tick_menu(mut world: World, keys: InputActionMap) -> Bool:
    """Whether the game runs in this tick. It does not in the one that closes the menu."""
    if not sim_hud(world):
        return False
    var kept = world.take_resource[Menu]()
    var menu = kept.take() if kept else Menu(BOOT, TITLE, False, False, GAME_NAME, 0)
    var bound = take_bound(world)
    var was = menu.screen
    if was == PLAY and keys.action_just_pressed(ACTION_RESTART) and Bool(world.resource[Run]()):
        _ = world.take_resource[Run]()
        menu.heading = GAME_NAME
    if was == CONTROLS:
        pass
    elif not world.resource[Run]():
        menu.screen = TITLE
    elif was == BOOT or was == TITLE:
        menu.screen = PLAY
    elif keys.action_just_pressed(ACTION_PAUSE):
        menu.screen = PLAY if was == PAUSE else PAUSE
        menu.heading = "PAUSED"

    if menu.saving and sim_save_result(world) != SaveResult.none:
        menu.saving = False
        menu.heading = StaticString("SAVED") if sim_save_result(world) == SaveResult.done else StaticString("SAVE FAILED")
        print("MENU", menu.heading, flush=True)
    if menu.loading:  # A game that loads brings a world without this menu.
        menu.loading = False
        menu.heading = "LOAD FAILED"
        print("MENU", menu.heading, flush=True)
    if menu.screen != PLAY:
        var chosen = _show(world, menu, bound)
        if menu.screen == CONTROLS:
            if bound.waiting >= 0: bound.listen(world, keys)
            elif chosen == BACK: menu.screen = menu.back
            elif chosen != 0: bound.wait_for(world, Int(chosen - FIRST_ROW))
        elif chosen == QUIT:
            sim_request_quit(world)
        elif chosen == OPEN_CONTROLS:
            menu.back = menu.screen
            menu.screen = CONTROLS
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
        var names: Array[StaticString, 5] = ["", "title", "pause", "play", "controls"]
        print("MENU", names[menu.screen], flush=True)
    var runs = menu.screen == PLAY and was != PAUSE
    _ = world.insert_resource(menu^)
    _ = world.insert_resource(bound^)
    return runs


def end_run(mut world: World, heading: StaticString):
    """Back to the title, which shows how the game ended."""
    _ = world.take_resource[Run]()
    world.resource_mut[Menu]().value().get().heading = heading
    print(heading, flush=True)


def _label(screen: Int, row: Int, bound: Bound) -> HudText[32]:
    if screen == CONTROLS:
        return bound.label(row) if row < ROWS else HudText[32]("BACK")
    var names: Array[StaticString, 4] = ["CONTINUE", "NEW GAME", "CONTROLS", "QUIT"]
    if screen == PAUSE:
        names[0] = "RESUME"
        names[1] = "SAVE"
    return HudText[32](names[row])


def _show(mut world: World, mut menu: Menu, bound: Bound) -> UInt32:
    """Draws the buttons and returns the one chosen in this tick, or 0."""
    ref overlay = sim_hud(world).value()[]
    var canvas = HudCanvas.fit(overlay.width, overlay.height)
    var first = FIRST_ROW if menu.screen == CONTROLS else CONTINUE
    var buttons = Array[HudButton, 4](fill=HudButton(0, canvas.area, True))
    for i in range(4):
        var place = canvas.place(HudAnchor.CENTER, 760.0, 110.0, 0.0, Float32(i) * 140.0 - 210.0)
        buttons[i] = HudButton(first + UInt32(i), place, True)
    var chosen = overlay.choose(Span(buttons))
    if overlay.focus.focused != menu.focused:
        menu.focused = overlay.focus.focused
        print("MENU focus", menu.focused, flush=True)
    var list = HudDrawList(overlay.storage(), canvas.area)
    var pixel = canvas.px(6.0)
    var heading = StaticString("CONTROLS") if menu.screen == CONTROLS else menu.heading
    draw_text_ascii(list, heading, buttons[0].rect.x, canvas.px(170.0), pixel, rgba8(255, 200, 100))
    for i in range(4):
        var label = _label(menu.screen, i, bound)
        draw_button(list, buttons[i], label.view(), overlay.focus, pixel)
    overlay.count = list.count
    return chosen
