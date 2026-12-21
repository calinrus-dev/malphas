# Malphas Planar ECS Benchmark Results

Generated `2026-12-21T19:57:52Z` at `b8ce0d1b69418e9f49231888d73d7b39ad9e1eda` (clean working tree).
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
| 01 | `01_simple_insert_10k` | 235.25350 | 252.52600 | 609.80850 | **1.07x** | **2.59x** | 14/18 | 18/18 | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 87.77150 | 41.89900 | 264.70150 | 0.48x | **3.02x** | 0/18 | 18/18 | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 2.38200 | 2.26075 | 3.70640 | 0.95x | **1.56x** | 0/18 | 17/18 | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.15900 | 0.24975 | 0.17985 | **1.57x** | **1.13x** | 15/18 | 11/18 | `3626.0` (PASS) |
| 05 | `05_heavy_math_10k` | 9.47750 | 23.24180 | 27.55395 | **2.45x** | **2.91x** | 17/18 | 18/18 | `13888.0` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.18550 | 10.77625 | 8.14075 | **58.09x** | **43.89x** | 18/18 | 18/18 | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 18.87800 | 16.64040 | 122.74675 | 0.88x | **6.50x** | 0/18 | 18/18 | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 456.29800 | 477.96850 | 800.70100 | **1.05x** | **1.75x** | 16/18 | 18/18 | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 39.47500 | 41.10325 | 64.46640 | **1.04x** | **1.63x** | 17/18 | 18/18 | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 3.77950 | 4.88130 | 23.23850 | **1.29x** | **6.15x** | 14/18 | 18/18 | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 0.96550 | 4.47105 | 5.00305 | **4.63x** | **5.18x** | 17/18 | 17/18 | `2659995.0` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 264.80750 | 878.88450 | 644.41600 | **3.32x** | **2.43x** | 18/18 | 18/18 | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 246.93200 | 5805.40750 | 425.12900 | **23.51x** | **1.72x** | 18/18 | 18/18 | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 29.20400 | 32.05310 | 150.87330 | **1.10x** | **5.17x** | 16/18 | 18/18 | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 62.84200 | 60.19060 | 72.80020 | 0.96x | **1.16x** | 7/18 | 18/18 | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 19.55350 | 23.11195 | 56.56840 | **1.18x** | **2.89x** | 10/18 | 18/18 | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 2.21550 | 10.79145 | 9.36660 | **4.87x** | **4.23x** | 18/18 | 18/18 | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 1754.76450 | 1804.35950 | 3776.73150 | **1.03x** | **2.15x** | 18/18 | 18/18 | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 107.13900 | 124.85375 | 205.02305 | **1.17x** | **1.91x** | 17/18 | 18/18 | `4572323.0` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 77.01150 | 92.77230 | 124.24730 | **1.20x** | **1.61x** | 18/18 | 18/18 | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 1085.46750 | 1436.35550 | 1468.78555 | **1.32x** | **1.35x** | 17/18 | 18/18 | `3256555432.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 27.95150 (164.06 KiB/f) | 57.55070 (164.06 KiB/f) | 136.37365 (164.06 KiB/f) | **2.06x** | **4.88x** | 18/18 | 18/18 | `600864.5` (PASS) |

Malphas recorded a lower median on **18/22** cases against Flecs and **22/22** against Bevy ECS.

## Engine Subsystems Excluded from the ECS Count

Case 20 uses a native Malphas snapshot. Case 23 compares the Malphas SIMD animation pool with scalar ECS loops in the other engines.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 20 | `20_snapshot_roundtrip_50k` | 786.73350 (2288.1 MB/s) | N/A* | N/A* | — | — | — | — | `25049499.4` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 402.94500 | 1443.09940 | 1538.83605 | **3.58x** | **3.82x** | 18/18 | 18/18 | `60793.0` (PASS) |

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 227.2440 / 235.25350 / 272.3386 | 228.2040 / 252.52600 / 288.1297 | 579.7280 / 609.80850 / 683.2873 |
| `02_batch_insert_10k` | 78.2460 / 87.77150 / 117.6889 | 38.2850 / 41.89900 / 58.4385 | 248.4890 / 264.70150 / 286.8657 |
| `03_simple_iter_10k` | 2.2930 / 2.38200 / 3.6405 | 2.2478 / 2.26075 / 2.3166 | 3.5083 / 3.70640 / 3.9426 |
| `04_frag_iter_26x64` | 0.1490 / 0.15900 / 0.5165 | 0.2421 / 0.24975 / 0.2704 | 0.1648 / 0.17985 / 0.2731 |
| `05_heavy_math_10k` | 9.0830 / 9.47750 / 13.9564 | 22.3667 / 23.24180 / 24.6517 | 27.2397 / 27.55395 / 29.7200 |
| `06_sparse_changed_2rdrs` | 0.1810 / 0.18550 / 0.2799 | 10.7336 / 10.77625 / 14.9641 | 8.0753 / 8.14075 / 8.3538 |
| `07_hierarchy_4lvl_10k` | 17.7330 / 18.87800 / 23.5039 | 16.6076 / 16.64040 / 17.1218 | 119.8762 / 122.74675 / 128.9663 |
| `08_add_remove_10k` | 452.6460 / 456.29800 / 512.4310 | 471.2280 / 477.96850 / 486.5575 | 789.1740 / 800.70100 / 805.4424 |
| `09_random_lookup_10k` | 39.3850 / 39.47500 / 42.8267 | 40.8490 / 41.10325 / 42.3117 | 63.9673 / 64.46640 / 66.8047 |
| `10_parallel_iter_64k` | 3.0370 / 3.77950 / 12.1646 | 3.8773 / 4.88130 / 13.6163 | 22.3132 / 23.23850 / 29.7004 |
| `11_dynamic_blobs_10k` | 0.9180 / 0.96550 / 1.8101 | 4.3057 / 4.47105 / 5.1032 | 4.6565 / 5.00305 / 5.7378 |
| `12_sparse_dontfrag_10k` | 260.5890 / 264.80750 / 277.2777 | 870.6790 / 878.88450 / 916.5710 | 620.4440 / 644.41600 / 655.4240 |
| `13_mn_relations_10k` | 241.4830 / 246.93200 / 251.7427 | 5227.5060 / 5805.40750 / 5976.4792 | 419.2320 / 425.12900 / 435.4835 |
| `14_deep_12lvl_dfs_10k` | 28.7970 / 29.20400 / 33.4618 | 31.2816 / 32.05310 / 34.8870 | 148.5196 / 150.87330 / 157.0806 |
| `15_scale_iter_100k` | 61.3280 / 62.84200 / 65.5014 | 56.7362 / 60.19060 / 65.5309 | 69.7913 / 72.80020 / 85.8975 |
| `16_scale_parallel_250k` | 16.2640 / 19.55350 / 33.8002 | 17.0600 / 23.11195 / 34.5694 | 48.5656 / 56.56840 / 83.9582 |
| `17_sparse_changed_uniform_1pct` | 2.1690 / 2.21550 / 2.2938 | 10.7509 / 10.79145 / 11.2176 | 9.2426 / 9.36660 / 9.7854 |
| `18_churn_spawn_despawn_50k` | 1714.1840 / 1754.76450 / 1790.0050 | 1786.7550 / 1804.35950 / 1835.1403 | 3663.2540 / 3776.73150 / 3959.0049 |
| `19_mixed_frame_sim_50k` | 105.6410 / 107.13900 / 119.5058 | 123.1889 / 124.85375 / 127.5313 | 202.1914 / 205.02305 / 211.3440 |
| `20_snapshot_roundtrip_50k` | 768.1920 / 786.73350 / 867.1717 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 75.7750 / 77.01150 / 86.0466 | 88.6818 / 92.77230 / 101.4658 | 118.1996 / 124.24730 / 131.6518 |
| `22_dirty_tile_broadphase_spatial_50k` | 1030.2420 / 1085.46750 / 1425.4474 | 1369.6998 / 1436.35550 / 1501.0405 | 1430.4368 / 1468.78555 / 1637.8634 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 400.3710 / 402.94500 / 409.4604 | 1429.8562 / 1443.09940 / 1453.4414 | 1520.3663 / 1538.83605 / 1565.2275 |
| `24_ecs_to_gpu_scene_mirror_100k` | 27.3360 / 27.95150 / 32.2209 | 56.9987 / 57.55070 / 65.4259 | 134.1844 / 136.37365 / 155.3476 |

## Measurement Scope

- These timings describe the tested CPU, builds and workloads. Paired wins are descriptive counts.
- Cases 01, 02 and 18 include different allocation and registration paths. Case 02 includes allocating a Bevy ID vector. Malphas reuses a buffer and Flecs returns a pointer.
- Cases 06 and 17 time two readers after the writes. Detection operates on Bevy entities, eight-row Malphas tiles or Flecs tables.
- Case 13 checks 20,000 directed edges in an untimed replay and 15,000 after deletion. The checksum counts sources with at least one target before and after deletion.
- Case 14 measures propagation after the setup reparents.
- Case 22 includes grid queries. The overlap count, ID sum and sum of per-query XORs must each agree exactly.
- Case 24 times CPU staging of aligned batches. It checks 2,100 packets and 168,000 bytes per frame and a sample of the last two buffers. GPU transfers are outside the measurement.
- [Raw timings, round orders, checksums and SHA-256 digests](baseline_linux_x86_64.json)
