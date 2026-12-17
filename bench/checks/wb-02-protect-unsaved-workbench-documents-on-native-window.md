# Protect unsaved Workbench documents on native window close

## Original behavior

The POSIX window loop can leave on a close request without running the Workbench document close decision. Periodic recovery and the close handshake require host integration.

## Acceptance criteria

The Linux host handles normal window close requests. Scheduling recovery records and offering them on restart remain open.

1. Edit a primitive and request close. Cancel must keep the window and edit. Save must persist the change and exit. Discard must leave the saved document untouched.
2. Simulate a failed write and an interruption during Play. Reopen from the recovery record and verify the last authored state, without publishing simulated positions.

## Source references

- [`pal/pal_posix.c`](../../pal/pal_posix.c)
- [`runtime/workbench/documents.mojo`](../../runtime/workbench/documents.mojo)
- [`runtime/workbench/window_close.mojo`](../../runtime/workbench/window_close.mojo)
- [`runtime/workbench/recovery.mojo`](../../runtime/workbench/recovery.mojo)
- [`tests/test_workbench_recovery.mojo`](../../tests/test_workbench_recovery.mojo)
