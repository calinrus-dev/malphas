# Skip disabled Sirius GI passes and validate selected pipelines

## Observed behavior

With Sirius GI disabled, a command recorder still captured a guide dispatch and five half-resolution dispatches. Simulating a missing disabled ReSTIR variant recorded a null pipeline bind because the guard checks the enabled variant.

## Acceptance criteria

1. With a 1920 × 1080 frame, 960 × 540 GI buffers, 12 instances, no dirty objects and no SDF work, toggle GI on, off and on. Expect one guide dispatch and five 120 × 68 dispatches on each enabled frame, zero GI dispatches while disabled and cleared history on reactivation.
2. Force creation of the disabled ReSTIR variant to fail, then repeat with the enabled variant missing. Require zero null binds in both cases and an explicit error or documented fallback when a required pipeline is unavailable.

## Source references

- [`pal/vk_sirius.c`](../../pal/vk_sirius.c)
- [`pal/vk_renderer.c`](../../pal/vk_renderer.c)
- [`runtime/workbench/commands.mojo`](../../runtime/workbench/commands.mojo)
- [`shaders/visibility_resolve.slang`](../../shaders/visibility_resolve.slang)
