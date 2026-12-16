# Agent Guidelines (`AGENTS.md`)

Rules for AI coding agents and automated contributors working in `malphas-engine`:

1. **Maintainer Mindset (Zero Bloat):**
   - Touch only the lines strictly required for the requested change. Review `git diff --stat` and `git diff` before finishing and prune anything non-essential.
   - Do not add manifesto prose, speculative abstractions, unused config knobs, or defensive guards for impossible states.
   - Keep code, identifiers, comments, and documentation in concise technical English. Follow [`docs/NAMING_GUIDE.md`](docs/NAMING_GUIDE.md): canonical names (`Sirius` GI, `Planar ECS`, `Malphas Workbench`), library prefixes (`ecs_`, `ui_`, `sirius_`, `rhi_`, `vfs_`), no opaque abbreviations (`Mgr`, `Util`, `Helper`).
   - **No versioning in names or prose:** never add internal version labels (`<Subsystem> vN`), versioned file or identifier suffixes (`*_vN`, `*_new`, `*_old`), or devlog milestone labels. Replace code in place instead of adding a versioned sibling. `scripts/check_hygiene.py` rejects these.

2. **Hard Architectural Invariants (Never Violate):**
   - **Player ownership:** Keep the existing world alive on rejected initialization or reload. Exercise `tests/test_player_lifecycle.c` for ownership changes.
   - **Standalone Package Isolation (`packages/`):** Keep `packages/math/` (0 deps), `packages/vfs/` (0 deps), `packages/input/` (0 deps), `packages/render_graph/` (0 deps), `packages/sirius/` (`math` only), `packages/ecs/` (`math` only), `packages/physics/` (`math` only), and `packages/animation/` (`math` only) physically isolated from `modules/`, `runtime/`, `pal/`, and sibling subsystems (GPU SDF `ui/` lives externally in `deps/stolas/src/ui/` and RT audio `phx_audio/` lives externally in `deps/phoenix/src/phx_audio/`). Every standalone package must compile and pass `python3 scripts/check_standalone_packages.py` (`10/10`) with only its allowed `-I` package(s).
   - **C ABI (`pal/` <-> `runtime/abi/`):** Every `@export(..., ABI="C")` function and `MalphasHostTable` / `MalphasHostIoTable` / `MalphasAudioTable` / `MalphasHostRenderTable` callback must take $\le 4$ integer/pointer scalar arguments and return `Int32` or `None`/`void`. Never pass structs or floats by value across FFI. Never use `long`, `bool`, raw `enum`, or bitfields in `pal/*.h`. Preserve `MalphasHostTable` (`64 B`), `MalphasHostIoTable` (`32 B`), `MalphasAudioTable` (`64 B`), `MalphasHostRenderTable` (`64 B`), `MalphasSkinDesc` (`96 B`), `MalphasFrameState` (`192 B`, `alignas(64)`), and `MalphasGpuTelemetry` (`128 B`).
   - **SDK storage:** Preserve zero allocation for caller-owned Physics worlds and bound ECS view writes by the caller's capacity. Verify both with `pixi run test-sdk`.
   - **SDK packaging:** Run `pixi run package-sdk` for Linux archive changes. Keep the CPU baseline explicit and test consumers against the extracted files.
   - **Languages:** `packages/`, `modules/`, and `runtime/` are Mojo 1.2.0+ with current idioms (`comptime`, `mut`/`out`/`read`/`deinit`); `pal/` is C11. **Zero Python** in `packages/`, `modules/`, `runtime/`, or `pal/`.
   - **Android lifecycle:** Preserve explicit core selection and propagate initialization and tick errors to the application.
   - **Freestanding Core:** Never call Python interop, OS `stdlib` I/O, or Mojo's coroutine `parallelize` inside `packages/`, `modules/`, or `runtime/`. Route memory, threads, file I/O, audio, and Vulkan calls through PAL function pointers (`MalphasHostTable` / `MalphasHostIoTable` / `MalphasAudioTable` / `MalphasHostRenderTable`).
   - **Player shipping:** Keep the PAL probe independent of the Player lifecycle check. Validate the extracted launchers without build-time library paths.
   - **Workbench Isolation:** `runtime/workbench/` must never be imported by `packages/`, `modules/`, or `runtime/player/` (`0` workbench bytes in standalone player builds and shipping bundles).
   - **Planar ECS:** Preserve 64-byte column alignment, deterministic `W = 8` SIMD tile width, True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA`) layout parity with `GpuPlanarLayoutDesc`, compile-time `AccessSpec` disjointness checks, `depth_level`-partitioned `HierarchyNode` (never `(ChildOf, entity)` archetype splitting), unfragmented `(IsA, Prefab)` inheritance, packed 32B `Aabb32` `SpatialGrid`, and 4-channel dirty masks (`ch0_xform`..`ch3_editor`).
   - **GPU benchmarks:** Keep the log fixtures in `tests/test_gpu_bench.py` in sync with the PAL. Verify both resolve paths and the active swarm count.
   - **Sirius GI:** Preserve the 32-byte `LightGuideCell` layout (`128 B` 4-slot `LightGuideBucket128`), 32-byte `SiriusReservoir`, lossless invertible 64-bit spatial key (`bit 0 = 1`, true `floor()`), 2-choice `fmix64` bucket hashing, Clarberg equal-area $4\pi$ mapping, `bin >= 1` floor, exact integer row sums, fused `radiance_rgb9e5`, detached `rr_throughput`, and zero-cost `SPEC_SIRIUS_GUIDING = 0` parity.
   - For Android shader changes, run `pixi run build-android-shaders` with SPIRV-Tools and keep the desktop shader directory separate.

3. **Documentation Parity (Mandatory on Every Change & PR):**
   - Always update `README.md`, `docs/ARCHITECTURE.md`, `docs/ROADMAP.md`, `docs/NAMING_GUIDE.md`, `docs/ENGINEERING_STANDARDS.md`, `AGENTS.md`, `CONTRIBUTING.md`, and relevant `bench/*.md` reports in the **same commit or PR** whenever modules, shaders, ABI structs, standalone libraries, submodules (`deps/stolas`, `deps/phoenix`), or verification gates change. Never merge a PR with stale documentation.

4. **Testing Budget & Blind QA Separation:**
   - For Slang changes, check the compiler diagnostics and validate the optimized SPIR-V with `spirv-val`.
   - Write compact, table-driven, output-oriented tests (`<= 1.5x` production diff lines where practical).
   - Run `python3 scripts/check_hygiene.py`, `python3 scripts/verify_abi.py --compile-pal`, `python3 scripts/check_standalone_packages.py`, and `pixi run test` before declaring completion.
   - Keep joint sampler validation in the offline baker. Changes to interpolation support must cover both the C and Mojo samplers.
   - If delegating review to a QA subagent, restrict QA strictly to reproducible bugs, UB, ABI mismatches, standalone isolation regressions, or radiometric bias violations (`>= 0.001%` stratified / `>= 0.01%` R2 furnace bias), followed by a final diff prune.
