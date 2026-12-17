# Launch the native macOS editor and Player libraries

## Observed behavior

The Darwin builder emits libmalphas_core.dylib for both entry points. The Pixi run tasks explicitly pass libmalphas_core.so, overriding the native default in the POSIX host.

## Acceptance criteria

1. From a clean Apple Silicon build with no .so aliases, run pixi run run-editor and pixi run run-player with a two-frame limit. Verify each loads libmalphas_core.dylib from its respective host-editor or host-player directory and completes two frames.
2. Repeat on Linux with no .dylib files. Require the editor and Player to open their own libmalphas_core.so and complete two frames each.

## Source references

- [`pixi.toml`](../../pixi.toml)
- [`scripts/build_core.py`](../../scripts/build_core.py)
- [`pal/pal_posix.c`](../../pal/pal_posix.c)
- [`scripts/project_editor.py`](../../scripts/project_editor.py)
