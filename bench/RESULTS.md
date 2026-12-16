# Malphas Planar ECS Benchmark Results

Generated `2026-12-16T21:20:20Z` at `dbb9f972dfff8af75426ddf542f181199852be77` (clean working tree).
Each engine ran 18 rounds with seed `0` and verified CPU list `0,2,4,6,8,10`. Build mode was build from source.

## Test Environment

- 12th Gen Intel(R) Core(TM) i7-12700H (20 logical CPUs), 15.3 GiB RAM, Linux 7.3.9-1-cachyos (x86_64)
- Malphas Planar ECS with `Mojo 1.2.0 (2016d0cd)`
- Flecs v4.2.0 with `gcc (GCC) 16.2.1 20261122`
- Bevy ECS 0.20.1 with `rustc 1.100.1 (20ddd0171 2026-11-25)`

## Shared ECS Benchmarks

Lower median latency wins. Ratios divide each competitor's median by the Malphas median. Wins count rounds where Malphas was strictly faster than that competitor. Ties count for neither engine.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 01 | `01_simple_insert_10k` | 183.53600 | 287.00400 | 700.27500 | **1.56x** | **3.82x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 105.99800 | 61.90850 | 302.25150 | 0.58x | **2.85x** | 0/18 | 18/18 | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 2.76600 | 2.27065 | 3.64785 | 0.82x | **1.32x** | 1/18 | 16/18 | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.19600 | 0.26415 | 0.21740 | **1.35x** | **1.11x** | 17/18 | 16/18 | `3626.0` (PASS) |
| 05 | `05_heavy_math_10k` | 9.94800 | 23.98620 | 29.22045 | **2.41x** | **2.94x** | 18/18 | 18/18 | `13888.0` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.24350 | 12.24460 | 8.16680 | **50.29x** | **33.54x** | 18/18 | 18/18 | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 18.43050 | 18.19430 | 132.01530 | 0.99x | **7.16x** | 11/18 | 18/18 | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 395.39150 | 490.76100 | 844.43900 | **1.24x** | **2.14x** | 17/18 | 18/18 | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 35.66250 | 44.32250 | 67.59420 | **1.24x** | **1.90x** | 17/18 | 18/18 | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 3.93600 | 5.06780 | 26.90825 | **1.29x** | **6.84x** | 15/18 | 18/18 | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 0.99800 | 5.39615 | 5.65000 | **5.41x** | **5.66x** | 18/18 | 18/18 | `2659995.0` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 192.75850 | 948.76800 | 670.17600 | **4.92x** | **3.48x** | 18/18 | 18/18 | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 230.82050 | 9379.15000 | 445.02700 | **40.63x** | **1.93x** | 18/18 | 18/18 | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 32.03000 | 35.69185 | 159.15460 | **1.11x** | **4.97x** | 14/18 | 18/18 | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 76.06550 | 66.22710 | 96.19735 | 0.87x | **1.26x** | 4/18 | 17/18 | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 20.75250 | 26.28725 | 60.50090 | **1.27x** | **2.92x** | 11/18 | 17/18 | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 2.05100 | 11.05525 | 9.68665 | **5.39x** | **4.72x** | 18/18 | 18/18 | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 1725.17650 | 1887.96950 | 4050.87350 | **1.09x** | **2.35x** | 16/18 | 18/18 | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 107.52700 | 138.81780 | 224.34460 | **1.29x** | **2.09x** | 17/18 | 18/18 | `4572323.0` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 89.65400 | 103.03350 | 142.65570 | **1.15x** | **1.59x** | 17/18 | 18/18 | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 2166.21000 | 1880.36405 | 2347.02995 | 0.87x | **1.08x** | 10/18 | 12/18 | `3256555432.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 30.49800 (164.06 KiB/f) | 73.89525 (164.06 KiB/f) | 151.52825 (164.06 KiB/f) | **2.42x** | **4.97x** | 18/18 | 18/18 | `600864.5` (PASS) |

Malphas recorded a lower median on **17/22** cases against Flecs and **22/22** against Bevy ECS.

## Engine Subsystems Excluded from the ECS Count

Case 20 uses a native Malphas snapshot. Case 23 compares the Malphas SIMD animation pool with scalar ECS loops in the other engines.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 20 | `20_snapshot_roundtrip_50k` | 1115.29450 (1614.0 MB/s) | N/A* | N/A* | — | — | — | — | `25049499.4` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 419.57350 | 1529.51115 | 1676.44975 | **3.65x** | **4.00x** | 18/18 | 18/18 | `60793.0` (PASS) |

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 153.5390 / 183.53600 / 272.1996 | 250.1130 / 287.00400 / 418.5176 | 603.8040 / 700.27500 / 1095.2117 |
| `02_batch_insert_10k` | 83.3080 / 105.99800 / 160.3745 | 43.9310 / 61.90850 / 99.7159 | 262.4460 / 302.25150 / 466.6669 |
| `03_simple_iter_10k` | 2.3250 / 2.76600 / 4.2286 | 2.2455 / 2.27065 / 3.7779 | 3.1633 / 3.64785 / 5.7854 |
| `04_frag_iter_26x64` | 0.1550 / 0.19600 / 0.2789 | 0.2436 / 0.26415 / 0.4410 | 0.1722 / 0.21740 / 0.4533 |
| `05_heavy_math_10k` | 8.4670 / 9.94800 / 14.4335 | 22.3815 / 23.98620 / 38.4454 | 26.8511 / 29.22045 / 46.6192 |
| `06_sparse_changed_2rdrs` | 0.1950 / 0.24350 / 0.3587 | 10.7511 / 12.24460 / 18.3861 | 8.0711 / 8.16680 / 14.1126 |
| `07_hierarchy_4lvl_10k` | 14.4240 / 18.43050 / 25.4172 | 16.6041 / 18.19430 / 25.9319 | 121.5703 / 132.01530 / 210.2990 |
| `08_add_remove_10k` | 386.1160 / 395.39150 / 666.7943 | 477.8540 / 490.76100 / 749.8306 | 809.9040 / 844.43900 / 1407.5927 |
| `09_random_lookup_10k` | 32.6360 / 35.66250 / 55.6767 | 40.9940 / 44.32250 / 64.2919 | 64.4373 / 67.59420 / 111.5424 |
| `10_parallel_iter_64k` | 3.1570 / 3.93600 / 7.4500 | 4.4922 / 5.06780 / 6.4852 | 24.4744 / 26.90825 / 38.6888 |
| `11_dynamic_blobs_10k` | 0.9040 / 0.99800 / 1.5937 | 4.2995 / 5.39615 / 7.8630 | 4.8959 / 5.65000 / 9.9595 |
| `12_sparse_dontfrag_10k` | 170.9290 / 192.75850 / 305.9637 | 872.0710 / 948.76800 / 1410.8240 | 636.2460 / 670.17600 / 1130.0916 |
| `13_mn_relations_10k` | 201.1970 / 230.82050 / 345.3321 | 7150.2360 / 9379.15000 / 13509.2148 | 420.7460 / 445.02700 / 733.2097 |
| `14_deep_12lvl_dfs_10k` | 29.0630 / 32.03000 / 50.9468 | 31.2818 / 35.69185 / 54.3059 | 152.4366 / 159.15460 / 262.5324 |
| `15_scale_iter_100k` | 63.8760 / 76.06550 / 112.5241 | 56.9973 / 66.22710 / 108.5374 | 72.6060 / 96.19735 / 140.3286 |
| `16_scale_parallel_250k` | 17.2080 / 20.75250 / 39.4974 | 16.1440 / 26.28725 / 31.7325 | 54.9720 / 60.50090 / 97.0318 |
| `17_sparse_changed_uniform_1pct` | 1.8590 / 2.05100 / 3.2252 | 10.7622 / 11.05525 / 20.6358 | 9.3097 / 9.68665 / 16.9975 |
| `18_churn_spawn_despawn_50k` | 1609.5670 / 1725.17650 / 2787.6570 | 1803.6650 / 1887.96950 / 3234.7769 | 3763.5300 / 4050.87350 / 7015.5413 |
| `19_mixed_frame_sim_50k` | 97.0180 / 107.52700 / 170.2657 | 126.3124 / 138.81780 / 252.3903 | 214.1228 / 224.34460 / 376.3568 |
| `20_snapshot_roundtrip_50k` | 682.9120 / 1115.29450 / 1828.5374 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 76.8010 / 89.65400 / 139.5274 | 92.3077 / 103.03350 / 161.0585 | 131.3614 / 142.65570 / 227.6940 |
| `22_dirty_tile_broadphase_spatial_50k` | 1336.9440 / 2166.21000 / 3131.4876 | 1532.5646 / 1880.36405 / 3378.6055 | 1704.6077 / 2347.02995 / 3757.6130 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 399.8760 / 419.57350 / 670.6135 | 1450.7827 / 1529.51115 / 2557.0305 | 1557.4990 / 1676.44975 / 2705.5909 |
| `24_ecs_to_gpu_scene_mirror_100k` | 26.3010 / 30.49800 / 44.0613 | 60.3535 / 73.89525 / 104.6766 | 135.9720 / 151.52825 / 235.3051 |

## Measurement Scope

- These timings describe the tested CPU, builds and workloads. Paired wins are descriptive counts.
- Cases 01, 02 and 18 include different allocation and registration paths. Case 02 includes allocating a Bevy ID vector. Malphas reuses a buffer and Flecs returns a pointer.
- Cases 06 and 17 time two readers after the writes. Detection operates on Bevy entities, eight-row Malphas tiles or Flecs tables.
- Case 13 checks 20,000 directed edges in an untimed replay and 15,000 after deletion. The checksum counts sources with at least one target before and after deletion.
- Case 14 measures propagation after the setup reparents.
- Case 22 includes grid queries. The overlap count, ID sum and sum of per-query XORs must each agree exactly.
- Case 24 times CPU staging of aligned batches. It checks 2,100 packets and 168,000 bytes per frame and a sample of the last two buffers. GPU transfers are outside the measurement.
- [Raw timings, round orders, checksums and SHA-256 digests](baseline_linux_x86_64.json)
