# Malphas Planar ECS Benchmark Results

Generated `2026-12-21T04:23:10Z` at `b06d7c6192b4a988ab44f410dff5b077d43555a4` (clean working tree).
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
| 01 | `01_simple_insert_10k` | 390.83150 | 450.13900 | 1058.27050 | **1.15x** | **2.71x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 145.70300 | 138.00450 | 436.49950 | 0.95x | **3.00x** | 4/18 | 18/18 | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 3.90150 | 3.77110 | 5.56205 | 0.97x | **1.43x** | 4/18 | 18/18 | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.26050 | 0.41655 | 0.35500 | **1.60x** | **1.36x** | 18/18 | 17/18 | `3626.0` (PASS) |
| 05 | `05_heavy_math_10k` | 15.31950 | 37.36190 | 44.50205 | **2.44x** | **2.90x** | 18/18 | 18/18 | `13888.0` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.30600 | 17.86860 | 13.40445 | **58.39x** | **43.81x** | 18/18 | 18/18 | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 31.97950 | 27.70860 | 203.39485 | 0.87x | **6.36x** | 3/18 | 18/18 | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 763.29100 | 792.94350 | 1332.10150 | **1.04x** | **1.75x** | 11/18 | 18/18 | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 64.71050 | 68.29955 | 106.02635 | **1.06x** | **1.64x** | 15/18 | 18/18 | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 5.21200 | 6.92845 | 37.05510 | **1.33x** | **7.11x** | 17/18 | 17/18 | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 1.55250 | 7.88420 | 8.61135 | **5.08x** | **5.55x** | 18/18 | 18/18 | `2659995.0` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 437.53600 | 1450.04850 | 1050.04100 | **3.31x** | **2.40x** | 18/18 | 18/18 | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 408.06600 | 17084.88200 | 715.39500 | **41.87x** | **1.75x** | 18/18 | 18/18 | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 48.88850 | 52.39605 | 251.09100 | **1.07x** | **5.14x** | 18/18 | 18/18 | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 113.47850 | 106.36385 | 157.87535 | 0.94x | **1.39x** | 4/18 | 18/18 | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 32.77350 | 35.74685 | 87.46990 | **1.09x** | **2.67x** | 13/18 | 17/18 | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 3.67950 | 17.93605 | 15.40420 | **4.87x** | **4.19x** | 18/18 | 18/18 | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 2876.52500 | 3132.81000 | 6828.44650 | **1.09x** | **2.37x** | 18/18 | 18/18 | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 188.12650 | 213.87495 | 366.70870 | **1.14x** | **1.95x** | 18/18 | 18/18 | `4572323.0` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 140.74100 | 156.18220 | 228.55060 | **1.11x** | **1.62x** | 18/18 | 18/18 | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 4131.55400 | 3429.08235 | 4138.37805 | 0.83x | **1.00x** | 1/18 | 8/18 | `3256555432.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 61.90800 (164.06 KiB/f) | 105.46675 (164.06 KiB/f) | 249.76420 (164.06 KiB/f) | **1.70x** | **4.03x** | 18/18 | 18/18 | `600864.5` (PASS) |

Malphas recorded a lower median on **17/22** cases against Flecs and **22/22** against Bevy ECS.

## Engine Subsystems Excluded from the ECS Count

Case 20 uses a native Malphas snapshot. Case 23 compares the Malphas SIMD animation pool with scalar ECS loops in the other engines.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 20 | `20_snapshot_roundtrip_50k` | 2073.35400 (868.2 MB/s) | N/A* | N/A* | — | — | — | — | `25049499.4` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 679.09500 | 2492.28930 | 2840.00370 | **3.67x** | **4.18x** | 18/18 | 18/18 | `60793.0` (PASS) |

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 323.6330 / 390.83150 / 408.0769 | 409.4610 / 450.13900 / 482.4420 | 964.2880 / 1058.27050 / 1148.8205 |
| `02_batch_insert_10k` | 130.5620 / 145.70300 / 157.8022 | 106.8830 / 138.00450 / 158.7676 | 392.8880 / 436.49950 / 501.0189 |
| `03_simple_iter_10k` | 3.2640 / 3.90150 / 4.1782 | 3.3488 / 3.77110 / 4.0934 | 5.1709 / 5.56205 / 5.7812 |
| `04_frag_iter_26x64` | 0.2370 / 0.26050 / 0.3220 | 0.3756 / 0.41655 / 0.4999 | 0.2764 / 0.35500 / 0.4325 |
| `05_heavy_math_10k` | 12.9310 / 15.31950 / 16.8478 | 33.3573 / 37.36190 / 40.3653 | 41.0151 / 44.50205 / 47.8691 |
| `06_sparse_changed_2rdrs` | 0.2570 / 0.30600 / 0.3296 | 15.8030 / 17.86860 / 20.2102 | 12.5324 / 13.40445 / 14.5873 |
| `07_hierarchy_4lvl_10k` | 26.4620 / 31.97950 / 33.9021 | 24.5789 / 27.70860 / 29.4142 | 186.6593 / 203.39485 / 221.0439 |
| `08_add_remove_10k` | 646.1600 / 763.29100 / 802.7961 | 695.6260 / 792.94350 / 843.2858 | 1259.7730 / 1332.10150 / 1467.0782 |
| `09_random_lookup_10k` | 54.8630 / 64.71050 / 67.6362 | 60.1356 / 68.29955 / 72.7799 | 100.5616 / 106.02635 / 116.3679 |
| `10_parallel_iter_64k` | 4.1710 / 5.21200 / 26.5244 | 5.9908 / 6.92845 / 49.7671 | 35.1027 / 37.05510 / 40.3505 |
| `11_dynamic_blobs_10k` | 1.2770 / 1.55250 / 1.6345 | 6.4259 / 7.88420 / 8.7476 | 7.5229 / 8.61135 / 9.5498 |
| `12_sparse_dontfrag_10k` | 370.6060 / 437.53600 / 468.5143 | 1286.2720 / 1450.04850 / 1582.8464 | 974.9540 / 1050.04100 / 1149.0045 |
| `13_mn_relations_10k` | 351.8440 / 408.06600 / 463.9536 | 14661.2450 / 17084.88200 / 19920.5529 | 650.8170 / 715.39500 / 798.0560 |
| `14_deep_12lvl_dfs_10k` | 41.9100 / 48.88850 / 51.9097 | 49.0099 / 52.39605 / 55.9725 | 239.2103 / 251.09100 / 272.6514 |
| `15_scale_iter_100k` | 99.4950 / 113.47850 / 120.3471 | 100.4699 / 106.36385 / 114.6578 | 133.5247 / 157.87535 / 166.2725 |
| `16_scale_parallel_250k` | 26.3180 / 32.77350 / 80.6828 | 27.4499 / 35.74685 / 61.5801 | 80.3438 / 87.46990 / 112.8232 |
| `17_sparse_changed_uniform_1pct` | 3.2190 / 3.67950 / 3.9786 | 17.2207 / 17.93605 / 22.0591 | 14.5662 / 15.40420 / 17.0956 |
| `18_churn_spawn_despawn_50k` | 2619.8870 / 2876.52500 / 3091.1093 | 3010.7940 / 3132.81000 / 3402.9140 | 6388.6110 / 6828.44650 / 7760.4387 |
| `19_mixed_frame_sim_50k` | 168.2720 / 188.12650 / 199.0035 | 199.7518 / 213.87495 / 226.4313 | 345.9123 / 366.70870 / 384.3050 |
| `20_snapshot_roundtrip_50k` | 1314.1890 / 2073.35400 / 2848.3667 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 130.7980 / 140.74100 / 153.4035 | 145.7348 / 156.18220 / 164.5823 | 212.1655 / 228.55060 / 242.5646 |
| `22_dirty_tile_broadphase_spatial_50k` | 3585.2490 / 4131.55400 / 4545.1503 | 3152.6609 / 3429.08235 / 3766.9054 | 3686.7077 / 4138.37805 / 4442.0304 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 607.1190 / 679.09500 / 722.7410 | 2396.0075 / 2492.28930 / 2598.1569 | 2605.1745 / 2840.00370 / 3077.9687 |
| `24_ecs_to_gpu_scene_mirror_100k` | 44.6700 / 61.90800 / 83.3400 | 94.4014 / 105.46675 / 117.6995 | 230.3254 / 249.76420 / 268.2713 |

## Measurement Scope

- These timings describe the tested CPU, builds and workloads. Paired wins are descriptive counts.
- Cases 01, 02 and 18 include different allocation and registration paths. Case 02 includes allocating a Bevy ID vector. Malphas reuses a buffer and Flecs returns a pointer.
- Cases 06 and 17 time two readers after the writes. Detection operates on Bevy entities, eight-row Malphas tiles or Flecs tables.
- Case 13 checks 20,000 directed edges in an untimed replay and 15,000 after deletion. The checksum counts sources with at least one target before and after deletion.
- Case 14 measures propagation after the setup reparents.
- Case 22 includes grid queries. The overlap count, ID sum and sum of per-query XORs must each agree exactly.
- Case 24 times CPU staging of aligned batches. It checks 2,100 packets and 168,000 bytes per frame and a sample of the last two buffers. GPU transfers are outside the measurement.
- [Raw timings, round orders, checksums and SHA-256 digests](baseline_linux_x86_64.json)
