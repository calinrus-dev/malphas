## Summary

<!-- 1-3 sentences stating what changed and why. -->

## Verification

- [ ] `python3 scripts/verify_abi.py` passes (ABI layout & white-furnace unbiasedness checks).
- [ ] `pixi run test` passes (or N/A if docs/templates only).
- [ ] `runtime/workbench/` remains isolated from `runtime/player/entry_player.mojo` and core runtime modules.
- [ ] `git diff` pruned of unrelated edits, speculative guards, and dead code.

## Benchmarks / Radiometric Impact (if touching `ecs`, `rhi`, or `sirius`)

<!-- Paste concrete timing, memory, or furnace-bias numbers if applicable; otherwise write "N/A". -->
