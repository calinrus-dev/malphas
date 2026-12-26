"""Standalone Malphas Foley Package (`malphas_foley`, depends only on `math`).

Quick-start (no heap; the bank lives wherever its owner puts it):
    from foley import FoleyBank, FoleyKind
    var bank = FoleyBank(48000)
    _ = bank.start(bank.free_slot().value(), FoleyKind.footstep, intensity=0.6, seed=step_index)
    _ = bank.render_tile(0, signals)  # Slots 0 to 7, each 128 frames of a Span of 8 * 128 samples

A bank only synthesizes. The owner gives each mono signal its place, its distance and its room.
"""

from .bank import FOLEY_MAX_VOICES, FoleyBank
from .foley import FOLEY_CONTROL_FRAMES, FoleyKind, FoleyPatch, FoleyTile
