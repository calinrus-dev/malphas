# Require a complete Win64 Player archive in CI

## Observed behavior

The Windows packaging job reported a passing 304 KiB ZIP with core=False and shaders=0. It checks hashes for files already in the archive and runs a host check that exits before loading the Player DLL.

## Acceptance criteria

1. Remove malphas_core.dll, visibility_resolve.frag.spv and showcase.mpak one at a time from otherwise complete staging inputs. Each run of python3 scripts/package_dist.py --win64-zip must fail and name the missing file.
2. Extract a complete ZIP outside the build tree. Run run-player.bat --headless-render --width 1280 --height 720 --max-frames 3 --screenshot frame.ppm and require exit code 0 and a readable, nonuniform 1280 × 720 image.

## Source references

- [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)
- [`scripts/package_dist.py`](../../scripts/package_dist.py)
- [`scripts/build_shaders.py`](../../scripts/build_shaders.py)
- [`pal/pal_win32.c`](../../pal/pal_win32.c)
