# Fail explicit headless rendering when no frame was drawn

## Observed behavior

With no display and a missing shader directory, a request for four headless frames and a screenshot returned zero without producing an image.

## Acceptance criteria

1. Request four frames at 960 x 540 with the shipped Player. Require four completed draws and a readable RGB capture. Repeat with a nonexistent shader directory and require a nonzero exit and no capture.
2. Inject a draw failure and a failed screenshot write separately. Check diagnostics, cleanup and status. Re-run --headless-check and --check-player without a display.

## Source references

- [`pal/pal_posix.c`](../../pal/pal_posix.c)
- [`scripts/package_dist.py`](../../scripts/package_dist.py)
