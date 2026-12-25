+++
id = "mojo-freestanding-layers"
title = "Mojo freestanding core and strict layer isolation"
kind = "invariant"
tags = [
    "mojo",
    "freestanding",
    "layers",
    "workbench",
]
paths = [
    "packages",
    "modules",
    "runtime",
]
created = "2026-12-21T18:31:38Z"
updated = "2026-12-21T18:31:38Z"
+++

Mojo 1.3.0+ freestanding core (`packages/` -> `modules/` -> `runtime/`). Zero Python interop, zero OS stdlib I/O, zero `external_call`, zero coroutine `parallelize` inside core; route host calls through PAL tables. All 16 standalone packages must pass `python3 scripts/check_standalone_packages.py`. `runtime/workbench/` must never be imported by `packages/`, `modules/`, or `runtime/player/`.
