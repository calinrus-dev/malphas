# Malphas Planar ECS Benchmark Suite

Reproducible, checksum-verified 24-benchmark ECS comparison suite pitting **Malphas Planar ECS (`malphas_ecs`)** (standalone freestanding Mojo, zero `abi.host` coupling) against **Flecs v4.2.0** (C11) and **Bevy ECS 0.20.1** (Rust).

## Quick Start

```bash
# Full reproducible run (5 pinned P-core trials per engine -> updates baseline JSON & RESULTS.md)
python3 bench/run_all.py --full

# Full run with optional Linux perf stat hardware counter telemetry on Benchmark #21
python3 bench/run_all.py --full --perf

# Fast single-trial smoke check without overwriting baseline files
python3 bench/run_all.py --quick --no-write

# Run a single benchmark (automatically skips writing baseline files)
python3 bench/run_all.py --quick --only 21_complex_entity_24comp_hot_cold_50k

# Override CPU affinity or run a subset of engines
python3 bench/run_all.py --full --pin-cores 0,2,4,6,8,10 --engines flecs,bevy,malphas
```

### Prerequisites

- **Linux x86_64** with `python3` (>= 3.11), `gcc` (C11 + LTO), `cargo`/`rustc` (edition 2024), `taskset`, and `pixi`/`mojo` (`export PATH="$HOME/.pixi/bin:$PATH"`).
- **Optional hardware counter telemetry (`--perf`)**: requires Linux `perf` in `PATH` and kernel PMU access (`/proc/sys/kernel/perf_event_paranoid <= 1`). When `perf` is unavailable or restricted by the kernel, `run_all.py --perf` degrades gracefully with a clear note in `RESULTS.md` and the baseline JSON.
- **Zero vendored bloat**: `bench/run_all.py` automatically downloads and caches Flecs `v4.2.0` (`distr/flecs.c` + `distr/flecs.h`) into `bench/.cache/flecs/` and resolves `bevy_ecs = "0.20.1"` / `bevy_tasks = "0.20.1"` from crates.io. All caches and build outputs live under gitignored `bench/.cache/` and `bench/build/`.

## Suite Layout

- [`run_all.py`](run_all.py) — Single entry point: fetches Flecs, compiles all 3 engines with native production flags, runs pinned P-core trials, enforces 100% Float64 checksum parity across engines, and generates [`baseline_linux_x86_64.json`](baseline_linux_x86_64.json) and [`RESULTS.md`](RESULTS.md).
- [`malphas/bench_malphas_lib.mojo`](malphas/bench_malphas_lib.mojo) & [`malphas/bench_malphas_driver.c`](malphas/bench_malphas_driver.c) — Freestanding Mojo library (`mojo build -I src --emit shared-lib`) + minimal C11 PAL host driver (6-thread pool: main + 5 workers).
- [`flecs/bench_flecs.c`](flecs/bench_flecs.c) — C11 Flecs v4.2.0 harness (`-O3 -march=native -DNDEBUG -DFLECS_NDEBUG -flto`).
- [`bevy/Cargo.toml`](bevy/Cargo.toml) & [`bevy/src/main.rs`](bevy/src/main.rs) — Rust Bevy ECS 0.20.1 harness (`--release`, `lto = "thin"`, `codegen-units = 1`, `RUSTFLAGS="-C target-cpu=native"`).
- [`RESULTS.md`](RESULTS.md) — Latest verified comparison table, trial spread (`min`/`median`/`p95`), and methodological caveats.
- [`baseline_linux_x86_64.json`](baseline_linux_x86_64.json) — Machine-readable baseline with hardware/toolchain metadata, raw trial timings, and verified Float64 checksums.

## GPU and frame measurements

Run the [nine-camera scene suite](SCENES.md) with `pixi run bench-scenes` after baking the three packs.
Use [the point-light benchmark](LIGHTS.md) for shading cost. The emissive hall measures a different workload.

