# Define the saved revision contract across undo and redo

## Observed behavior

After saving intermediate tint and light edits, undoing both changed nine of 3,912 bytes. Eight were the checksum and the remaining byte belonged to the snapshot epoch.

## Acceptance criteria

1. Set entity 21 to #800AFF and light 22 to intensity 35.5 in Sanctum. Save after each operation, undo twice and redo twice. Check the property values and saved state at every step.
2. Reopen each saved document in a fresh process. An immediate save without edits must reproduce the input bytes. A new edit after undo must discard the redo path.

## Source references

- [`runtime/workbench/history.mojo`](../../runtime/workbench/history.mojo)
- [`runtime/workbench/play_session.mojo`](../../runtime/workbench/play_session.mojo)
- [`packages/ecs/world_snapshot.mojo`](../../packages/ecs/world_snapshot.mojo)
- [`tests/test_workbench_documents.mojo`](../../tests/test_workbench_documents.mojo)
