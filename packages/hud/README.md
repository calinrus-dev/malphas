# `malphas_hud` (`packages/hud`)

Standalone freestanding Mojo 1.3.0 in-game HUD layout and 2D quad-list library (depends only on `math`). Produces a bounded list of `HudQuad` primitives inside caller-owned memory with zero renderer or OS dependency.

## Quick Start

```mojo
from hud import HudAnchor, HudBarStyle, HudCanvas, HudDrawList, HudQuad, draw_bar, rgba8

var quads = List[HudQuad](length=1024, fill=HudQuad.EMPTY)
var canvas = HudCanvas.fit(1920.0, 1080.0)
var draw_list = HudDrawList(Span(quads), canvas.area)
draw_bar(
    draw_list,
    canvas.place(HudAnchor.BOTTOM_LEFT, 320.0, 24.0, 32.0, 32.0),
    health,
    HudBarStyle(rgba8(210, 48, 48)),
)
```

## Main Exports

- Draw list and primitives (`draw_list.mojo`): `HudQuad`, `HudDrawList`, `rgba8`, `mix_rgba8`, `HUD_SHAPE_RECT`, `HUD_SHAPE_DISC`, `HUD_SHAPE_DIAMOND`, `HUD_SHAPE_ARROW`, `HUD_SHAPE_GLYPH`, `verify_hud_layouts`.
- Layout (`layout.mojo`): `HudAnchor`, `HudRect`, `HudCanvas`.
- Buttons (`button.mojo`): `HudButton`, `HudInput`, `HudFocus`, `draw_button`. `HudFocus.update` takes the input of a tick and the list of buttons, and returns the ID of the chosen one.
- Widgets, markers and text (`widgets.mojo`, `marker.mojo`, `text.mojo`, `font.mojo`): `HudBarStyle`, `HudBlip`, `HudMinimap`, `draw_bar`, `draw_frame`, `draw_minimap`, `ease_bar_fill(..., dt_s)`, `HudMarker`, `project_world_marker`, `draw_world_marker`, `HudText`, `draw_text_ascii`, `measure_text_ascii`, `hud_glyph_advance`, `hud_glyph_bits`, `HUD_GLYPH_CELL`.

## Text

`pixel` is the size of a font pixel, and an em has 10 of them. Letters have proportional advances and digits a common one. Lines are 12 font pixels apart and a capital is 7 high. Size a panel with `measure_text_ascii`, which returns the widest line and the height from the first capital to the last baseline.

`draw_text_ascii` pushes one `HUD_SHAPE_GLYPH` quad per visible letter. Its rect is the cell of the letter in the font atlas, a square of `HUD_GLYPH_CELL` (14) font pixels centered on the advance and on the capitals, and its UVs span that cell. A renderer with the atlas `ui_atlas.mui` samples it there. One without it asks `HudQuad.covers`, which stretches the built-in 5x7 bits over the middle of the cell. The layout is the same in both cases.

## Test and Build

```bash
pixi run test-standalone
```

Verified at `-O0` and `-O3` with `--Werror` (`tests/test_hud_standalone.mojo`), and rendered in both Malphas Player and Workbench via `modules/hud_overlay/` (`samples/playable_slice/`).

## Limits

- `HudCanvas.fit` scales directly from framebuffer pixel dimensions; do not multiply `user_scale` by `dpi_scale`.
- Text covers printable ASCII and Latin-1 (`U+00A0..U+00FF`), read as UTF-8. Other characters are drawn as `?`.
- A Latin-1 letter takes the advance of an ASCII letter, so AE is as wide as W. There is no kerning.
- `HudCanvas.px` gives whole pixels, so an em grows in steps of 10 pixels.
- The focus follows the order of the list and skips disabled buttons. It does not move by position in a grid.
- `HudText` counts its capacity in bytes. A Latin-1 character takes two, and truncation never splits it.
- Engine tools and editor panels use `ui` (Stolas); `hud` is reserved for in-game overlays (`modules/sim_runtime/`, `modules/hud_overlay/`, `samples/`, and projects).
