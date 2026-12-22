---
description: Run the Malphas checks that match the current changes, narrowest first
argument-hint: "[quick | full]"
---

Changed files:

!`git status --short`

Run the checks for these paths, one at a time, and stop at the first failure.

1. Always: `python3 scripts/check_hygiene.py`, `python3 scripts/repo_footprint.py --check`, `python3 scripts/update_status_charts.py --check`.
2. Unless the argument is `quick`, add what the paths call for:
   - `pal/`, `runtime/abi/`, `sdk/`, `android/`: `python3 scripts/verify_abi.py --compile-pal`
   - `packages/`: `python3 scripts/check_standalone_packages.py`, then the matching suite in the `CONTRIBUTING.md` check table
   - `modules/`, `runtime/`: `pixi run test-mojo`, and `pixi run test-workbench` for `runtime/workbench/`
   - `shaders/`: `pixi run build-shaders`
   - `scripts/malphas_mcp.py`, `scripts/malphas_ctl.py`, `pal/pal_ai*`: `pixi run test-mcp`
3. If the argument is `full`: `pixi run --frozen test`, then `pixi run --frozen dist`.

The footprint check reads `git ls-files`, so new files count only once staged. If it reports drift, run `pixi run update-footprint` and include the result.

Report each command with its exit code. For a failure, quote the lines that identify it and name the cause. List the checks you skipped and why. Do not fix anything unless asked.

Argument: $ARGUMENTS
