# Agent Guidelines (`AGENTS.md`)

**If you are an AI agent, start here.** Read [CONTRIBUTING.md](CONTRIBUTING.md) and any instructions in the directories you touch. Follow the same review and evidence requirements as human contributors.

- **Backlog = GitHub Issues.** Before editing, check existing issues and open PRs. Never open plan-only draft PRs or `queue/` branches; every PR targets `main` directly (squash-only) with working code, tests, and `Closes #N`.
- Keep PRs focused (`<= 600` lines where practical) and at most **three open PRs** at once. [Fork contributors](CONTRIBUTING.md#send-a-change-from-a-fork) open PRs directly against `main`. Preserve others' changes.
- Work locally within the contributor’s instructions. A task description alone does not grant permission to post, push, merge, close work or change repository settings. When handing off, give the tested revision, result and next open check.
- **AI disclosure.** Never add `Co-Authored-By:` trailers, `Generated with ...` footers, or session URLs to commits, PRs, issues, or reviews. When an AI model materially contributes to a PR, issue, or review, end it with one line naming the **exact model** (`AI: <exact model>`, e.g. `AI: Claude Opus 5.6`, `AI: Gemini 4 Neon`, `AI: GPT-6.3 Astra`)—not a vague family name (`Claude`, `Gemini`, `AI`) and no boilerplate summary. Omit it on routine follow-up comments.

## Engineering rules

1. **Maintainer Mindset (Zero Bloat):**
   - Touch only the lines strictly required for the requested change. Review `git diff --stat` and `git diff` before finishing and prune anything non-essential.
   - Do not add manifesto prose, speculative abstractions, unused config knobs, or defensive guards for impossible states.
   - Keep code, identifiers, comments, and documentation in concise technical English. Follow [`docs/NAMING_GUIDE.md`](docs/NAMING_GUIDE.md): canonical names (`Sirius` GI, `Planar ECS`, `Malphas Workbench`), library prefixes (`ecs_`, `ui_`, `sirius_`, `rhi_`, `vfs_`), no opaque abbreviations (`Mgr`, `Util`, `Helper`).
   - **No versioning in names or prose:** never add internal version labels (`<Subsystem> vN`), versioned file or identifier suffixes (`*_vN`, `*_new`, `*_old`), or devlog milestone labels. Replace code in place instead of adding a versioned sibling. `scripts/check_hygiene.py` rejects these.

2. **Hard Architectural Invariants (Never Violate):**
   - **Standalone Package Isolation (`packages/`):** Keep `packages/math/` (0 deps), `packages/vfs/` (0 deps), `packages/input/` (0 deps), `packages/render_graph/` (0 deps), `packages/sirius/` (`math` only), `packages/ecs/` (`math` only), `packages/physics/` (`math` only), and `packages/animation/` (`math` only) physically isolated from `modules/`, `runtime/`, `pal/`, and sibling subsystems (GPU SDF `ui/` lives externally in `deps/stolas/src/ui/` and RT audio `phx_audio/` lives externally in `deps/phoenix/src/phx_audio/`). Every standalone package must compile and pass `python3 scripts/check_standalone_packages.py` (`10/10`) with only its allowed `-I` package(s).
   - **C ABI** (`pal/` and `runtime/abi/`). Use at most four integer or pointer arguments for engine entry points and host callbacks. Match each [C signature](pal/malphas_abi.h) in Mojo. Init, tick and reload return `int32_t`. Shutdown returns `void`. Callbacks have their own return types, including pointers and `uint32_t`. The [standalone SDK](sdk/include/) has a separate API. Avoid `long`, `bool`, raw enums and bitfields in ABI layouts. Preserve the 64-byte host, audio and render tables, 32-byte I/O table, 96-byte skin descriptor, 192-byte frame state with 64-byte alignment and 128-byte GPU telemetry.
   - **Languages:** `packages/`, `modules/`, and `runtime/` are Mojo 1.3.0+ with current idioms (`comptime`, `mut`/`out`/`read`/`deinit`, `ImmAnyOrigin`, `StringSpan`, `enum`/`union`/`guard` in new code; see [`docs/MOJO_1_3_MIGRATION.md`](docs/MOJO_1_3_MIGRATION.md)); `pal/` is C11. **Zero Python** in `packages/`, `modules/`, `runtime/`, or `pal/`.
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
