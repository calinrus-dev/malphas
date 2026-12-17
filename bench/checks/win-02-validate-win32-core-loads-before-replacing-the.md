# Validate Win32 core loads before replacing the active DLL

## Observed behavior

The Win32 loader unloads the active DLL before checking its replacement and can return success when the initialization export is missing. Startup and the frame loop ignore load results, and the loop discards tick and draw errors.

## Acceptance criteria

1. Run with --headless-render --max-frames 2 and a missing DLL, then a DLL without malphas_init. Both runs must exit nonzero before the first draw. A valid DLL returning -2 from tick must also stop before drawing.
2. Load a working core, offer a replacement whose reload returns -1, then tick twice. Require two calls to the original core with its world preserved. A subsequent valid replacement must take over exactly once.

## Source references

- [`pal/pal_win32.c`](../../pal/pal_win32.c)
- [`pal/malphas_abi.h`](../../pal/malphas_abi.h)
