# Emit every barrier in a compiled Vulkan graph pass

## Observed behavior

A transfer pass with 17 imported images compiled to 17 layout transitions, but an intercepted command received only 16. The emitter has separate 16-entry arrays for image and memory barriers and silently skips overflow.

## Acceptance criteria

1. Create transfer-destination passes with 15, 16, 17 and 64 distinct imported images initially in UNDEFINED layout. Collect all dependency calls and require each image exactly once with its declared mip count and TRANSFER_DST_OPTIMAL layout.
2. Write 17 distinct buffers in a compute pass and read all 17 in the next pass. Compare the emitted memory barrier scopes with the compiled plan across the batch boundary.

## Source references

- [`pal/vk_graph.c`](../../pal/vk_graph.c)
- [`pal/vk_graph.h`](../../pal/vk_graph.h)
- [`pal/vk_renderer.c`](../../pal/vk_renderer.c)
- [`tests/test_vk_alloc.c`](../../tests/test_vk_alloc.c)
