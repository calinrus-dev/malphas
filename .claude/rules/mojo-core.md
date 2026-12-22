---
paths:
  - "packages/**"
  - "modules/**"
  - "runtime/**"
  - "sdk/capi/**"
---

# Mojo core

- Mojo 1.3.0 idioms are in `docs/MOJO_1_3_MIGRATION.md`. Look up the 1.3 documentation when unsure; older syntax often still parses and then fails under `--Werror`.
- `packages/` imports only what `LAYER_ALLOWED_DEPS` in `scripts/check_hygiene.py` permits. Solve a missing dependency in `modules/`, not by widening the table.
- `runtime/player/`, `modules/` and `packages/` never import `workbench`. Shared behavior moves down a layer.
- Values are destroyed after their last use, not at end of scope. When C keeps or uses a raw address, keep the owner alive past the call: store it in the world, or end with an explicit use of the owner. Test at `-O3`; `-O0` hides this.
- Never build a `Pointer` from address `0`. Use `Optional[Pointer[...]]` at C boundaries.
- Keep `unsafe_from_address`, `MutUntrackedOrigin` and raw `UInt64` addresses inside the storage layer. Public signatures return tracked `Span`, `Pointer` or handles.
- State layout contracts with `comptime assert`. `debug_assert` links C runtime symbols into the freestanding core, so do not add it here.
- Validate a handle's index, liveness and generation at lookup. Pointers and views into a slab expire at the next structural change.
- Reject `NaN` and `Inf` where external values enter: scene load, commands, SDK calls, animation keys and audio parameters. Do not repeat the check inside SIMD loops.
- Hot loops allocate nothing, make no virtual calls and keep `W = 8` tiles on 64-byte columns.

Check with `python3 scripts/check_standalone_packages.py`, then the subsystem suite from `CONTRIBUTING.md`.
