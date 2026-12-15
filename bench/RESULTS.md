# Malphas Planar ECS Benchmark Results

Generated: `2026-12-15T13:19:13Z` | Commit: `30d1627` | Mode: `full` (`5` pinned trials per engine) | Checksums: **100% PASS**

## Test Environment

- **CPU**: `12th Gen Intel(R) Core(TM) i7-12700H` (`20` logical CPUs; pinned via `taskset -c 0,2,4,6,8,10` to physical P-cores)
- **Memory / OS**: `15.3 GiB` RAM | `Linux 7.3.8-1-cachyos` (`x86_64`)
- **Malphas Planar ECS (`malphas_ecs`)**: `Mojo 1.2.0 (2016d0cd)` (`mojo build -I src --emit shared-lib`; standalone `ecs.types` with zero `abi.host` coupling)
- **Flecs v4.2.0**: `gcc (GCC) 16.2.1 20261122` (`-O3 -march=native -fno-math-errno -DNDEBUG -DFLECS_NDEBUG -flto=auto -std=gnu11`)
- **Bevy ECS 0.20.1**: `rustc 1.100.1 (20ddd0171 2026-11-25)` (`--release`, `lto = "thin"`, `codegen-units = 1`, `RUSTFLAGS="-C target-cpu=native"`)

## Shared ECS Benchmarks (Median Latency in Microseconds, Lower Is Better)

