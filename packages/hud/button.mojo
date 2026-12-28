"""Buttons that the pointer, the keyboard and a gamepad choose, with one focus for the three."""

from std.math import fma
from .draw_list import HudDrawList, rgba8
from .layout import HudRect
from .text import draw_text_ascii, measure_text_ascii
from .widgets import draw_frame

comptime _FILL: UInt32 = rgba8(36, 44, 66, 230)
comptime _HOVER: UInt32 = rgba8(58, 72, 108, 240)
comptime _PRESSED: UInt32 = rgba8(22, 28, 44, 250)
comptime _DISABLED: UInt32 = rgba8(24, 26, 32, 160)
comptime _TEXT: UInt32 = rgba8(214, 226, 255)
comptime _FOCUS: UInt32 = rgba8(255, 200, 100)


@fieldwise_init
struct HudInput(TrivialRegisterPassable):
    """What one tick brings to the buttons, in pixels of the HUD."""

    var x: Float32
    var y: Float32
    var over_hud: Bool  # The pointer is free and inside the HUD
    var moved: Bool
    var pressed: Bool  # Edges of the left button since the last tick, and whether it is down now
    var released: Bool
    var held: Bool
    var step: Int  # -1 for the previous button, 1 for the next one
    var accept: Bool


@fieldwise_init
struct HudButton(TrivialRegisterPassable):
    var id: UInt32  # Not 0, and unique in its list
    var rect: HudRect
    var enabled: Bool


@fieldwise_init
struct HudFocus(TrivialRegisterPassable):
    """The buttons that have the focus, the pointer and the press, or 0."""

    var focused: UInt32
    var hovered: UInt32
    var pressed: UInt32
    var live: Bool  # A list was updated in this tick

    comptime NONE: Self = Self(0, 0, 0, False)

    def update(mut self, input: HudInput, buttons: Span[HudButton, _]) -> UInt32:
        """Moves the focus and returns the button chosen in this tick, or 0.

        Of buttons that overlap, the pointer takes the last one, which is drawn on top. A list whose focus is new chooses
        nothing, so the press that opens a menu does not choose in it.
        """
        self.live = True
        self.hovered = 0
        var first = UInt32(0)
        var at = -1
        for i in range(len(buttons)):
            var button = buttons[i]
            if not button.enabled:
                continue
            if first == 0:
                first = button.id
            if button.id == self.focused:
                at = i
            if input.over_hud and button.rect.contains(input.x, input.y):
                self.hovered = button.id
        if at < 0:
            self.focused = first
            self.pressed = 0
            return 0

        if input.step != 0:
            at = (at + input.step) % len(buttons)
            while not buttons[at].enabled:
                at = (at + input.step) % len(buttons)
            self.focused = buttons[at].id
        if self.hovered != 0 and (input.moved or input.pressed):
            self.focused = self.hovered
        var chosen = self.focused if input.accept else UInt32(0)
        if input.released and self.pressed != 0:
            if self.hovered == self.pressed:
                chosen = self.pressed
            self.pressed = 0
        if input.pressed:
            if input.held:
                self.pressed = self.hovered
            elif self.hovered != 0:  # The whole click fell between two ticks.
                chosen = self.hovered
        return chosen


def draw_button(mut list: HudDrawList, button: HudButton, label: StringSpan, focus: HudFocus, pixel: Float32):
    """Draws the fill, the frame of the focus and the centered label: up to 5 quads and one per letter.

    `pixel` is the size of a font pixel and the width of the frame.
    """
    var fill = _FILL
    if not button.enabled:
        fill = _DISABLED
    elif focus.hovered == button.id:
        fill = _PRESSED if focus.pressed == button.id else _HOVER
    var rect = button.rect
    list.push(rect, fill)
    if focus.focused == button.id:
        draw_frame(list, rect, pixel, _FOCUS)
    var size = measure_text_ascii(label, pixel)
    var x = fma(rect.w - size.x, 0.5, rect.x)
    draw_text_ascii(list, label, x, fma(rect.h - size.y, 0.5, rect.y), pixel, _TEXT)
