# Invalidate stale Mojo render graph compilation state

## Observed behavior

Adding a back edge to a compiled three-pass graph leaves compiled set to 1. Recompilation returns -3 for the cycle while reporting zero live passes and one stale barrier.

## Acceptance criteria

1. Compile a live compute writer followed by compute and vertex readers, then add an edge from the vertex reader back to the writer. Require compiled = 0 immediately, return code -3 on compile and zero live-pass and barrier counts after failure.
2. Reset the graph and rebuild the three passes without the back edge. Require return code 0, compiled = 1 and three live passes. Recompile unchanged and verify the same barrier scopes and counts.

## Source references

- [`packages/render_graph/graph.mojo`](../../packages/render_graph/graph.mojo)
- [`tests/test_render_graph.mojo`](../../tests/test_render_graph.mojo)
- [`tests/test_render_graph_standalone.mojo`](../../tests/test_render_graph_standalone.mojo)
