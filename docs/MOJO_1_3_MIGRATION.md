# Mojo 1.3.0 Migration Guide

This document records the migration of `stolas`, `phoenix`, and `malphas-engine` from Mojo `1.2.0` to stable **Mojo `1.3.0`** (MAX `26.8.0`).

## Toolchain and submodule order

Migration follows dependency order so every submodule compiles cleanly with `--Werror` before bumping its parent:

1. **`stolas`** (`3c0a368`, PR `#3`): `mojo = ">=1.3,<2.0"`, `ImmAnyOrigin`, `StringSpan`, explicit `from std.memory import OpaquePointer`.
2. **`phoenix`** (`1691919`, PR `#3`): `mojo = ">=1.3,<2.0"`, bumped `deps/stolas`, `ImmAnyOrigin`, `StringSpan`, lowercase `Ordering.*`, `std.memory` imports, `{imm, mut ...}` closure capture lists, and nullable C FFI pointer fixes.
3. **`malphas-engine`**: `mojo = ">=1.3,<2.0"`, bumped `deps/stolas` and `deps/phoenix`, `packages/`/`modules/`/`runtime/`/`sdk/`/`tests/` migrated, freestanding abort-I/O stripping enabled in `scripts/build_core.py` and `scripts/build_sdk.py`.

## Concrete breaking changes and deprecations resolved

| Mojo 1.3.0 change | Impact across ecosystem | Resolution |
| --- | --- | --- |
| New `guard` statement keyword | 2 local loop counters named `var guard` in `packages/ecs/{world_snapshot_val,world_storage}.mojo` | Renamed to `var steps`. |
| `ImmutAnyOrigin` deprecated | 1,247 occurrences (`malphas-engine` 864, `phoenix` 337, `stolas` 46) — breaks `mojo precompile --Werror` | Replaced with `ImmAnyOrigin`. |
| `StringSlice` deprecated | 38 occurrences — breaks `--Werror` | Replaced with `StringSpan`. |
| `Ordering.{RELAXED,ACQUIRE,RELEASE,...}` deprecated | Atomic ring/graph in `phoenix` | Replaced with lowercase `Ordering.{relaxed,acquire,release,acquire_release,sequential}`. |
| `OpaquePointer`, `MutOpaquePointer`, `ImmOpaquePointer` leaving prelude | Breaks `--Werror` across all 3 repos | Added explicit `from std.memory import ...`. |
| Legacy `capturing` nested functions removed | 3 nested helpers in `phoenix/src/phx_cli/{hw_transcode,async_transcode}.mojo` | Replaced with explicit `{imm, mut ...}` capture lists and `UntrackedOrigin` scratch pointers. |
| CPU `Pointer(unsafe_from_address=0)` now aborts unconditionally in all build modes | Caught real latent null-pointer constructions in `phoenix` (`physics_synth.mojo`, `strip_engine.mojo`, `pal.mojo`, `pal_audio.mojo`) and `malphas-engine` (`packages/ecs/world_snapshot_val.mojo`, `packages/ecs/world_snapshot.mojo`, `runtime/workbench/play_session.mojo`) | Guarded non-null pointer construction, used `Optional[Pointer[...]]` for nullable C FFI pointers, and used aligned non-dereferenced sentinels for 0-byte empty buffers. |
| Unconditional `std::os::os::_abort_report` pulls POSIX stdio (`write`/`fdopen`/`fflush`/`dup`/`close`) into freestanding `.o` / `.obj` | Failed `check_symbol_whitelist` in `scripts/build_sdk.py` and `scripts/build_core.py` (including Win64 MSVC and Android ARM64) | Added `strip_freestanding_abort_io()` in `scripts/build_core.py` (reused by `scripts/build_sdk.py`) to lower `_abort_report` to `@llvm.trap()`, preserving null-pointer traps with zero stdio or Mojo runtime dependencies. |

## Conventions for new Mojo 1.3.0 code

- Adopt `enum`, `union` + `match`/`case`, `guard`, and typed `except` clauses in **new** code (first reference implementation: `packages/input/replay.mojo`, tested via `pixi run test-replay`) instead of rewriting working code solely for syntax churn.
- Keep `Optional[Pointer[T, origin]]` for nullable pointers across C ABI boundaries; never pass `0` to `Pointer(unsafe_from_address=...)`.
- When diagnosing compile-time regressions in large packages, use Mojo 1.3.0's `--elaboration-stats` and `--parser-stats`.
- Remember `.mojoc` precompiled archives (`dist/packages/*.mojoc`) are pinned to the exact Mojo compiler version; regenerate them via `pixi run test-packages` whenever the compiler upgrades.
