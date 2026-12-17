# Contributing to Malphas Engine

## Scope & Maintainer Rules

1. **Minimal Diffs:** Restrict every Pull Request strictly to a single well-defined objective. Do not bundle unrelated refactors, cosmetic rewrites, speculative defensive branches, or verbose comment blocks.
2. **Search Before Opening Work:** Check existing issues and pull requests (`gh pr list --state all`) before starting duplicate work.
3. **Standalone Modularity, Data-Oriented & ABI Contracts:**
   - No OOP class hierarchies or heap pointer-chasing in hot paths.
   - Respect the standalone library boundaries and unidirectional dependency graph in [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md): `math`, `vfs`, `input`, external `deps/stolas/ui`, and external `deps/phoenix/phx_audio` have zero internal dependencies; `ecs`, `sirius`, and `physics` depend only on `math`.
   - Respect all C ABI invariants: `<stdint.h>` fixed-width types in `pal/*.h`, `alignas(64)` shared tables (`MalphasHostTable = 64 B`, `MalphasHostIoTable = 32 B`, `MalphasAudioTable = 64 B`, `MalphasFrameState = 192 B`, `MalphasGpuTelemetry = 128 B`), $\le 4$ integer/pointer scalar arguments across C ABI functions, and 64B-aligned planar SoA (`W = 8`) in `packages/ecs/`.
   - Never import `runtime/workbench/` from runtime modules (`abi`, `math`, `vfs`, `input`, `audio`, `ui`, `phx_audio`, `ecs`, `sirius`, `physics`, `rhi`, `entry_player.mojo`).
4. **Naming:** Follow [`docs/NAMING_GUIDE.md`](docs/NAMING_GUIDE.md). No internal version labels, versioned file or identifier suffixes, or devlog milestone labels in code, comments, commit-facing docs, or tests. Runtime code is Mojo (`src/`) and C11 (`pal/`) only — no Python.
5. **Documentation:** Update the affected user instructions, contracts or benchmark reports in the same PR. Keep implementation history in Git. Link the relevant [verification procedures](docs/ENGINEERING_STANDARDS.md) when needed.

## Testing & Verification Gates

### Reproduce the environment

Start with the [Quick Start](README.md#quick-start) on Linux x86-64. Initialize submodules recursively. Use the committed lockfile and record the versions for the exact checkout used in the review.

```bash
git rev-parse HEAD
git submodule status --recursive
pixi install --locked
pixi run --frozen mojo --version
```

### Pick a focused check

Run the smallest reproducer first. Capture the old behavior and the same output after the change. The [Pixi task definitions](pixi.toml) are the command reference.

| Area touched | First check | Evidence to keep |
| --- | --- | --- |
| Documentation, paths or module boundaries | `pixi run test-hygiene` | Check links, anchors and example commands from their documented working directories. The script checks a subset of Markdown paths. |
| Importer or archive reader | `pixi run test-baker` | Keep source and output counts. Check failure paths with an existing valid output. |
| Standalone Mojo packages | `pixi run test-standalone` then `pixi run test-packages` | Check isolated imports, the compiled packages and the external consumer. |
| SDK or C ABI | `pixi run test-abi`, `pixi run test-sdk` and `pixi run package-sdk` | Record header and library versions, extracted examples and which language paths ran. |
| Project generation or system loading | `pixi run test-project` and `pixi run test-project-systems` | Record generated paths and behavior after a failed rebuild. |
| Editor or simulation | `pixi run test-workbench` and `pixi run test-mojo` | Compare state before Play and after Stop. Check a save and reopen separately for persisted state. |
| Render graph or shaders | `pixi run test-render-graph` and `pixi run build-shaders` | Record which compiler and validator ran. Check the GPU path separately on a supported device. |
| Benchmark harness | `pixi run test-bench` | Keep fixture changes separate from measured results. Follow the [benchmark protocol](bench/README.md). |

### Full verification

Run `pixi run --frozen test` and then `pixi run --frozen dist`. They share generated paths. The test aggregate covers the task list in the manifest. Packaging, native runners and device checks establish separate results.

Check the [workflow](.github/workflows/ci.yml) for the actual jobs. The Linux build also packages the SDK, links the Android host with the NDK, inspects Player symbols and runs the restart fixture. Windows and macOS compile their native hosts on their own runners. A passing local build cannot establish the status of those jobs.

In the PR, link results for the latest head. State what ran, what was skipped and what still requires hardware. Distinguish an existing warning from a new one. Record the input, counters and comparison method for a performance claim. Keep no more than three PRs open against a given base, and check dependencies before merging.

### Review criteria

Keep tests compact and output-oriented (target public contracts and observable math/memory outputs, never duplicated internal pipelines):

1. **Static Hygiene & Layering Gate:** `python3 scripts/check_hygiene.py` must pass (`<= 800` L target / `850` hard cap, strict unidirectional imports, freestanding core, local doc links, canonical naming with no internal versions).
2. **ABI, PAL & Radiometric Gate:** `python3 scripts/verify_abi.py --compile-pal` must pass (`_Static_assert` C11/Mojo layout parity, platform-specific Vulkan 1.3 PAL compilation with `-Werror` / `/WX`, 16-thread ASan/UBSan `test_pal_stress`, async `io_uring`/Overlapped `test_pal_stream`, BC7/KTX2 `vk_mesh` parser gates, and Sirius white-furnace check).
3. **Standalone Isolated Compilation Gate:** `python3 scripts/check_standalone_packages.py` must pass `10/10` isolated Mojo package builds (`math`, `vfs`, `input`, `ui`, `phx_audio`, `sirius`, `ecs`, `physics`, `animation`, `render_graph`).
4. **Sirius Radiometric Unbiasedness Gate:** Any change touching `packages/sirius/` or `shaders/sirius_*.slang` must verify `< 0.001%` stratified Hammersley and `< 0.01%` R2 relative white-furnace bias, exact spherical PDF normalization ($\int_{S^2} p(\omega)\,d\omega = 1$), `0` `NaN`/`Inf` outputs, lossless invertible spatial-key parity, and identical `SPEC_SIRIUS_GUIDING = 0` behavior.
5. **Full Mojo Test Suite & Packaging:** `pixi run test` and `pixi run dist` must pass with zero warnings (`0` editor symbols/bytes in player binaries and zstd shipping bundles).

For Android hardware verification, follow the [device checklist](bench/ANDROID.md). For the standalone C11 SDK, run the [packaged consumers](sdk/README.md).

## Licensing

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in Malphas Engine is dual-licensed under `MIT OR Apache-2.0` ([LICENSE-MIT](LICENSE-MIT) and [LICENSE-APACHE](LICENSE-APACHE)), without additional terms or conditions.
