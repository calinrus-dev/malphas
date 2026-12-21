# Malphas Planar ECS Benchmark Results

Generated `2026-12-21T21:43:25Z` at `2ca29f00f2b35ea7ecd105a10c354425332e46a3` (clean working tree).
Each engine ran 18 rounds with seed `0` and verified CPU list `0,2,4,6,8,10`. Build mode was build from source.

## Test Environment

- 12th Gen Intel(R) Core(TM) i7-12700H (20 logical CPUs), 15.3 GiB RAM, Linux 7.3.9-1-cachyos (x86_64)
- Malphas Planar ECS with `Mojo 1.3.0 (421b1046)`
- Flecs v4.2.0 with `gcc (GCC) 16.2.1 20261122`
- Bevy ECS 0.20.1 with `rustc 1.100.1 (20ddd0171 2026-11-25)`

## Shared ECS Benchmarks

Lower median latency wins. Ratios divide each competitor's median by the Malphas median. Wins count rounds where Malphas was strictly faster than that competitor. Ties count for neither engine.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 01 | `01_simple_insert_10k` | 169.68050 | 249.97250 | 629.82300 | **1.47x** | **3.71x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 17.74300 | 41.17300 | 258.95100 | **2.32x** | **14.59x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 2.37200 | 2.25675 | 3.70575 | 0.95x | **1.56x** | 0/18 | 18/18 | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.17450 | 0.25075 | 0.21405 | **1.44x** | **1.23x** | 18/18 | 14/18 | `3626.0` (PASS) |
| 05 | `05_heavy_math_10k` | 9.57700 | 22.93110 | 27.35290 | **2.39x** | **2.86x** | 18/18 | 18/18 | `13888.0` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.18650 | 10.77020 | 8.11745 | **57.75x** | **43.53x** | 18/18 | 18/18 | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 20.33500 | 16.68480 | 121.50875 | 0.82x | **5.98x** | 0/18 | 18/18 | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 458.48300 | 480.32300 | 796.92350 | **1.05x** | **1.74x** | 16/18 | 18/18 | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 39.32100 | 41.16265 | 64.35370 | **1.05x** | **1.64x** | 17/18 | 18/18 | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 3.20950 | 4.35085 | 23.51525 | **1.36x** | **7.33x** | 18/18 | 18/18 | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 0.93350 | 4.36400 | 4.98500 | **4.67x** | **5.34x** | 18/18 | 18/18 | `2659995.0` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 260.45700 | 878.39750 | 638.06200 | **3.37x** | **2.45x** | 18/18 | 18/18 | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 246.90350 | 5671.69300 | 426.10450 | **22.97x** | **1.73x** | 18/18 | 18/18 | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 29.25000 | 31.50690 | 150.71505 | **1.08x** | **5.15x** | 17/18 | 18/18 | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 62.73500 | 57.61865 | 73.39950 | 0.92x | **1.17x** | 0/18 | 18/18 | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 18.42250 | 19.53450 | 54.56635 | **1.06x** | **2.96x** | 12/18 | 18/18 | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 2.20800 | 10.78880 | 9.34980 | **4.89x** | **4.23x** | 18/18 | 18/18 | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 1768.78350 | 1803.08000 | 3710.72550 | **1.02x** | **2.10x** | 16/18 | 18/18 | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 105.89800 | 125.49955 | 205.04095 | **1.19x** | **1.94x** | 18/18 | 18/18 | `4572323.0` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 77.20400 | 91.43880 | 124.56760 | **1.18x** | **1.61x** | 18/18 | 18/18 | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 1135.92000 | 1400.17790 | 1464.48455 | **1.23x** | **1.29x** | 14/18 | 16/18 | `3256555432.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 28.81350 (164.06 KiB/f) | 57.47135 (164.06 KiB/f) | 135.78970 (164.06 KiB/f) | **1.99x** | **4.71x** | 18/18 | 18/18 | `600864.5` (PASS) |

Malphas recorded a lower median on **19/22** cases against Flecs and **22/22** against Bevy ECS.

## Engine Subsystems Excluded from the ECS Count

Case 20 uses a native Malphas snapshot. Case 23 compares the Malphas SIMD animation pool with scalar ECS loops in the other engines.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 20 | `20_snapshot_roundtrip_50k` | 804.12400 (2238.6 MB/s) | N/A* | N/A* | — | — | — | — | `25049499.4` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 401.98950 | 1438.39240 | 1532.40285 | **3.58x** | **3.81x** | 18/18 | 18/18 | `60793.0` (PASS) |

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 163.3870 / 169.68050 / 184.7381 | 225.7500 / 249.97250 / 265.5709 | 589.8940 / 629.82300 / 660.8396 |
| `02_batch_insert_10k` | 15.3720 / 17.74300 / 19.3235 | 37.4890 / 41.17300 / 49.7411 | 249.4420 / 258.95100 / 305.2474 |
| `03_simple_iter_10k` | 2.2790 / 2.37200 / 2.8230 | 2.2466 / 2.25675 / 2.2811 | 3.6671 / 3.70575 / 4.2542 |
| `04_frag_iter_26x64` | 0.1490 / 0.17450 / 0.2149 | 0.2384 / 0.25075 / 0.2790 | 0.1664 / 0.21405 / 0.2698 |
| `05_heavy_math_10k` | 9.0840 / 9.57700 / 11.2035 | 22.3565 / 22.93110 / 23.4748 | 27.1827 / 27.35290 / 29.1831 |
| `06_sparse_changed_2rdrs` | 0.1820 / 0.18650 / 0.2043 | 10.7345 / 10.77020 / 11.8523 | 8.0804 / 8.11745 / 8.2507 |
| `07_hierarchy_4lvl_10k` | 19.1200 / 20.33500 / 22.6279 | 16.6083 / 16.68480 / 18.4303 | 118.7573 / 121.50875 / 125.3749 |
| `08_add_remove_10k` | 450.7540 / 458.48300 / 488.0437 | 472.2990 / 480.32300 / 489.1894 | 792.7000 / 796.92350 / 809.6216 |
| `09_random_lookup_10k` | 39.1920 / 39.32100 / 40.1135 | 40.8710 / 41.16265 / 41.8063 | 64.0335 / 64.35370 / 66.4775 |
| `10_parallel_iter_64k` | 2.9750 / 3.20950 / 3.6624 | 3.9466 / 4.35085 / 5.6214 | 22.4916 / 23.51525 / 24.5226 |
| `11_dynamic_blobs_10k` | 0.9020 / 0.93350 / 0.9710 | 4.3121 / 4.36400 / 5.5576 | 4.6480 / 4.98500 / 6.4118 |
| `12_sparse_dontfrag_10k` | 257.6060 / 260.45700 / 267.4283 | 873.0840 / 878.39750 / 905.3703 | 621.9380 / 638.06200 / 650.5973 |
| `13_mn_relations_10k` | 239.1620 / 246.90350 / 314.8743 | 5264.8760 / 5671.69300 / 6585.3488 | 420.1330 / 426.10450 / 438.3775 |
| `14_deep_12lvl_dfs_10k` | 28.9830 / 29.25000 / 31.1600 | 31.2748 / 31.50690 / 32.3184 | 148.3375 / 150.71505 / 153.1073 |
| `15_scale_iter_100k` | 62.0370 / 62.73500 / 66.9036 | 56.4643 / 57.61865 / 60.0686 | 70.1264 / 73.39950 / 79.1899 |
| `16_scale_parallel_250k` | 16.3640 / 18.42250 / 22.6234 | 17.3323 / 19.53450 / 21.6511 | 48.1908 / 54.56635 / 74.9165 |
| `17_sparse_changed_uniform_1pct` | 2.1680 / 2.20800 / 2.3616 | 10.7521 / 10.78880 / 11.0152 | 9.2024 / 9.34980 / 9.8322 |
| `18_churn_spawn_despawn_50k` | 1744.2040 / 1768.78350 / 1804.9109 | 1775.6890 / 1803.08000 / 1850.0447 | 3639.5990 / 3710.72550 / 3877.6555 |
| `19_mixed_frame_sim_50k` | 103.8730 / 105.89800 / 109.1697 | 121.6665 / 125.49955 / 126.9990 | 200.5559 / 205.04095 / 212.2715 |
| `20_snapshot_roundtrip_50k` | 795.2740 / 804.12400 / 943.8381 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 76.3390 / 77.20400 / 79.3673 | 88.3922 / 91.43880 / 98.6789 | 118.4292 / 124.56760 / 130.7894 |
| `22_dirty_tile_broadphase_spatial_50k` | 1079.1030 / 1135.92000 / 2031.1710 | 1363.6932 / 1400.17790 / 1451.4637 | 1422.1047 / 1464.48455 / 1564.8512 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 399.1830 / 401.98950 / 418.0858 | 1429.8458 / 1438.39240 / 1457.6313 | 1520.4493 / 1532.40285 / 1555.0293 |
| `24_ecs_to_gpu_scene_mirror_100k` | 27.7890 / 28.81350 / 40.6881 | 56.8739 / 57.47135 / 68.3810 | 134.1065 / 135.78970 / 144.5071 |

## Measurement Scope

- These timings describe the tested CPU, builds and workloads. Paired wins are descriptive counts.
- Cases 01, 02 and 18 include different allocation and registration paths. Case 02 includes allocating a Bevy ID vector. Malphas reuses a buffer and Flecs returns a pointer.
- Cases 06 and 17 time two readers after the writes. Detection operates on Bevy entities, eight-row Malphas tiles or Flecs tables.
- Case 13 checks 20,000 directed edges in an untimed replay and 15,000 after deletion. The checksum counts sources with at least one target before and after deletion.
- Case 14 measures propagation after the setup reparents.
- Case 22 includes grid queries. The overlap count, ID sum and sum of per-query XORs must each agree exactly.
- Case 24 times CPU staging of aligned batches. It checks 2,100 packets and 168,000 bytes per frame and a sample of the last two buffers. GPU transfers are outside the measurement.
- [Raw timings, round orders, checksums and SHA-256 digests](baseline_linux_x86_64.json)
