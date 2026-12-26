# Retire unconsumed ECS and Workbench modules

Removed four Mojo modules that had zero consumers outside unit tests:

- `runtime/workbench/splines.mojo`
- `runtime/workbench/viewport_split.mojo`
- `packages/ecs/signals.mojo`
- `packages/ecs/reflect_ui.mojo`

Their corresponding test files (`tests/test_workbench_splines_viewports.mojo`,
`tests/test_ecs_signals.mojo`, and `tests/test_ecs_reflect_ui.mojo`) were also
removed. Replace typed signal queues with ECS event channels (`EventWriter` /
`EventReader`), and retrieve any historical code from Git history if needed.
