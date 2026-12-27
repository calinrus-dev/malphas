# Synchronize every reader stage in the Mojo render graph

## Observed behavior

After a compute write, a compute read and a vertex read of one imported buffer, Mojo emits one barrier targeting compute only. The C compiler also covers the vertex shader and index input stages.

## Acceptance criteria

1. Use a 1024-byte imported buffer and three live passes for compute write, compute read and vertex read. Compare both compilers and require write visibility for compute, vertex shader and index input before the respective reads.
2. Replace the vertex read with a second compute read. Expect one write-to-read dependency with no redundant reader barrier. Append another compute write and require it to wait for the readers.

## Source references

- `packages/render_graph/graph.mojo` (retired; native graph lives in [`pal/vk_graph.c`](../../pal/vk_graph.c))
- [`pal/vk_graph.c`](../../pal/vk_graph.c)
- `tests/test_render_graph.mojo` (retired)
- [`tests/test_vk_alloc.c`](../../tests/test_vk_alloc.c)
