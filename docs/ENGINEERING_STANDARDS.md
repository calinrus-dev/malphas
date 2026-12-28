# Engineering Standards

Non-negotiable engineering budgets, standalone library isolation rules, whole-frame Amdahl cache/transfer discipline, memory lifetime contracts, verification gates, and audit procedures for Malphas.

---

## Reading and reviewing a change

[Choose a focused check](../CONTRIBUTING.md#choose-a-check) before editing. A reader should be able to locate the public contract, the code that owns it and one test that demonstrates the outcome.

| Boundary | What to keep together | What to keep separate |
| --- | --- | --- |
| Package | Public operations, data layout and the smallest standalone test of the contract | Engine initialization, host services and editor state |
| Integration | Conversion between subsystem representations and the test for that crossing | Standalone algorithms and platform details |
| Host or ABI | Matching C and Mojo declarations, size and offset checks, a consumer | Workbench policy, platform-independent simulation |
| Guide | Working directory, prerequisites, smallest example, expected result and first recovery step | PR history, transient check counts and machine-specific logs |

Prefer names that expose ownership and units. Explain an unusual invariant, lifetime or numerical bound once at its owner. Remove comments that repeat the statement below them. Split a file by responsibility when a change crosses the line budget. Keep one public entry point and avoid forwarding layers with no contract of their own.

When examples or defaults change, update the [corresponding guide](../CONTRIBUTING.md#keep-documentation-current) with the patch. A link check can establish that a path exists. Verify actual behavior with the named example.

## 1. Language Rules, File-Size Budgets, Standalone Modularity & Naming

- **Languages:** Use Mojo 1.3.0+ for `packages/`, `modules/` and `runtime/`, and C11 for `pal/`. Keep Python in offline tools and tests.
- **Line budget** for Mojo in `packages/`, `modules/` and `runtime/`, C and Objective-C sources and headers (`.c`, `.m`, `.h`) in `pal/`, and `.slang` files in `shaders/`
  - **Target:** `<= 800` lines per source file (soft warning threshold in [`scripts/check_hygiene.py`](../scripts/check_hygiene.py)).
  - **Hard Cap:** `<= 850` lines per source file (CI failure threshold).
- **Cohesive Splitting:** Split modules along architectural seams (cold control plane vs. hot SIMD data plane, Vulkan bootstrap vs. device vs. pipelines vs. renderer, Wayland vs. XCB vs. lock-free job pool, modular Workbench panels). Never split arbitrarily by line count.
- **Stable Facades:** Keep thin facades (`packages/ecs/world.mojo`, `packages/vfs/vfs.mojo`, `packages/input/input.mojo`, `packages/sirius/light_guide.mojo`, `packages/physics/physics.mojo`, `modules/audio/audio.mojo`, and external `deps/stolas/src/ui/ui.mojo` + `deps/phoenix/src/phx_audio/__init__.mojo`) re-exporting public types and entrypoints so downstream consumers stay decoupled from internal file structure.
- **Physical Standalone Isolation:**
  - `packages/math/`, `packages/vfs/`, `packages/input/`, external `deps/stolas/src/ui/`, and external `deps/phoenix/src/phx_audio/` must have **zero** internal engine dependencies (`std.*` + own package only).
  - `packages/ecs/`, `packages/sirius/`, `packages/animation/`, `packages/physics/`, `packages/nav/`, `packages/hud/`, `packages/tween/`, `packages/foley/`, `packages/behavior/`, `packages/net/` and `packages/procgen/` may import **only** `math` and their own package (zero `abi`, `pal`, `rhi`, `ui`, `vfs`, `audio`, `editor`, or sibling imports).
  - Verified with the real Mojo compiler inside clean temporary `-I` directories by [`scripts/check_standalone_packages.py`](../scripts/check_standalone_packages.py) (`pixi run test-standalone`, `16/16`). Every suite runs at `-O0` and `-O3` with `--Werror`.
- **Unidirectional Dependencies:** Follow the strict layer graph in [`docs/ARCHITECTURE.md`](ARCHITECTURE.md). Runtime modules and `runtime/player/entry_player.mojo` must never import `runtime/workbench/`.
- **Naming & No Versioning:** Follow [`NAMING_GUIDE.md`](NAMING_GUIDE.md). Code, shaders, tests, scripts, and docs use canonical names (`Sirius` GI, `Planar ECS`, `Edge-cached O(1)`, `Non-fragmenting SparsePool`) and never carry internal version labels (`<Subsystem> vN`), versioned file or identifier suffixes (`*_vN`, `*_new`), or devlog milestone labels. External versions (`Vulkan 1.3`, `Mojo 1.3.0`, `Flecs v4.2.0`) stay explicit. Enforced by `scripts/check_hygiene.py` (`[5/6] Clean Nomenclature Gate`).

---

## 2. Whole-Frame Amdahl, Cache & Transfer Discipline

Every subsystem separates infrequent structural management from high-frequency per-frame loops and targets the dominant whole-frame bottleneck (CPU simulation -> PCIe/UMA transfer -> GPU culling/rendering/GI) rather than over-tuning isolated microbenchmarks:

| Plane | Responsibilities | Rules |
| :--- | :--- | :--- |
| **Cold Control Plane** | Initialization, `PlanarSchema[T]` reflection registration, archetype transitions, compile-time `AccessSpec` DAG build, schema migration, hot-reload staging, swapchain recreation. | Exhaustive input validation, clear error codes, OS page allocation permitted; never execute inside inner entity/pixel loops. |
| **Hot SIMD Data Plane** | `W = 8` True Per-Field SoA (`PlanarView[T]`) sweeps, self-healing depth-wave propagation, O(1) `uniform_epoch` stamping, hardware-CTZ 4-channel dirty-tile flush, eight-lane broadphase and pose sampling, wave-coalesced Sirius lookups, GPU SDF UI emission. | Zero heap/OS allocations, zero virtual dispatch, zero `libm`/PLT calls where freestanding SIMD kernels exist (`sincos_tile_fast`), 64B-aligned sequential access, 4x-unrolled FMA where profitable. |

Benchmark reports identify the actual target, sample count and warmup. Keep GPU pass sums, wall intervals and per-pass snapshots separate. Validate opt-in features by their pass and resource state, since the total graph size varies.

### Non-Negotiable Cache & GPU Transfer Rules
1. **True Per-Field SoA & Strict Hot/Cold Separation (`STORAGE_TABLE_PLANAR_SOA` + `Cold[T]`):**
   - Route hot scalar POD user structs into 64B-aligned per-leaf SIMD columns (`PlanarView[T]`, matching `GpuPlanarLayoutDesc`).
   - Tag cold gameplay blobs, quest/inventory payloads, or infrequent state with `Cold[T]` (`STORAGE_TABLE_COLD`) so they live in lazily allocated `cold_slab_ptr` sibling chunks; hot `W = 8` SIMD sweeps must touch zero cold cache lines.
   - Pack hot indirection and spatial structs to cache-line multiples (`EntityRecord` = `16 B`, 4/line; `LightGuideCell` = `32 B`, 4 per 128B GPU L2 sector; `SlabHeader` = `128 B`).
2. **Zero Reads on Write-Combining (WC) PCIe BAR Memory:**
   - Mapped `DEVICE_LOCAL | HOST_VISIBLE` (`ReBAR`) buffers and `UploadRing[2]` upload slots are strictly **write-only** from the CPU using sequential 64B-aligned SIMD stores.
   - Reading write-combined memory can stall the CPU. Keep readback buffers separate. [vk_device.c](../pal/vk_device.c) prefers `HOST_CACHED` for pick and guide readbacks and accepts coherent host-visible memory as a fallback.
3. **Zero Per-Frame Synchronous `vkWaitForFences` Bubbles:**
   - Keep `vkQueueWaitIdle` and same-frame fence waits out of steady-state rendering. `--screenshot` in [vk_renderer.c](../pal/vk_renderer.c) waits for the submitted frame before writing the PPM. Agent captures in [vk_capture.c](../pal/vk_capture.c) do not wait. Exclude capture frames from timing comparisons.
   - With `FRAMES_IN_FLIGHT = 2`, wait for the frame slot being reused, read completed results from that slot and honor `pick_drain_frames` before entering a blocking idle wait.
4. **Hardware Performance Counter Verification (`perf stat`):**
   - Use `python3 bench/run_all.py --perf --no-write` from the repository root for the [hot/cold workload](../bench/run_all.py). The runner collects Linux hardware counters for case 21 only. If `perf` or counter access is unavailable, report the skipped measurement. A timing alone cannot establish the cache behavior of another workload.

---

## 3. Four Explicit Memory Lifetime Arenas

The host supplies runtime page storage through PAL virtual page pools (`alloc_pages` / `free_pages`). Ad-hoc heap allocations inside hot loops are forbidden. Every allocation belongs to one of four explicit lifetime arenas:

1. **`Persistent` Arena:**
   - **Lifetime:** Entire process (preserved across live `malphas_reload`).
   - **Player ownership:** Reject duplicate initialization and incompatible reloads before allocation. Test restart by checking the live byte count after shutdown and a second initialization cycle.
   - **Contents:** `EditorWorldState`/`PlayerWorldState`, `EcsWorld` metadata pools, entity table, component/relation/resource registries, `FieldDesc` & `CompNameEntry` tables, baked `1024x1024` `MUIA0001` SDF atlas (`deps/stolas/assets/ui_atlas.mui`, with embedded `512x512` fallback), swapchain/pipeline state.
2. **`Level` Arena:**
   - **Lifetime:** Active scene or level; reclaimed in bulk on level unload/reset (`ecs_world_reset`).
   - **Contents:** Scene-scoped `.mpak`/`.mscene` buffers, baked geometry/texture GPU allocations (via the C11 TLSF VRAM allocator in `deps/stolas/pal/stolas_vk_alloc.c`), level entity populations.
3. **`FrameScratch` Arena:**
   - **Lifetime:** Single frame; O(1) linear bump allocation reset to byte `0` at frame end.
   - **Contents:** Per-frame UI primitive staging (up to `16,384` primitives), render-graph barrier/pass lists, transient query or cascade scratch lists.
4. **`SlabArena` (Fixed-Tile Chunks `8 -> 64 -> 512`):**
   - **Lifetime:** `64 KiB` PAL super-blocks (`SLAB_ARENA_BLOCK_BYTES = 65536`) carving L1-friendly `<= 16 KiB` 64B-aligned chunks for lightweight archetypes, plus direct 64B-aligned PAL page allocations for complex chunks (`> 16 KiB`) and lazily allocated `cold_slab_ptr` sibling chunks.
   - **Reclamation:** Arena slabs recycle in O(1) via doubly-linked free lists; oversized and sibling cold chunks free deterministically on chunk unlink, `ecs_world_reset`, and world destroy with `0` leaks.

---

## 4. Generational handles and transient IDs

- **Persistent handles.** Use an entity or asset handle to refer to an object across frames. Entity handles store an index and generation. Asset handles also carry a kind. The [visibility buffer](../shaders/visibility.slang) carries tagged indices for picking. Resolve a pick against the current scene before using it as a persistent handle.
- **Handle validation.** Check bounds, liveness and generation at lookup. Include removal and slot reuse in regression tests.
- **Pointer Scoping:** Raw chunk, `PlanarView[T]`, or BDA pointers are internal to their owning subsystem and valid only within a single synchronized wave/frame.

---

## 5. C11, Sanitizer, Standalone & Fuzzing Discipline

Run `pixi run test-baker` for asset importer changes. Implicit and explicit linear keys must produce identical archives. Unsupported joint interpolation and malformed keys must leave the last valid archive intact.

### 5.1. C11 PAL Gate (`pal/`)
- **Build checks.** Run `python3 scripts/verify_abi.py --compile-pal` from the repository root. [The runner](../scripts/verify_abi.py) selects the available POSIX compiler in the order Clang, GCC, `cc` and uses `-std=c11 -Wall -Wextra -Werror`. On Windows the MSVC checks use `/std:c11 /W4 /WX`. Record the compiler and target actually exercised. For changes to compiler portability, also check both Clang and GCC with `-Wpedantic`.
- **ABI headers.** Use fixed-width integers for shared data and avoid `long`, `bool`, `_Bool`, `wchar_t`, raw enums and bitfields. Limit core entry points and host callbacks to four integer or pointer arguments. The core entry points return `int32_t` or `void`. Preserve each callback's [declared return type](../pal/malphas_abi.h), including page pointers and unsigned counts. The [SDK](../sdk/README.md) defines separate C signatures.
- **Android shader validation:** Run `pixi run build-android-shaders` to validate each output with `spirv-val`. On hardware, check a captured frame or completed GPU passes. A simulation tick alone cannot verify rendering.
- **Sanitizers.** On Linux the runner enables ASan and UBSan for the allocation, audio, stress and streaming fixtures. It disables leak detection for the audio process because system drivers retain caches. For PAL allocator or concurrency changes, separately exercise [stress](../tests/test_pal_stress.c) and [streaming](../tests/test_pal_stream.c) under both Clang and GCC with ASan and UBSan, then run `python3 scripts/verify_abi.py --tsan`. TSan does not see the kernel, so that build links [a peer](../tests/uring_peer.c) for the other side of the io_uring rings. To repeat a nightly mutation failure, set `MALPHAS_MUTATION_SEED` and `MALPHAS_MUTATION_SCALE` as in [the workflow](../.github/workflows/nightly-fuzz.yml). Record any unavailable checks and resolve findings before merging.

Android builds check exact dynamic export names. Test absent and incomplete cores, explicit paths and tick failures separately from successful initialization. Cross-compilation alone does not validate device behavior.

### 5.2. Freestanding Mojo Core, Isolated Libraries & Stress/Fuzzing (`packages/`, `modules/`, `runtime/`, `tests/`)
- **Zero Non-Freestanding Symbols:** No Python interop, no OS `stdlib` I/O, no coroutine `parallelize` in the freestanding core. Verified statically by [`scripts/check_hygiene.py`](../scripts/check_hygiene.py) and at link time via `llvm-nm -u` in [`scripts/build_core.py`](../scripts/build_core.py).
- **Player distribution:** Verify both extracted POSIX launchers with a clean environment. Require successful core loading, initialization, a simulation tick and shutdown with no world pointer left behind. A PAL probe alone cannot verify the core.
- **Isolated compilation.** [The standalone runner](../scripts/check_standalone_packages.py) builds and runs one isolated program for each library in the [package matrix](ARCHITECTURE.md#package-and-module-matrix). Math uses an inline smoke test.
- **Optional shader inputs:** Initialize values before conditional decoding. Compile and validate the SPIR-V with `pixi run build-shaders` and check for uninitialized reads.
- **Layout parity and aliasing.** Check byte sizes for shared types with `comptime assert size_of[T]() == N` in Mojo and `MALPHAS_STATIC_ASSERT` in C11. Check offsets separately when field order matters. `AccessSpec` rejects conflicting `Mut`/`Read` and `With`/`Without` access at compile time.
- **Stress & Fuzz Tests:** Back structural, VFS, UI, spatial, and serialization code with fuzz/stress coverage (`tests/test_ecs_stress.mojo`, `tests/test_ecs_standalone.mojo`, `tests/test_vfs_standalone.mojo`, `deps/stolas/tests/test_ui_standalone.mojo`, `tests/test_sirius_standalone.mojo`, `tests/test_subsystems.mojo`, `tests/test_core.mojo`):
  - High-volume lifecycle churn (`100k+`), complex 24-component Hot/Cold & True Per-Field SoA (`> 4096` chunks, `0` leaks), unfragmented `(IsA, Prefab)` overrides, and packed 32B `Aabb32` `SpatialGrid` brute-force parity.
  - Deep hierarchies (`24+` levels), `depth_clean[d]` self-healing, M:N cascade deletes, and 16-worker concurrent deferred commands.
  - Truncated/corrupt/overflow fuzzing of binary snapshots (`SNAP_FLAG_EXACT_HANDLES`), `.mpak` archives, and `.mscene` scenes returning clean errors with zero partial state mutation and `0` PAL leaks.
- **Test Budget:** Keep unit tests compact, table-driven, and output-oriented (`<= 1.5x` production diff lines where practical).

### 5.3. Linux SDK consumers

The C11 SDK consumer checks caller-owned physics storage at all 64 alignment offsets, including a buffer one byte too short and guards at both ends. The ECS consumer checks that a truncated view query returns the total and writes only the requested prefix.

For the Linux SDK alpha, reject build-machine library search paths. Extract the archive in a fresh directory, verify the checksums and compile the packaged C11 example using only the installed pkg-config files. Run Python and Rust against that same installation.

---

## 6. Blind-Audit Protocol on Major Milestones

Before closing any milestone in [`docs/ROADMAP.md`](ROADMAP.md) or publishing performance/rendering claims, run an independent **blind audit** (separate reviewer or isolated QA agent inspecting code, binaries, and outputs directly without relying on author summaries):

1. **Audit Scope (High-Signal Defects Only):**
   - Reproducible crashes, memory corruption, data races, leaks, or UB (verified under ASan/UBSan/TSan/Vulkan Validation).
   - C ABI layout, alignment, or calling-convention mismatches across Linux (Wayland/XCB), macOS, Win64, and Android.
   - Freestanding symbol leaks, standalone library dependency leakage, or `runtime/workbench/` leakage into `entry_player`.
   - Whole-frame stalls: any CPU reads from WC PCIe BAR memory, per-frame synchronous `vkWaitForFences` stalls, `pick_drain_frames` idle races, or cold cache pollution inside hot SIMD sweeps.
   - Radiometric bias violations in Sirius (`>= 0.001%` stratified / `>= 0.01%` R2 white-furnace error, non-unit PDF integral, `NaN`/`Inf`, invertible spatial-key mismatch, or non-identical `SPEC_SIRIUS_GUIDING = 0` parity).
   - Benchmark fairness regressions. Use the [comparison protocol](../bench/README.md#cpu-comparison), verify per-workload checksums and disclose non-equivalent subsystem cases, toolchains and optimization settings. Keep private host paths out of reports.
2. **Resolution & Diff Prune:**
   - Fix every verified defect at root cause and add a compact regression test.
   - Finish with a mandatory `git diff --stat` and `git diff` review to prune unused helpers, speculative guards, and verbose prose before merging.
