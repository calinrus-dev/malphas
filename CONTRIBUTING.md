# Contributing to Malphas Engine

## Scope & Maintainer Rules

1. **Minimal Diffs:** Restrict every Pull Request strictly to a single well-defined objective. Do not bundle unrelated refactors, cosmetic rewrites, speculative defensive branches, or verbose comment blocks.
2. **Search Before Opening Work:** Check existing issues and pull requests (`gh pr list --state all`) before starting duplicate work.
3. **Standalone Modularity, Data-Oriented & ABI Contracts:**
   - No OOP class hierarchies or heap pointer-chasing in hot paths.
   - Respect the standalone library boundaries and unidirectional dependency graph in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md): `math`, `vfs`, and `ui` have zero internal dependencies; `ecs` and `sirius` depend only on `math`.
   - Respect all C ABI invariants: `<stdint.h>` fixed-width types in `pal/*.h`, `alignas(64)` shared tables (`MalphasHostTable = 64 B`, `MalphasHostIoTable = 32 B`, `MalphasFrameState = 192 B`), $\le 4$ integer/pointer scalar arguments across C ABI functions, and 64B-aligned planar SoA (`W = 8`) in `src/ecs/`.
   - Never import `src/editor/` from runtime modules (`abi`, `math`, `vfs`, `ui`, `ecs`, `sirius`, `rhi`, `entry_player.mojo`).
4. **Naming:** Follow [`docs/NAMING_GUIDE.md`](docs/NAMING_GUIDE.md). No internal version labels, versioned file or identifier suffixes, or devlog milestone labels in code, comments, commit-facing docs, or tests. Runtime code is Mojo (`src/`) and C11 (`pal/`) only — no Python.

## Testing & Verification Gates

Keep tests compact and output-oriented (target public contracts and observable math/memory outputs, never duplicated internal pipelines):

1. **Static Hygiene & Layering Gate:** `python3 scripts/check_hygiene.py` must pass (`<= 800` L target / `850` hard cap, strict unidirectional imports, freestanding core, local doc links, canonical naming with no internal versions).
2. **ABI, PAL & Radiometric Gate:** `python3 scripts/verify_abi.py --compile-pal` must pass (`_Static_assert` C11/Mojo layout parity, Linux Wayland+XCB & Win32 PAL compilation with `-Werror` / `/WX`, 16-thread ASan/UBSan `test_pal_stress`, and Sirius white-furnace check).
3. **Standalone Isolated Compilation Gate:** `python3 scripts/check_standalone_crates.py` must pass `5/5` isolated Mojo library builds (`math`, `vfs`, `ui`, `sirius`, `ecs`).
4. **Sirius Radiometric Unbiasedness Gate:** Any change touching `src/sirius/` or `shaders/sirius_guide.slang` must verify `< 0.001%` stratified Hammersley and `< 0.01%` R2 relative white-furnace bias, exact spherical PDF normalization ($\int_{S^2} p(\omega)\,d\omega = 1$), `0` `NaN`/`Inf` outputs, lossless invertible spatial-key parity, and identical `SPEC_SIRIUS_GUIDING = 0` behavior.
5. **Full Mojo Test Suite:** `pixi run test` must pass with zero warnings.

## Licensing

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in Malphas Engine is dual-licensed under `MIT OR Apache-2.0` ([LICENSE-MIT](LICENSE-MIT) and [LICENSE-APACHE](LICENSE-APACHE)), without additional terms or conditions.
