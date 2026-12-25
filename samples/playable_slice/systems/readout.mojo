"""HUD of the slice: beacons collected, stamina and where the player respawns."""

from ecs.world import EcsWorld
from hud import (
    HUD_SHAPE_DIAMOND, HudAnchor, HudBarStyle, HudCanvas, HudDrawList, HudRect, HudText, draw_bar, draw_text_ascii,
    mix_rgba8, rgba8,
)
from sim_runtime import sim_hud

comptime COLUMNS: Float32 = 13.0  # Characters in the longest line, RESPAWN START.
comptime PANEL: UInt32 = rgba8(10, 14, 24, 190)
comptime TEXT: UInt32 = rgba8(214, 226, 255)
comptime DIM: UInt32 = rgba8(70, 80, 104)
comptime AMBER: UInt32 = rgba8(255, 200, 100)
comptime GREEN: UInt32 = rgba8(120, 220, 110)


@fieldwise_init
struct Readout(Copyable, Movable):
    var collected: Int
    var beacons: Int
    var stamina: Float32
    var checkpoint: Bool
    var score_flash: Float32  # Both flashes run from 1 to 0.
    var respawn_flash: Float32
    var seconds: Float32


def draw_readout(mut world: EcsWorld, readout: Readout):
    var hud = sim_hud(world)
    if not hud:
        return
    ref overlay = hud.value()[]
    var canvas = HudCanvas.fit(overlay.width, overlay.height)
    var list = HudDrawList(Span(overlay.quads), canvas.area)
    var pixel = canvas.px(5.0)
    var pad = canvas.px(18.0)
    var line = canvas.px(56.0)
    var width = COLUMNS * 6.0 * pixel + 2.0 * pad
    var margin = canvas.px(36.0)

    var score = canvas.area.place(HudAnchor.TOP_LEFT, width, 2.0 * line + pad, margin, margin)
    var label = HudText("BEACONS ")
    label.append_int(readout.collected)
    label.append("/")
    label.append_int(readout.beacons)
    list.push(score, PANEL)
    draw_text_ascii(list, label.view(), score.x + pad, score.y + pad, pixel, mix_rgba8(TEXT, AMBER, readout.score_flash))
    var pip = canvas.px(40.0)
    for i in range(readout.beacons):
        var at = HudRect(score.x + pad + Float32(i) * (pip + pad), score.y + line + pad * 0.5, pip, pip)
        list.push(at, AMBER if i < readout.collected else DIM, HUD_SHAPE_DIAMOND)

    var status = canvas.area.place(HudAnchor.BOTTOM_LEFT, width, 3.0 * line + pad, margin, margin)
    list.push(status, PANEL)
    var respawn = StaticString("RESPAWN PAD") if readout.checkpoint else StaticString("RESPAWN START")
    var place = GREEN if readout.checkpoint else TEXT
    draw_text_ascii(list, respawn, status.x + pad, status.y + pad, pixel, mix_rgba8(place, AMBER, readout.respawn_flash))
    draw_text_ascii(list, "STAMINA", status.x + pad, status.y + pad + line, pixel, TEXT)
    var bar = HudRect(status.x + pad, status.y + 2.0 * line + pad * 0.5, status.w - 2.0 * pad, canvas.px(28.0))
    draw_bar(list, bar, readout.stamina, HudBarStyle(GREEN, canvas.px(4.0)), readout.seconds)
    overlay.count = list.count
