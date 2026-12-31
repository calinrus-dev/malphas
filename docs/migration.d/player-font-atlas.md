## packages/hud: proportional text and glyph quads that span an atlas cell

The signatures of `draw_text_ascii`, `measure_text_ascii` and `draw_button` stay, but three results change. Projects that size a panel by the number of letters have to measure the text. Renderers that read `HUD_SHAPE_GLYPH` quads have to follow the new rect.

- Width: each letter has its own advance instead of 6 font pixels. W takes 8.6 and I takes 3.1.
- Line pitch: 12 font pixels instead of 9. One line is still 7 high.
- Rect of a `HUD_SHAPE_GLYPH` quad: the cell of the letter in the font atlas, a square of `HUD_GLYPH_CELL` (14) font pixels centered on the advance and on the capitals, instead of the 5 by 7 box of its ink. `HudQuad.covers` takes UVs of that cell.

Before:

```mojo
var width = 13.0 * 6.0 * pixel + 2.0 * pad  # RESPAWN START has 13 letters
```

After:

```mojo
var width = measure_text_ascii("RESPAWN START", pixel).x + 2.0 * pad
```

`hud_draw_frame` of `modules/hud_overlay` takes a third argument, the answer of `HudFont.prepare`: whether the frame can sample the font atlas.

Rebuild the host cores and every project library together. A library from before this change is refused with `Incompatible project module`.
