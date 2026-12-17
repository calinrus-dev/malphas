# Save documents outside the installed Linux resource directory

## Observed behavior

Without an explicit project, the packaged launcher changes to share/malphas. Saving went into that directory. Making it read-only caused command_failed even though the caller had a writable working directory.

## Acceptance criteria

1. Run the installed editor as an ordinary user from a writable directory with read-only application resources. Save a new document and check that it is outside the installation.
2. Replace the application directory, reopen the document and compare a second save byte for byte. Repeat with an explicit project and an unwritable destination.

## Source references

- [`scripts/package_dist.py`](../../scripts/package_dist.py)
- [`pal/pal_posix.c`](../../pal/pal_posix.c)
- [`runtime/workbench/documents.mojo`](../../runtime/workbench/documents.mojo)
