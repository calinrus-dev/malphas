# Contributing to Malphas Engine

## Scope & Maintainer Rules

1. **Minimal Diffs:** Restrict every Pull Request strictly to a single well-defined objective. Do not bundle unrelated refactors, cosmetic rewrites, speculative defensive branches, or verbose comment blocks.
2. **Search Before Opening Work:** Check existing issues and pull requests (`gh pr list --state all`) before starting duplicate work.
3. **Standalone Modularity, Data-Oriented & ABI Contracts:**
   - No OOP class hierarchies or heap pointer-chasing in hot paths.
   - For Player lifecycle changes, run the Linux C consumer from CI against the built shared library and check outstanding host pages after shutdown.
   - Respect the standalone library boundaries and unidirectional dependency graph in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md): `math`, `vfs`, `input`, external `deps/stolas/ui`, and external `deps/phoenix/phx_audio` have zero internal dependencies; `ecs`, `sirius`, and `physics` depend only on `math`.
   - For Android host changes, exercise missing Player exports and failed ticks. Run `python3 scripts/build_android_pal.py --api 31 --require-ndk` with and without the ARM64 core.
   - Respect all C ABI invariants: `<stdint.h>` fixed-width types in `pal/*.h`, `alignas(64)` shared tables (`MalphasHostTable = 64 B`, `MalphasHostIoTable = 32 B`, `MalphasAudioTable = 64 B`, `MalphasFrameState = 192 B`, `MalphasGpuTelemetry = 128 B`), $\le 4$ integer/pointer scalar arguments across C ABI functions, and 64B-aligned planar SoA (`W = 8`) in `packages/ecs/`.
   - For SDK memory changes, test caller-owned and internally allocated worlds. Verify ECS view lifetimes and partial queries against the public headers.
   - For the Linux SDK archive, use `pixi run package-sdk` on x86-64-v3 with pkg-config, readelf and rustc. See [SDK examples](sdk/README.md).
   - Never import `runtime/workbench/` from runtime modules (`abi`, `math`, `vfs`, `input`, `audio`, `ui`, `phx_audio`, `ecs`, `sirius`, `physics`, `rhi`, `entry_player.mojo`).
   - For Player packaging, run `pixi run dist`. Check that the extracted POSIX launcher succeeds with `--check-player` and fails when given a missing core.
4. **Naming:** Follow [`docs/NAMING_GUIDE.md`](docs/NAMING_GUIDE.md). No internal version labels, versioned file or identifier suffixes, or devlog milestone labels in code, comments, commit-facing docs, or tests. Runtime code is Mojo (`src/`) and C11 (`pal/`) only — no Python.
5. **Documentation Parity (Mandatory):** Update `README.md`, `docs/ARCHITECTURE.md`, `docs/ROADMAP.md`, `docs/NAMING_GUIDE.md`, `docs/ENGINEERING_STANDARDS.md`, `AGENTS.md`, `CONTRIBUTING.md`, and relevant `bench/*.md` reports in the same PR whenever modules, shaders, ABI structs, submodules, or gates change.

## Testing & Verification Gates

For Android graphics, run `python3 -m unittest discover -s tests -p test_android_spirv.py` and follow the [device verification notes](bench/ANDROID.md).

Keep tests compact and output-oriented (target public contracts and observable math/memory outputs, never duplicated internal pipelines):

Run `pixi run test-bench` for GPU report changes. It exercises PAL log fixtures without a GPU. For hardware measurements run `pixi run bench-gpu --headless` on a Vulkan host and record the actual target.

1. **Static Hygiene & Layering Gate:** `python3 scripts/check_hygiene.py` must pass (`<= 800` L target / `850` hard cap, strict unidirectional imports, freestanding core, local doc links, canonical naming with no internal versions).
2. **ABI, PAL & Radiometric Gate:** `python3 scripts/verify_abi.py --compile-pal` must pass (`_Static_assert` C11/Mojo layout parity, Linux Wayland+XCB & Win32 Vulkan 1.3 PAL compilation with `-Werror` / `/WX`, 16-thread ASan/UBSan `test_pal_stress`, async `io_uring`/Overlapped `test_pal_stream`, BC7/KTX2 `vk_mesh` parser gates, and Sirius white-furnace check).
3. **Standalone Isolated Compilation Gate:** `python3 scripts/check_standalone_packages.py` must pass `10/10` isolated Mojo package builds (`math`, `vfs`, `input`, `ui`, `phx_audio`, `sirius`, `ecs`, `physics`, `animation`, `render_graph`).
4. **Sirius Radiometric Unbiasedness Gate:** Any change touching `packages/sirius/` or `shaders/sirius_*.slang` must verify `< 0.001%` stratified Hammersley and `< 0.01%` R2 relative white-furnace bias, exact spherical PDF normalization ($\int_{S^2} p(\omega)\,d\omega = 1$), `0` `NaN`/`Inf` outputs, lossless invertible spatial-key parity, and identical `SPEC_SIRIUS_GUIDING = 0` behavior.
5. **Full Mojo Test Suite & Packaging:** `pixi run test` and `pixi run dist` must pass with zero warnings (`0` editor symbols/bytes in player binaries and zstd shipping bundles).
6. **Shader validation.** For Slang changes, run `pixi run build-shaders` with `spirv-val` available. Check both the compiler diagnostics and the validator result.

For skeletal import changes, extend the multi-clip fixture in `scripts/malphas_baker.py` and run `pixi run test-baker`. Check the emitted archive and the error path for a later invalid channel.

## Licensing

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in Malphas Engine is dual-licensed under `MIT OR Apache-2.0` ([LICENSE-MIT](LICENSE-MIT) and [LICENSE-APACHE](LICENSE-APACHE)), without additional terms or conditions.
