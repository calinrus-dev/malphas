# Malphas Planar ECS Benchmark Results

Generated: `2026-12-15T14:28:50Z` | Commit: `88d0147` | Mode: `full` (`5` pinned trials per engine) | Checksums: **100% PASS**

## Test Environment

- **CPU**: `12th Gen Intel(R) Core(TM) i7-12700H` (`20` logical CPUs; pinned via `taskset -c 0,2,4,6,8,10` to physical P-cores)
- **Memory / OS**: `15.3 GiB` RAM | `Linux 7.3.8-1-cachyos` (`x86_64`)
- **Malphas Planar ECS (`malphas_ecs`)**: `Mojo 1.2.0 (2016d0cd)` (`mojo build -I src --emit shared-lib`; standalone `ecs.types` with zero `abi.host` coupling)
- **Flecs v4.2.0**: `gcc (GCC) 16.2.1 20261122` (`-O3 -march=native -fno-math-errno -DNDEBUG -DFLECS_NDEBUG -flto=auto -std=gnu11`)
- **Bevy ECS 0.20.1**: `rustc 1.100.1 (20ddd0171 2026-11-25)` (`--release`, `lto = "thin"`, `codegen-units = 1`, `RUSTFLAGS="-C target-cpu=native"`)

## Shared ECS Benchmarks (Median Latency in Microseconds, Lower Is Better)

