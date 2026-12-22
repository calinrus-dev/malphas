---
paths:
  - "shaders/**"
  - "packages/sirius/**"
  - "pal/vk_*"
  - "packages/render_graph/**"
---

# Sirius GI, shaders and Vulkan

- `LightGuideCell` and `SiriusReservoir` are 32 bytes, `LightGuideBucket128` is 128. A layout change touches Slang, C and Mojo in one diff, with a size assertion on each side that can express one.
- The spatial key is invertible, with bit 0 set and true `floor()` for negative coordinates. Test keys across the origin and at the quantization limits, and compare the CPU and shader encoders on the same inputs.
- Every sampling change states its PDF and keeps the estimator unbiased, or names the bias it accepts. Check the white furnace: below `0.001%` for stratified Hammersley, `0.01%` for R2.
- `SPEC_SIRIUS_GUIDING = 0` stays identical to the unguided path.
- Test Tier-1 ray query and Tier-0 SDF separately (`MALPHAS_DISABLE_RT=1`). A gain in one tier does not carry over. Thin walls below the `0.125 m` clipmap cell are a known limit; report them as such.
- Guard shader divisions, `normalize`, `sqrt` and `log` where the input can degenerate. One `NaN` written to a history buffer persists across frames.
- Each pass declares its reads and writes in the graph. Avoid hand-placed barriers beside it. Resources retired by resize or reload wait for every frame in flight.
- Check validation layers with `VK_LAYER_VALIDATE_SYNC=1` and run once on Lavapipe. A clean run on one driver does not establish correct synchronization.
- Quality claims cite `bench/run_golden_master.py`: scene, tier, frames, PSNR and energy ratio. Report regressions in any scene beside the aggregate.
