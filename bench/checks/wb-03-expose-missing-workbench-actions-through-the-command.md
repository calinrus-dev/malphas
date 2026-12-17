# Expose missing Workbench actions through the command bus

## Observed behavior

The palette can step a paused simulation, but sending play_step directly to the bridge returned unknown_or_malformed_tool. Hierarchy and arrangement controls also lack matching named commands.

## Acceptance criteria

1. Pause Play, send one step, and require exactly 1/60 s of simulation without resuming. Verify the same state through the palette and the bridge. Reject the operation in Edit.
2. Run grouping, reparenting, alignment and distribution on the same selection through both entry points. Compare scene queries, undo history and the result of a failed command.

## Source references

- [`runtime/workbench/ai_bridge.mojo`](../../runtime/workbench/ai_bridge.mojo)
- [`runtime/workbench/command_palette.mojo`](../../runtime/workbench/command_palette.mojo)
- [`runtime/workbench/commands.mojo`](../../runtime/workbench/commands.mojo)
- [`docs/WORKBENCH.md`](../../docs/WORKBENCH.md)