| # | Benchmark | Malphas Planar ECS (us) | Flecs v4.2.0 (us) | Bevy ECS 0.20.1 (us) | vs Flecs | vs Bevy | Float64 Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|
| 01 | `01_simple_insert_10k` | 160.01 | 245.37 | 620.98 | **1.53x** | **3.88x** | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 96.76 | 39.66 | 260.03 | 0.41x | **2.69x** | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 2.44 | 2.26 | 3.68 | 0.93x | **1.51x** | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.19 | 0.25 | 0.19 | **1.33x** | **1.02x** | `3626.0` (PASS) |
| 05 | `05_heavy_math_10k` | 9.44 | 22.45 | 27.30 | **2.38x** | **2.89x** | `13888.0` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.23 | 10.77 | 8.12 | **45.82x** | **34.57x** | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 16.52 | 16.68 | 119.25 | **1.01x** | **7.22x** | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 397.92 | 483.12 | 798.58 | **1.21x** | **2.01x** | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 34.24 | 41.02 | 64.86 | **1.20x** | **1.89x** | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 3.12 | 4.44 | 23.40 | **1.42x** | **7.49x** | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 0.92 | 4.33 | 4.94 | **4.70x** | **5.35x** | `2659995.0` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 179.82 | 883.05 | 628.64 | **4.91x** | **3.50x** | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 216.77 | 5479.56 | 421.01 | **25.28x** | **1.94x** | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 28.79 | 31.91 | 152.89 | **1.11x** | **5.31x** | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 63.24 | 57.62 | 71.26 | 0.91x | **1.13x** | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 18.02 | 18.61 | 51.24 | **1.03x** | **2.84x** | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 1.90 | 10.79 | 9.59 | **5.69x** | **5.05x** | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 1687.28 | 1784.49 | 3728.57 | **1.06x** | **2.21x** | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 95.16 | 125.32 | 204.65 | **1.32x** | **2.15x** | `4572323.0` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 77.03 | 81.51 | 124.11 | **1.06x** | **1.61x** | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 1063.85 | 1418.06 | 1485.25 | **1.33x** | **1.40x** | `3256555432.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 27.75 (164.06 KiB/f) | 64.79 (164.06 KiB/f) | 153.32 (164.06 KiB/f) | **2.34x** | **5.53x** | `600864.5` (PASS) |

Summary across `22` shared ECS benchmarks (`01`–`19`, `21`, `22`, `24`): Malphas Planar ECS leads Flecs v4.2.0 on **19/22** and Bevy ECS 0.20.1 on **22/22**.

## Engine Subsystems & Specialized Pools (Excluded from Core ECS Score)

These benchmarks measure specialized engine subsystems (`malphas_ecs` binary snapshots and `AnimRigPool` AoSoA SIMD skinning — which bypasses `EcsWorld` vs scalar component loops in Flecs/Bevy) and are intentionally separated from the core ECS scorecard above.

| # | Benchmark | Malphas (us) | Flecs v4.2.0 (us) | Bevy ECS 0.20.1 (us) | vs Flecs | vs Bevy | Float64 Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|
| 20 | `20_snapshot_roundtrip_50k` | 703.48 (2558.9 MB/s) | N/A* | N/A* | — | — | `25049499.4` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 404.65 | 1447.19 | 1538.88 | **3.58x** | **3.80x** | `60793.0` (PASS) |

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 159.13 / 160.01 / 170.57 | 244.80 / 245.37 / 267.02 | 586.06 / 620.98 / 642.65 |
| `02_batch_insert_10k` | 92.88 / 96.76 / 111.57 | 38.11 / 39.66 / 42.13 | 258.36 / 260.03 / 261.52 |
| `03_simple_iter_10k` | 2.34 / 2.44 / 2.98 | 2.25 / 2.26 / 2.26 | 3.67 / 3.68 / 3.88 |
| `04_frag_iter_26x64` | 0.18 / 0.19 / 0.23 | 0.25 / 0.25 / 0.31 | 0.17 / 0.19 / 0.24 |
| `05_heavy_math_10k` | 8.83 / 9.44 / 10.91 | 22.32 / 22.45 / 24.69 | 27.21 / 27.30 / 27.35 |
| `06_sparse_changed_2rdrs` | 0.21 / 0.23 / 0.37 | 10.76 / 10.77 / 14.09 | 8.10 / 8.12 / 8.16 |
| `07_hierarchy_4lvl_10k` | 16.11 / 16.52 / 27.43 | 16.63 / 16.68 / 17.61 | 118.06 / 119.25 / 122.28 |
| `08_add_remove_10k` | 390.23 / 397.92 / 441.33 | 476.28 / 483.12 / 491.09 | 792.00 / 798.58 / 799.90 |
| `09_random_lookup_10k` | 33.45 / 34.24 / 51.06 | 40.81 / 41.02 / 41.56 | 64.00 / 64.86 / 65.32 |
| `10_parallel_iter_64k` | 2.96 / 3.12 / 3.70 | 3.98 / 4.44 / 5.07 | 22.61 / 23.40 / 28.29 |
| `11_dynamic_blobs_10k` | 0.91 / 0.92 / 0.95 | 4.31 / 4.33 / 4.80 | 4.71 / 4.94 / 5.02 |
| `12_sparse_dontfrag_10k` | 171.89 / 179.82 / 184.21 | 872.33 / 883.05 / 960.39 | 622.98 / 628.64 / 642.42 |
| `13_mn_relations_10k` | 213.06 / 216.77 / 226.04 | 5389.57 / 5479.56 / 6256.82 | 417.25 / 421.01 / 422.74 |
| `14_deep_12lvl_dfs_10k` | 28.73 / 28.79 / 28.99 | 31.24 / 31.91 / 36.26 | 150.16 / 152.89 / 155.73 |
| `15_scale_iter_100k` | 62.31 / 63.24 / 64.01 | 55.78 / 57.62 / 61.82 | 70.18 / 71.26 / 75.12 |
| `16_scale_parallel_250k` | 16.37 / 18.02 / 21.84 | 17.48 / 18.61 / 24.89 | 50.39 / 51.24 / 67.14 |
| `17_sparse_changed_uniform_1pct` | 1.85 / 1.90 / 1.91 | 10.77 / 10.79 / 11.31 | 9.46 / 9.59 / 9.90 |
| `18_churn_spawn_despawn_50k` | 1657.20 / 1687.28 / 1698.29 | 1754.40 / 1784.49 / 1799.81 | 3634.24 / 3728.57 / 3914.05 |
| `19_mixed_frame_sim_50k` | 93.25 / 95.16 / 95.57 | 122.85 / 125.32 / 130.11 | 202.20 / 204.65 / 207.66 |
| `20_snapshot_roundtrip_50k` | 680.17 / 703.48 / 705.82 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 76.40 / 77.03 / 79.40 | 81.19 / 81.51 / 81.72 | 123.24 / 124.11 / 128.56 |
| `22_dirty_tile_broadphase_spatial_50k` | 1050.76 / 1063.85 / 1073.65 | 1370.50 / 1418.06 / 1473.26 | 1444.70 / 1485.25 / 1518.80 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 396.93 / 404.65 / 408.57 | 1430.06 / 1447.19 / 1464.07 | 1524.98 / 1538.88 / 1546.72 |
| `24_ecs_to_gpu_scene_mirror_100k` | 26.68 / 27.75 / 31.00 | 57.38 / 64.79 / 69.07 | 145.49 / 153.32 / 161.65 |

## Methodological Caveats & Fairness Rules

- **Identical Workload & Post-Loop Checksum Gate**: Every shared benchmark executes the exact same initial data and math (including identical Cody-Waite + minimax `fast_sincos` on `05` and `24`). Iteration benchmarks (`03`, `04`, `05`, `11`, `15`) compute Float64 checksums **after** the timed loop so serial `vaddsd` reductions never inhibit compiler auto-vectorization in Flecs or Bevy. `bench/run_all.py` fails loudly if any checksum diverges beyond `rel_tol=1e-5` / `abs_tol=1e-2`.
- **Idiomatic Fast Paths & Threadpool Parity for Competitors**: Flecs v4.2.0 runs with `ecs_dim` pre-sizing, `ecs_new_w_table` direct archetype creation (zero intermediate table moves on `01`, `18`, `24`), `EcsQueryCacheAuto`, `restrict` pointers, `ecs_bulk_init`, `EcsDontFragment` + `ecs_ensure` + `ecs_get_sparse_id` (`12`), O(1) `ecs_get_target` (`13`), non-fragmenting `EcsParent` + `EcsParentDepth` + `EcsQueryGroupByOrdered` (`07`, `14`, `19`), `ecs_readonly_begin/end` (`19`), and the **identical 6-thread C11 spin-pool** via Flecs's official `ecs_worker_iter`/`ecs_worker_next` API (`10`, `16`) under `-O3 -march=native -fno-math-errno -DNDEBUG -DFLECS_NDEBUG -flto=auto`. Bevy 0.20.1 runs with `contiguous_iter_mut`, `contiguous_par_iter_mut`, pre-sized `Vec::with_capacity`, `ChildOf`/`Children`, `Query::get`, `#[component(storage = "SparseSet")]`, `CommandQueue`, and `ComputeTaskPool(6)` under `--release` + `target-cpu=native` + thin LTO.
- **Change-Detection Granularity (`06` Clustered vs `17` Uniform 1%)**: Both benchmarks mutate 1% of 10,000 entities and verify 2 independent non-destructive readers (`r1 == r2 > 0` plus full 10k `WorldPos.x` checksum). Bevy tracks per-entity `ComponentTicks` (8 B/entity), Malphas tracks 8-wide SIMD tile epochs (0.5 B/entity, visiting 13 tiles = 104 entities in `06` and 100 tiles = 800 entities in `17`), and Flecs tracks table-level `EcsQueryDetectChanges` (visiting the full 10k table with vectorizable `float` per-table sums). Reporting both clustered (`06`) and uniformly scattered (`17`) patterns exposes this architectural trade-off transparently.
- **L2/L3/DRAM Scale Regime (`15_scale_iter_100k`, `16_scale_parallel_250k`)**: At 100k–250k entities (~2.4–6.0 MB working sets), throughput becomes memory-bandwidth bound rather than L1 compute-bound; with identical spin-pool dispatch (`ecs_worker_iter`), Flecs and Malphas converge near hardware memory-bandwidth parity.
- **Heterogeneous Dynamic Structs (`11_dynamic_blobs_10k`)**: 10,000 entities across 4 heterogeneous archetypes carrying variable-size user components (`Blob4` 4 B, `Blob12` 12 B, `Blob32` 32 B, `Blob64` 64 B), updating `Blob4.a += Blob64.v[0]` for 500 iterations. Flecs and Bevy store each struct in AoS table columns (`Blob64` streams 64 B/entity); Malphas auto-routes scalar POD structs (`BenchBlob64` with 16 scalar fields) to True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA` + `ecs_arch_planar_view[T]`), reading only leaf `v0` (4 B/entity instead of 64 B/entity).
- **Complex 24-Component Hot/Cold Entities (`21_complex_entity_24comp_hot_cold_50k`)**: 50,000 entities carrying 24 distinct components (~416 B/entity: 6 Hot = 76 B, 4 Medium = 32 B, 14 Cold = 304 B). Note that Flecs and Bevy are columnar archetype ECSes and **already skip reading the 14 Cold columns during Phase (a)**; Malphas's margin here comes from Per-Field SoA (`AabbExt.{x,y,z}`, `Health.cur`/`Stamina.cur` with zero `.max` pollution) and compact hot-slab TLB/cache footprint (`Cold[T]` sibling chunks).
- **Incremental Spatial Broadphase (`22_dirty_tile_broadphase_spatial_50k`)**: ~85–90% of wall-clock time is spent inside the spatial grid queries rather than ECS iteration; Malphas uses its built-in doubly-linked 32B `Aabb32` `SpatialGrid` (`src/ecs/spatial.mojo`) + dirty-tile CTZ sync, while Flecs and Bevy use a singly-linked uniform hash grid with equivalent 15% Fat-AABB margin and match exact overlap count + ID sum + per-query ID XOR.
- **Skeletal Hierarchy Skinning (`23_skeletal_hierarchy_skinning_2k_rigs`, Subsystem Table)**: Excluded from the core ECS scorecard because Malphas evaluates its dedicated AoSoA 8-rigs-wide SIMD `AnimRigPool` (`src/ecs/anim.mojo`, outside `EcsWorld`) against scalar 1-rig-at-a-time ECS component loops in Flecs and Bevy.
- **ECS-to-GPU Scene Mirror (`24_ecs_to_gpu_scene_mirror_100k`)**: Mutates a contiguous 8-aligned rotating 2% batch (`2,000` entities) + 100 transient despawn/respawns into an `80 B` `DirtyXformPacket` ring (`164.06 KiB/frame`). **Pattern caveat**: contiguous 8-aligned mutations represent the ideal case for Malphas's 8-wide dirty tiles (0% false positives); uniformly scattered 2% mutations would emit up to 8x more tile candidates in Malphas.
- **M:N Relationships (`13_mn_relations_10k`)**: Flecs uses `EcsDontFragment` pairs with O(1) `ecs_get_target` wildcard checks and automatic target-delete cleanup; Malphas uses its bidirectional intrusive `RelationStore`; Bevy lacks built-in M:N pair relations and uses `LikesTargets(Vec<Entity>)` + `HashSet` retain. All three verify identical pre- and post-delete edge counts.
- **Binary World Snapshot (`20_snapshot_roundtrip_50k`, Subsystem Table)**: Marked `N/A*` for Flecs and Bevy because neither provides an equivalent zero-schema raw planar binary world snapshot/restore API out of the box (Flecs targets JSON; Bevy `DynamicScene` uses reflection/RON).
- **Full Machine-Readable Data**: See [`baseline_linux_x86_64.json`](baseline_linux_x86_64.json) for raw per-trial samples and exact metadata.
