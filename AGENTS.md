# Agent Guidelines (`AGENTS.md`)

**If you are an AI agent, start here.** Read [CONTRIBUTING.md](CONTRIBUTING.md) and any instructions in the directories you touch. Follow the same review and evidence requirements as human contributors.

- Before editing, read the existing issue or draft, its latest commits, comments and linked work. Verify the head repository, head branch, base and SHA. A specification under `bench/checks/` can still need implementation.
- Agree on one testable result and who owns overlapping files. Use the existing thread and working branch when authorized. [Fork contributors](CONTRIBUTING.md#send-a-change-from-a-fork) can offer a patch to the draft head. Preserve others’ changes. Keep `queue/` branches out of `main`.
- Work locally within the contributor’s instructions. A task description alone does not grant permission to post, push, merge, close work or change repository settings. When handing off, give the tested revision, result and next open check.
- **Sign the end of each issue, PR description or review comment you author.** Use one line such as `I’m GPT-6, an AI agent.` Substitute your actual model. If the model is unavailable, use `I’m an AI agent.` Skip the agent activity log. Keep the signature out of source, tests and commit messages. Humans do not need one.

## Engineering rules

1. **Maintainer Mindset (Zero Bloat):**
   - Touch only the lines strictly required for the requested change. Review `git diff --stat` and `git diff` before finishing and prune anything non-essential.
   - Do not add manifesto prose, speculative abstractions, unused config knobs, or defensive guards for impossible states.
   - Keep code, identifiers, comments, and documentation in concise technical English. Follow [`docs/NAMING_GUIDE.md`](docs/NAMING_GUIDE.md): canonical names (`Sirius` GI, `Planar ECS`, `Malphas Workbench`), library prefixes (`ecs_`, `ui_`, `sirius_`, `rhi_`, `vfs_`), no opaque abbreviations (`Mgr`, `Util`, `Helper`).
   - **No versioning in names or prose:** never add internal version labels (`<Subsystem> vN`), versioned file or identifier suffixes (`*_vN`, `*_new`, `*_old`), or devlog milestone labels. Replace code in place instead of adding a versioned sibling. `scripts/check_hygiene.py` rejects these.

2. **Hard Architectural Invariants (Never Violate):**
   - **Standalone Package Isolation (`packages/`):** Keep `packages/math/` (0 deps), `packages/vfs/` (0 deps), `packages/input/` (0 deps), `packages/render_graph/` (0 deps), `packages/sirius/` (`math` only), `packages/ecs/` (`math` only), `packages/physics/` (`math` only), and `packages/animation/` (`math` only) physically isolated from `modules/`, `runtime/`, `pal/`, and sibling subsystems (GPU SDF `ui/` lives externally in `deps/stolas/src/ui/` and RT audio `phx_audio/` lives externally in `deps/phoenix/src/phx_audio/`). Every standalone package must compile and pass `python3 scripts/check_standalone_packages.py` (`10/10`) with only its allowed `-I` package(s).
   - **C ABI (`pal/` <-> `runtime/abi/`):** Every `@export(..., ABI="C")` function and `MalphasHostTable` / `MalphasHostIoTable` / `MalphasAudioTable` / `MalphasHostRenderTable` callback must take $\le 4$ integer/pointer scalar arguments and return `Int32` or `None`/`void`. Never pass structs or floats by value across FFI. Never use `long`, `bool`, raw `enum`, or bitfields in `pal/*.h`. Preserve `MalphasHostTable` (`64 B`), `MalphasHostIoTable` (`32 B`), `MalphasAudioTable` (`64 B`), `MalphasHostRenderTable` (`64 B`), `MalphasSkinDesc` (`96 B`), `MalphasFrameState` (`192 B`, `alignas(64)`), and `MalphasGpuTelemetry` (`128 B`).
   - **Languages:** `packages/`, `modules/`, and `runtime/` are Mojo 1.2.0+ with current idioms (`comptime`, `mut`/`out`/`read`/`deinit`); `pal/` is C11. **Zero Python** in `packages/`, `modules/`, `runtime/`, or `pal/`.
   - **Freestanding Core:** Never call Python interop, OS `stdlib` I/O, or Mojo's coroutine `parallelize` inside `packages/`, `modules/`, or `runtime/`. Route memory, threads, file I/O, audio, and Vulkan calls through PAL function pointers (`MalphasHostTable` / `MalphasHostIoTable` / `MalphasAudioTable` / `MalphasHostRenderTable`).
   - **Workbench Isolation:** `runtime/workbench/` must never be imported by `packages/`, `modules/`, or `runtime/player/` (`0` workbench bytes in standalone player builds and shipping bundles).
   - **Planar ECS:** Preserve 64-byte column alignment, deterministic `W = 8` SIMD tile width, True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA`) layout parity with `GpuPlanarLayoutDesc`, compile-time `AccessSpec` disjointness checks, `depth_level`-partitioned `HierarchyNode` (never `(ChildOf, entity)` archetype splitting), unfragmented `(IsA, Prefab)` inheritance, packed 32B `Aabb32` `SpatialGrid`, and 4-channel dirty masks (`ch0_xform`..`ch3_editor`).
   - **Sirius GI:** Preserve the 32-byte `LightGuideCell` layout (`128 B` 4-slot `LightGuideBucket128`), 32-byte `SiriusReservoir`, lossless invertible 64-bit spatial key (`bit 0 = 1`, true `floor()`), 2-choice `fmix64` bucket hashing, Clarberg equal-area $4\pi$ mapping, `bin >= 1` floor, exact integer row sums, fused `radiance_rgb9e5`, detached `rr_throughput`, and zero-cost `SPEC_SIRIUS_GUIDING = 0` parity.

3. **Scope and review:**
   - Update only documentation affected by the change. For internal fixes, edit agent rules, contributor guidance, naming or architecture only when a corresponding rule, convention or design actually changes. Keep measurements and reproduction steps in `bench/`.
   - Keep at most three pull requests open on the same base. Work locally while CI runs. Check dependencies and the latest head before merging.

4. **Testing Budget & Blind QA Separation:**
   - Write compact, table-driven, output-oriented tests (`<= 1.5x` production diff lines where practical).
   - Run `python3 scripts/check_hygiene.py` and the [focused checks](CONTRIBUTING.md#choose-a-check). For documentation, check links and examples from their stated directories. For code, run `python3 scripts/verify_abi.py --compile-pal`, `python3 scripts/check_standalone_packages.py`, `pixi run test` and `pixi run dist` before declaring completion. Report any skipped or blocked check explicitly.
   - If delegating review to a QA subagent, restrict QA strictly to reproducible bugs, UB, ABI mismatches, standalone isolation regressions, or radiometric bias violations (`>= 0.001%` stratified / `>= 0.01%` R2 furnace bias), followed by a final diff prune.