| # | Benchmark | Malphas Planar ECS (us) | Flecs v4.2.0 (us) | Bevy ECS 0.20.1 (us) | vs Flecs | vs Bevy | Float64 Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|
| 01 | `01_simple_insert_10k` | 172.13 | 293.08 | 688.69 | **1.70x** | **4.00x** | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 104.56 | 70.40 | 270.81 | 0.67x | **2.59x** | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 2.70 | 2.35 | 3.77 | 0.87x | **1.39x** | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.28 | 0.28 | 0.21 | 1.00x | 0.75x | `3626.0` (PASS) |
| 05 | `05_heavy_math_10k` | 9.90 | 23.01 | 27.55 | **2.32x** | **2.78x** | `13888.0` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.22 | 10.83 | 8.19 | **48.56x** | **36.73x** | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 14.28 | 16.86 | 125.29 | **1.18x** | **8.77x** | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 402.35 | 483.14 | 806.90 | **1.20x** | **2.01x** | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 34.89 | 41.69 | 64.61 | **1.19x** | **1.85x** | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 8.79 | 5.94 | 25.53 | 0.68x | **2.91x** | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 0.99 | 4.78 | 5.35 | **4.85x** | **5.43x** | `2659995.0` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 174.25 | 881.32 | 648.86 | **5.06x** | **3.72x** | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 211.76 | 8255.64 | 422.21 | **38.98x** | **1.99x** | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 37.69 | 32.41 | 155.49 | 0.86x | **4.13x** | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 69.43 | 65.70 | 91.04 | 0.95x | **1.31x** | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 33.41 | 27.94 | 58.67 | 0.84x | **1.76x** | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 1.94 | 10.85 | 9.98 | **5.59x** | **5.14x** | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 1639.36 | 1877.41 | 3986.90 | **1.15x** | **2.43x** | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 95.90 | 130.53 | 225.34 | **1.36x** | **2.35x** | `4572323.0` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 87.28 | 91.33 | 137.78 | **1.05x** | **1.58x** | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 2212.17 | 1921.56 | 2172.30 | 0.87x | 0.98x | `3256555432.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 33.90 (164.06 KiB/f) | 61.11 (164.06 KiB/f) | 157.77 (164.06 KiB/f) | **1.80x** | **4.65x** | `600864.5` (PASS) |

Summary across `22` shared ECS benchmarks (`01`–`19`, `21`, `22`, `24`): Malphas Planar ECS leads Flecs v4.2.0 on **14/22** and Bevy ECS 0.20.1 on **20/22**.

## Engine Subsystems & Specialized Pools (Excluded from Core ECS Score)

These benchmarks measure specialized engine subsystems (`malphas_ecs` binary snapshots and `AnimRigPool` AoSoA SIMD skinning — which bypasses `EcsWorld` vs scalar component loops in Flecs/Bevy) and are intentionally separated from the core ECS scorecard above.

| # | Benchmark | Malphas (us) | Flecs v4.2.0 (us) | Bevy ECS 0.20.1 (us) | vs Flecs | vs Bevy | Float64 Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|
| 20 | `20_snapshot_roundtrip_50k` | 854.35 (2107.0 MB/s) | N/A* | N/A* | — | — | `25049499.4` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 413.69 | 1499.40 | 1661.67 | **3.62x** | **4.02x** | `60793.0` (PASS) |

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 169.21 / 172.13 / 182.33 | 256.86 / 293.08 / 310.75 | 672.17 / 688.69 / 787.88 |
| `02_batch_insert_10k` | 91.18 / 104.56 / 131.09 | 58.94 / 70.40 / 81.88 | 261.79 / 270.81 / 334.10 |
| `03_simple_iter_10k` | 2.35 / 2.70 / 2.91 | 2.33 / 2.35 / 2.84 | 3.75 / 3.77 / 4.36 |
| `04_frag_iter_26x64` | 0.23 / 0.28 / 0.29 | 0.25 / 0.28 / 0.31 | 0.17 / 0.21 / 0.28 |
| `05_heavy_math_10k` | 8.75 / 9.90 / 10.49 | 22.45 / 23.01 / 23.24 | 27.41 / 27.55 / 29.40 |
| `06_sparse_changed_2rdrs` | 0.21 / 0.22 / 0.25 | 10.77 / 10.83 / 11.61 | 8.14 / 8.19 / 8.39 |
| `07_hierarchy_4lvl_10k` | 13.74 / 14.28 / 16.13 | 16.68 / 16.86 / 17.27 | 120.62 / 125.29 / 127.73 |
| `08_add_remove_10k` | 388.37 / 402.35 / 408.13 | 475.03 / 483.14 / 514.77 | 803.71 / 806.90 / 821.03 |
| `09_random_lookup_10k` | 33.87 / 34.89 / 37.92 | 41.02 / 41.69 / 44.20 | 64.22 / 64.61 / 66.18 |
| `10_parallel_iter_64k` | 8.16 / 8.79 / 9.32 | 5.24 / 5.94 / 23.29 | 24.37 / 25.53 / 26.68 |
| `11_dynamic_blobs_10k` | 0.96 / 0.99 / 1.03 | 4.44 / 4.78 / 5.10 | 4.86 / 5.35 / 5.71 |
| `12_sparse_dontfrag_10k` | 171.67 / 174.25 / 187.68 | 871.90 / 881.32 / 886.35 | 637.50 / 648.86 / 685.37 |
| `13_mn_relations_10k` | 209.16 / 211.76 / 235.52 | 7189.45 / 8255.64 / 8740.60 | 420.61 / 422.21 / 427.00 |
| `14_deep_12lvl_dfs_10k` | 35.70 / 37.69 / 40.49 | 31.30 / 32.41 / 33.24 | 151.62 / 155.49 / 167.07 |
| `15_scale_iter_100k` | 65.80 / 69.43 / 72.94 | 60.69 / 65.70 / 72.69 | 84.83 / 91.04 / 96.02 |
| `16_scale_parallel_250k` | 31.12 / 33.41 / 36.88 | 20.06 / 27.94 / 42.63 | 56.28 / 58.67 / 78.90 |
| `17_sparse_changed_uniform_1pct` | 1.89 / 1.94 / 2.24 | 10.83 / 10.85 / 11.41 | 9.54 / 9.98 / 10.15 |
| `18_churn_spawn_despawn_50k` | 1597.85 / 1639.36 / 1658.53 | 1804.16 / 1877.41 / 1911.30 | 3927.55 / 3986.90 / 4761.48 |
| `19_mixed_frame_sim_50k` | 93.85 / 95.90 / 108.87 | 127.23 / 130.53 / 149.70 | 211.05 / 225.34 / 237.93 |
| `20_snapshot_roundtrip_50k` | 724.29 / 854.35 / 987.25 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 82.76 / 87.28 / 91.40 | 88.52 / 91.33 / 113.09 | 128.78 / 137.78 / 142.35 |
| `22_dirty_tile_broadphase_spatial_50k` | 1976.04 / 2212.17 / 2930.96 | 1819.15 / 1921.56 / 2140.39 | 2036.45 / 2172.30 / 2306.91 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 400.75 / 413.69 / 441.23 | 1467.58 / 1499.40 / 1526.07 | 1638.66 / 1661.67 / 1708.27 |
| `24_ecs_to_gpu_scene_mirror_100k` | 26.29 / 33.90 / 56.66 | 57.57 / 61.11 / 72.01 | 152.78 / 157.77 / 180.90 |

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
