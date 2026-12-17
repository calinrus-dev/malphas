# Keep authored entity and mesh references stable across reloads

## Observed behavior

The template targets generation-zero entity handles. Sample documents also assume specific slots in the built-in mesh catalog. Recreating an entity or reordering a pack can invalidate those assumptions.

## Acceptance criteria

1. Save a cube and a sphere. Reverse their catalog order and reopen. Check that their shapes and system targets still match the authored document.
2. Delete and recreate the controlled sphere in a reused slot. Verify that the stale binding cannot silently control the replacement and that explicit rebinding survives a save and reload.

## Source references

- [`examples/project/systems/gameplay.mojo`](../../examples/project/systems/gameplay.mojo)
- [`runtime/workbench/mesh_sources.mojo`](../../runtime/workbench/mesh_sources.mojo)
- [`runtime/workbench/project.mojo`](../../runtime/workbench/project.mojo)
- [`tests/test_workbench_mesh_sources.mojo`](../../tests/test_workbench_mesh_sources.mojo)