Run `pixi run bench-gpu --headless` for the [swarm report](GPU_RESULTS.md) or `pixi run bench-bistro` for [Bistro](BISTRO_RESULTS.md). The offscreen target excludes presentation. The swarm report lists the median of per-trial frame statistics separately from the last completed per-pass sample of each trial. The CPU suite's scene mirror test measures packet preparation before a GPU transfer.

## Benchmark Catalog (01–24)

| # | ID | Workload |
|---:|---|---|
| 01 | `01_simple_insert_10k` | 10,000 one-by-one entity spawns (`Pos`, `Vel`), median of 15 rounds |
| 02 | `02_batch_insert_10k` | 10,000 bulk spawns ingesting external AoS RAM buffers (240 KB), median of 21 rounds |
| 03 | `03_simple_iter_10k` | 10,000 dense `Pos += Vel * dt` iterations (L1/L2 cache regime) |
| 04 | `04_frag_iter_26x64` | 26 distinct tag archetypes × 64 entities (`DataVal *= 1.0001`) |
| 05 | `05_heavy_math_10k` | 10,000 entities: integrate + identical Cody-Waite/minimax `fast_sincos` rotation |
| 06 | `06_sparse_changed_2rdrs` | 10,000 entities, 1% clustered mutations (`ents[0..100]`), 2 independent non-destructive readers |
| 07 | `07_hierarchy_4lvl_10k` | 10,000 entities in 4-level tree (`125 → 625 → 3125 → 6125`) full propagation |
| 08 | `08_add_remove_10k` | 10,000 archetype transitions: add `Vel` + remove `Vel`, median of 21 rounds |
| 09 | `09_random_lookup_10k` | 10,000 deterministic `xorshift32` checked entity lookups (`Pos.x + Pos.y + Pos.z`) |
| 10 | `10_parallel_iter_64k` | 65,536 entities parallel `Pos += Vel * dt` across 6 P-cores |
| 11 | `11_dynamic_blobs_10k` | 10,000 heterogeneous variable-size user structs (`4B`/`12B`/`32B`/`64B` across 4 archetypes; True Per-Field SoA `PlanarView[T]`) |
| 12 | `12_sparse_dontfrag_10k` | 10,000 non-fragmenting sparse-set insert + read + remove roundtrip |
| 13 | `13_mn_relations_10k` | 20,000 M:N `Likes` edges (10k sources × 2k targets) + wildcard query + 500 target deletes |
| 14 | `14_deep_12lvl_dfs_10k` | 10,000 entities in 833 DFS-ordered 12-level chains + 100 reparents + propagation |
| 15 | `15_scale_iter_100k` | 100,000 dense `Pos += Vel * dt` (L2/L3 cache regime) |
| 16 | `16_scale_parallel_250k` | 250,000 parallel `Pos += Vel * dt` across 6 P-cores (L3/DRAM scaling) |
| 17 | `17_sparse_changed_uniform_1pct` | 10,000 entities, 1% uniformly scattered mutations (`i % 100 == 0`), 2 non-destructive readers |
| 18 | `18_churn_spawn_despawn_50k` | 50k spawn + 25k interleaved despawn + 25k respawn + iterate surviving checksum |
| 19 | `19_mixed_frame_sim_50k` | Unified 50k game frame: 30k integrate + 10k 4-level hierarchy + 1% dirty read + 2,000 deferred structural commands |
| 20 | `20_snapshot_roundtrip_50k` | 50,000-entity binary world snapshot save + fresh-world restore + exact Float64 checksum & MB/s (Malphas native) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 50,000 complex 24-component entities (~416 B/ent: 6 Hot + 4 Medium + 14 Cold): 100% hot spatial (True Per-Field SoA `PlanarView[T]`) + 10% medium gameplay + 0.5% `Cold[T]` update over 100 frames |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 50,000 entities in `[0, 200)^3`: 5% moving/frame incremental Fat-AABB broadphase (packed 32B `Aabb32` `SpatialGrid`) + 2,000 deterministic `4x4x4` AABB overlap queries |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 2,000 animated rigs × 64 topological bones (128,000 joints): frustum culling (~60% visible = 76,800 joints) + shortest-path NLERP + sequential `Mat3x4` palettes (`6.14 MB` capacity) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 100,000 renderables (32-bit `gpu_slot`): 2% moving + 200 churn/frame -> sequential write-only `80 B` `DirtyXformPacket` staging (`164.06 KiB/frame`) |

