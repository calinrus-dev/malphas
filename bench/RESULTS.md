# Malphas Planar ECS Benchmark Results

Generated: `2026-12-15T10:01:14Z` | Commit: `61eac26` | Mode: `full` (`5` pinned trials per engine) | Checksums: **100% PASS**

## Test Environment

- **CPU**: `12th Gen Intel(R) Core(TM) i7-12700H` (`20` logical CPUs; pinned via `taskset -c 0,2,4,6,8,10` to physical P-cores)
- **Memory / OS**: `15.3 GiB` RAM | `Linux 7.3.8-1-cachyos` (`x86_64`)
- **Malphas Planar ECS (`malphas_ecs`)**: `Mojo 1.2.0 (2016d0cd)` (`mojo build -I src --emit shared-lib`; standalone `ecs.types` with zero `abi.host` coupling)
- **Flecs v4.2.0**: `gcc (GCC) 16.2.1 20261122` (`-O3 -march=native -DNDEBUG -DFLECS_NDEBUG -flto=auto -std=gnu11`)
- **Bevy ECS 0.20.1**: `rustc 1.100.1 (20ddd0171 2026-11-25)` (`--release`, `lto = "thin"`, `codegen-units = 1`, `RUSTFLAGS="-C target-cpu=native"`)

## Head-to-Head Comparison (Median Latency in Microseconds, Lower Is Better)

