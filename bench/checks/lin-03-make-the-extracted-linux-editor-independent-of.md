# Make the extracted Linux editor independent of the build tree

## Observed behavior

The editor loaded libKGENCompilerRTShared.so from an absolute Pixi RPATH. With the build tree hidden it exited 1. Player in the same verified archive drew eight frames.

## Acceptance criteria

1. Inspect NEEDED and RPATH entries. In an isolated environment with the compiler installation absent, run the packaged editor and Player for eight 1280 x 720 frames. Require valid captures from both.
2. Open an authored document, change a transform, save and reopen from a separate process. Repeat with a path containing spaces and confirm the standalone SDK still has no build-tree dependency.

## Source references

- [`scripts/build_core.py`](../../scripts/build_core.py)
- [`scripts/package_dist.py`](../../scripts/package_dist.py)
- [`pal/pal_posix.c`](../../pal/pal_posix.c)