## Fairness & Validation Guarantees

1. **Hard Checksum Gate**: `run_all.py` checks both within-engine stability across trials and cross-engine Float64 parity on every shared benchmark (`01`–`19`, `21`–`24`), exiting non-zero if any benchmark diverges (`rel_tol = 1e-5`, `abs_tol = 1e-2`).
2. **No Benchmark Shortcuts**: All three engines use their idiomatic production fast paths (`ecs_dim` / `ecs_new_w_table` / `EcsQueryCacheAuto` / `EcsDontFragment` + `ecs_get_sparse_id` / O(1) `ecs_get_target` / `EcsParent` + `EcsParentDepth` / `ecs_worker_iter` with identical 6-thread C11 spin-pool in Flecs v4.2.0; `contiguous_iter_mut` / `contiguous_par_iter_mut` / `ChildOf` / `Query::get` / `SparseSet` / `CommandQueue` in Bevy 0.20.1; planar SIMD queries / True Per-Field SoA `PlanarView[T]` / `Cold[T]` / tile-epoch change detection / depth waves / `RelationStore` in Malphas). Iteration benchmarks compute Float64 checksums **after** the timed loop so reductions never block auto-vectorization. Specialized engine subsystems (`20` Snapshot, `23` `AnimRigPool` SIMD skinning) are separated from the 22-benchmark core ECS scorecard.
3. **Transparent Granularity Reporting**: Both clustered (`06`) and uniformly scattered (`17`) 1% change detection workloads are measured side by side to show the real architectural trade-off between per-entity ticks (Bevy), 8-wide tile epochs (Malphas), and table-level change detection (Flecs).
4. **Optional Hardware Counter Telemetry (`--perf`)**: Profiles `21_complex_entity_24comp_hot_cold_50k` under `perf stat` (`L1-dcache-load-misses`, `LLC-load-misses`, `dTLB-load-misses`, `instructions`, `cycles`, IPC) with graceful degradation when restricted by host `perf_event_paranoid` or missing `perf`.

---

## Live Vulkan 1.3 GPU & AAA Scene Benchmarks

- **Synthetic & Swarm GPU Suite (`bench/run_gpu_bench.py` -> [`GPU_RESULTS.md`](GPU_RESULTS.md)):** Benchmarks `#25` (2-phase Hi-Z indirect culling) and `#27` (`GPU_SWARM` up to `1,000,000` entities) plus Tier-1 HW RayQuery vs Tier-0 Global SDF Clipmap parity at native 4K.
- **Amazon Lumberyard Bistro Exterior (`scripts/fetch_bistro.py` + `bench/run_bistro_bench.py` -> [`BISTRO_RESULTS.md`](BISTRO_RESULTS.md)):** Ephemeral CC-BY 4.0 fetcher & mipmapped BC7 KTX2 baker (`2.83M` tris, `1,591` `MINST001` instances/BLASes, `132` materials, `264` BC7 KTX2 textures) benchmarked across 3 official Bevy Bistro exterior camera poses (`1920x1080`, `fov=60°`, Bevy sun direction) with `avg`/`p50`/`p99`/`1% low` GPU timestamp metrics. Run locally via `pixi run bench-bistro` or headless on cloud GPUs (e.g., Google Colab NVIDIA L4 24 GB) via `bash bench/colab_l4_bistro.sh`.