| # | Benchmark | Malphas Planar ECS (us) | Flecs v4.2.0 (us) | Bevy ECS 0.20.1 (us) | vs Flecs | vs Bevy | Float64 Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|
| 01 | `01_simple_insert_10k` | 164.24 | 833.01 | 620.22 | **5.07x** | **3.78x** | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 89.61 | 109.51 | 341.67 | **1.22x** | **3.81x** | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 2.36 | 2.74 | 3.67 | **1.16x** | **1.56x** | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.23 | 1.00 | 0.97 | **4.26x** | **4.12x** | `14267380.4` (PASS) |
| 05 | `05_heavy_math_10k` | 8.51 | 27.19 | 52.91 | **3.20x** | **6.22x** | `28494272.6` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.21 | 10.83 | 8.17 | **50.60x** | **38.18x** | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 13.28 | 166.95 | 122.42 | **12.57x** | **9.22x** | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 390.94 | 489.10 | 798.40 | **1.25x** | **2.04x** | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 34.40 | 41.67 | 65.09 | **1.21x** | **1.89x** | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 7.52 | 16.18 | 23.59 | **2.15x** | **3.14x** | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 1.43 | 5.48 | 6.23 | **3.82x** | **4.35x** | `706247501.1` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 175.30 | 1141.61 | 627.10 | **6.51x** | **3.58x** | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 217.37 | 47560.25 | 420.35 | **218.79x** | **1.93x** | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 36.36 | 663.45 | 150.82 | **18.24x** | **4.15x** | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 63.20 | 63.55 | 69.77 | **1.01x** | **1.10x** | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 26.88 | 34.01 | 52.84 | **1.27x** | **1.97x** | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 1.95 | 10.93 | 9.54 | **5.62x** | **4.90x** | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 1659.65 | 6318.41 | 3700.56 | **3.81x** | **2.23x** | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 92.67 | 315.16 | 203.20 | **3.40x** | **2.19x** | `4572323.0` (PASS) |
| 20 | `20_snapshot_roundtrip_50k` | 709.62 (2536.7 MB/s) | N/A* | N/A* | — | — | `25049499.4` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 77.33 | 89.04 | 126.53 | **1.15x** | **1.64x** | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 1192.20 | 1371.03 | 1475.25 | **1.15x** | **1.24x** | `3256555432.0` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 405.73 | 1473.02 | 1520.34 | **3.63x** | **3.75x** | `60793.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 27.56 (164.06 KiB/f) | 72.91 (164.06 KiB/f) | 146.00 (164.06 KiB/f) | **2.65x** | **5.30x** | `600864.5` (PASS) |

Summary across `23` shared benchmarks (`01`–`19`, `21`–`24`): Malphas Planar ECS leads Flecs v4.2.0 on **23/23** and Bevy ECS 0.20.1 on **23/23**.

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 154.43 / 164.24 / 177.23 | 828.70 / 833.01 / 850.51 | 576.39 / 620.22 / 659.38 |
| `02_batch_insert_10k` | 87.25 / 89.61 / 102.79 | 108.47 / 109.51 / 113.34 | 326.71 / 341.67 / 346.78 |
| `03_simple_iter_10k` | 2.32 / 2.36 / 2.52 | 2.72 / 2.74 / 2.77 | 3.51 / 3.67 / 3.70 |
| `04_frag_iter_26x64` | 0.22 / 0.23 / 0.27 | 1.00 / 1.00 / 1.01 | 0.97 / 0.97 / 1.00 |
| `05_heavy_math_10k` | 8.44 / 8.51 / 8.92 | 27.10 / 27.19 / 27.48 | 51.68 / 52.91 / 53.07 |
| `06_sparse_changed_2rdrs` | 0.21 / 0.21 / 0.22 | 10.79 / 10.83 / 10.88 | 8.09 / 8.17 / 8.23 |
| `07_hierarchy_4lvl_10k` | 13.04 / 13.28 / 14.08 | 163.36 / 166.95 / 167.74 | 119.84 / 122.42 / 154.75 |
| `08_add_remove_10k` | 385.84 / 390.94 / 394.18 | 486.76 / 489.10 / 502.30 | 793.09 / 798.40 / 802.90 |
| `09_random_lookup_10k` | 33.43 / 34.40 / 34.47 | 41.45 / 41.67 / 41.97 | 64.40 / 65.09 / 65.65 |
| `10_parallel_iter_64k` | 7.06 / 7.52 / 7.89 | 15.69 / 16.18 / 16.38 | 23.09 / 23.59 / 23.73 |
| `11_dynamic_blobs_10k` | 1.43 / 1.43 / 1.47 | 5.45 / 5.48 / 5.67 | 5.98 / 6.23 / 6.60 |
| `12_sparse_dontfrag_10k` | 170.91 / 175.30 / 176.97 | 1136.88 / 1141.61 / 1152.57 | 624.07 / 627.10 / 644.65 |
| `13_mn_relations_10k` | 202.98 / 217.37 / 222.71 | 46744.46 / 47560.25 / 56392.21 | 414.98 / 420.35 / 424.00 |
| `14_deep_12lvl_dfs_10k` | 35.19 / 36.36 / 36.66 | 654.17 / 663.45 / 675.05 | 148.89 / 150.82 / 151.84 |
| `15_scale_iter_100k` | 62.59 / 63.20 / 63.75 | 57.82 / 63.55 / 64.56 | 67.86 / 69.77 / 70.73 |
| `16_scale_parallel_250k` | 25.90 / 26.88 / 27.22 | 30.23 / 34.01 / 34.63 | 49.87 / 52.84 / 58.18 |
| `17_sparse_changed_uniform_1pct` | 1.92 / 1.95 / 2.07 | 10.83 / 10.93 / 11.83 | 9.44 / 9.54 / 9.63 |
| `18_churn_spawn_despawn_50k` | 1650.98 / 1659.65 / 1694.79 | 6260.94 / 6318.41 / 6386.78 | 3666.39 / 3700.56 / 3794.13 |
| `19_mixed_frame_sim_50k` | 92.51 / 92.67 / 94.04 | 314.56 / 315.16 / 348.29 | 200.10 / 203.20 / 207.18 |
| `20_snapshot_roundtrip_50k` | 690.65 / 709.62 / 714.28 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 76.18 / 77.33 / 88.23 | 88.50 / 89.04 / 114.31 | 120.38 / 126.53 / 129.32 |
| `22_dirty_tile_broadphase_spatial_50k` | 1181.40 / 1192.20 / 1207.24 | 1370.54 / 1371.03 / 1402.58 | 1452.90 / 1475.25 / 1496.32 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 398.45 / 405.73 / 416.44 | 1462.33 / 1473.02 / 1475.59 | 1517.60 / 1520.34 / 1525.37 |
| `24_ecs_to_gpu_scene_mirror_100k` | 25.84 / 27.56 / 29.46 | 71.53 / 72.91 / 82.30 | 144.38 / 146.00 / 150.72 |

## Hardware Counter Telemetry (`--perf`, `21_complex_entity_24comp_hot_cold_50k`)

- **Status**: Graceful fallback — 'perf' binary not found in PATH (kernel perf_event_paranoid=2).
- **To enable on Linux**: install `perf` and lower `/proc/sys/kernel/perf_event_paranoid` (e.g., `sudo sysctl kernel.perf_event_paranoid=1`), then re-run `python3 bench/run_all.py --full --perf`.

## Methodological Caveats & Fairness Rules

- **Identical Workload & Checksum Gate**: Every shared benchmark (`01`–`19`, `21`–`24`) executes the exact same initial data, math (including identical Cody-Waite + minimax `fast_sincos` on `05` and `24`), and post-run Float64 verification across all three engines. `bench/run_all.py` fails loudly if any checksum diverges beyond `rel_tol=1e-5` / `abs_tol=1e-2`.
- **Idiomatic Fast Paths for Competitors**: Flecs runs with `EcsQueryCacheAuto`, `ecs_bulk_init`, `EcsSparse`, `EcsDontFragment`, `EcsCascade | EcsUp`, `ecs_readonly_begin/end` (stage-deferred commands), and `ecs_set_threads(6)` under `-O3 -march=native -DNDEBUG -DFLECS_NDEBUG -flto=auto`. Bevy 0.20.1 runs with `contiguous_iter_mut`, `contiguous_par_iter_mut`, `ChildOf`/`Children`, `Query::get`, `#[component(storage = "SparseSet")]`, `CommandQueue`, and `ComputeTaskPool(6)` under `--release` + `target-cpu=native` + thin LTO.
- **Change-Detection Granularity (`06` Clustered vs `17` Uniform 1%)**: Both benchmarks mutate 1% of 10,000 entities and verify 2 independent non-destructive readers (`r1 == r2 > 0` plus full 10k `WorldPos.x` checksum). Bevy tracks per-entity `ComponentTicks` (8 B/entity), Malphas tracks 8-wide SIMD tile epochs (0.5 B/entity, visiting 13 tiles = 104 entities in `06` and 100 tiles = 800 entities in `17`), and Flecs tracks table-level `EcsQueryDetectChanges` (visiting the full 10k table). Reporting both clustered (`06`) and uniformly scattered (`17`) patterns exposes this architectural trade-off transparently.
- **L2/L3/DRAM Scale Regime (`15_scale_iter_100k`, `16_scale_parallel_250k`)**: At 100k–250k entities (~2.4–6.0 MB working sets), throughput becomes memory-bandwidth bound rather than L1 compute-bound. Malphas replaces per-tile epoch loops during full-chunk sweeps with O(1) `uniform_epoch` in `SlabHeader` and walks contiguous per-archetype slab pointer arrays instead of linked lists.
- **Heterogeneous Dynamic Structs (`11_dynamic_blobs_10k`)**: 10,000 entities across 4 heterogeneous archetypes carrying variable-size user components (`Blob4` 4 B, `Blob12` 12 B, `Blob32` 32 B, `Blob64` 64 B), updating `Blob4.a += Blob64.v[0]` for 500 iterations. Flecs and Bevy store each struct in AoS table columns (`Blob64` streams 64 B/entity); Malphas auto-routes all 4 scalar POD structs to True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA` + `ecs_arch_planar_view[T]`), storing all 16 leaves of `Blob64` in separate 64B-aligned SIMD `W = 8` columns so the sweep reads only `v0` (4 B/entity instead of 64 B/entity).
- **Complex 24-Component Hot/Cold Entities (`21_complex_entity_24comp_hot_cold_50k`)**: 50,000 entities carrying 24 distinct components (~416 B/entity: 6 Hot = 76 B, 4 Medium = 32 B, 14 Cold = 304 B). Each of 100 measured frames executes (a) 100% hot spatial integration (`Pos += Vel * dt; WorldPos = Pos + AabbExt * 0.5`), (b) 10% medium gameplay tick (every 10th entity: `Health.cur += Stamina.cur * 0.001`), and (c) 0.5% cold tick (every 200th entity: `Inventory.slots[0] += 1.0`). Flecs and Bevy store each component in a separate AoS table column; Malphas separates its 14 `Cold[T]` (`STORAGE_TABLE_COLD`) components into sibling `cold_slab_ptr` chunks while auto-routing all 7 Hot/Medium user structs (`BenchRotQuat`, `BenchScale`, `BenchAabbExt`, `BenchHealth`, `BenchStamina`, `BenchCooldown`, `BenchAiState`) to True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA` + `PlanarView[T]`) for fused 64B-aligned AVX2 `W = 8` sweeps over `AabbExt.{x,y,z}` and zero `.max` cache-line pollution on `Health.cur`/`Stamina.cur`.
- **Incremental Spatial Broadphase (`22_dirty_tile_broadphase_spatial_50k`)**: 50,000 entities in `[0, 200)^3` with `Pos` + `HalfExtent` (`0.5..1.5`). Over 30 measured frames, 5% (`2,500`/frame, rotating batch) move by `(0.05, -0.03, 0.04)` and update the spatial index incrementally with a 15% Fat-AABB margin (avoiding cell re-bucketing while inside fat bounds), followed by 2,000 deterministic `4x4x4` AABB overlap queries. Malphas uses `src/ecs/spatial.mojo` (`SpatialGrid` with packed 32B `Aabb32` tight/fat arrays — 2 per 64B cache line — plus `PlanarView[BenchHalfExtent]`/`PlanarView[BenchSpatialSlot]` dirty-tile sync); Flecs and Bevy use an idiomatic uniform spatial hash grid with equivalent 15% Fat-AABB margin and change-detection updates. All 3 engines match exact overlap count + ID sum + per-query ID XOR.
- **Skeletal Hierarchy Skinning (`23_skeletal_hierarchy_skinning_2k_rigs`)**: 2,000 character rigs x 64 topological bones (`128,000` joints, depth 8–11, 2 keyframes with shortest-path quaternion NLERP sign flips). Every frame frustum-culls all 2,000 rigs (exact 60% = 1,200 visible = 76,800 evaluated joints; 40% = 800 culled) and writes sequential `Mat3x4` (`48 B`) palettes into a `6.14 MB` buffer. Malphas uses `src/ecs/anim.mojo` (`AnimRigPool` + `anim_cull_rigs_frustum_simd` + `anim_evaluate_visible_rigs_simd`, evaluating 8 visible rigs simultaneously in SIMD); Flecs and Bevy store rig state in ECS components and evaluate the exact same math into contiguous palette slices.
- **ECS-to-GPU Scene Mirror (`24_ecs_to_gpu_scene_mirror_100k`)**: 100,000 renderable entities (`Pos`, `Yaw`, `Scale`, 32-bit `GpuSlot`, `MeshId`, `MatId`). Each of 50 measured frames mutates 2% (`2,000` rotating 8-aligned entities) + despawns 100 and respawns 100 transient renderables, then packs all 2,100 dirty entities sequentially write-only into a double-buffered `80 B` `DirtyXformPacket` `UploadRing[2]` (`164.06 KiB/frame`) using identical Cody-Waite `fast_sincos`. Malphas uses `src/rhi/planner.mojo` (`rhi_pack_dirty_xform_packets` over `DIRTY_CH_XFORM`/`DIRTY_CH_RENDER` + 32-bit `gpu_slot` + 8-wide SIMD `sincos_tile`); Flecs uses `EcsQueryDetectChanges` + `DirtyMark`; Bevy uses `Or<(Changed<RenderTransform>, Added<RenderTransform>)>`.
- **M:N Relationships (`13_mn_relations_10k`)**: Flecs uses native `EcsDontFragment` pairs with automatic target-delete cleanup; Malphas uses its bidirectional M:N `RelationStore`; Bevy lacks built-in M:N pair relations and uses the standard `LikesTargets(Vec<Entity>)` + `HashSet` retain pattern. All three verify identical pre- and post-delete edge counts.
- **Binary World Snapshot (`20_snapshot_roundtrip_50k`)**: Marked `N/A*` for Flecs and Bevy because neither provides an equivalent zero-schema raw planar binary world snapshot/restore API out of the box (Flecs's built-in serializer targets text/JSON; Bevy's `DynamicScene` requires reflection/RON serialization). Throughput reports decimal payload `MB/s` (`written_bytes / roundtrip_us`, covering full save + deserialize + exact Float64 verification of 50,000 entities).
- **Full Machine-Readable Data**: See [`baseline_linux_x86_64.json`](baseline_linux_x86_64.json) for raw per-trial samples and exact metadata.
