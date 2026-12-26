# Malphas Planar ECS Benchmark Results

Generated `2026-12-22T00:26:09Z` at `3e5f705acc04eeb8ccf759cd8367c0823d34bc74` (clean working tree).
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
| 01 | `01_simple_insert_10k` | 98.83400 | 247.56400 | 610.96750 | **2.50x** | **6.18x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 19.67300 | 41.63000 | 263.84950 | **2.12x** | **13.41x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 2.42200 | 2.26070 | 3.37585 | 0.93x | **1.39x** | 1/18 | 18/18 | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.20450 | 0.24850 | 0.21540 | **1.22x** | **1.05x** | 17/18 | 10/18 | `3626.0` (PASS) |
| 05 | `05_heavy_math_10k` | 9.04750 | 22.70870 | 27.01530 | **2.51x** | **2.99x** | 18/18 | 18/18 | `13888.0` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.36850 | 10.77605 | 8.10070 | **29.24x** | **21.98x** | 18/18 | 18/18 | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 8.06500 | 16.66185 | 122.61975 | **2.07x** | **15.20x** | 18/18 | 18/18 | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 500.23200 | 477.73200 | 804.67250 | 0.96x | **1.61x** | 0/18 | 18/18 | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 46.38500 | 41.00250 | 64.59705 | 0.88x | **1.39x** | 0/18 | 18/18 | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 3.52800 | 4.07765 | 23.05715 | **1.16x** | **6.54x** | 13/18 | 18/18 | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 1.20200 | 4.35935 | 4.98070 | **3.63x** | **4.14x** | 18/18 | 18/18 | `2659995.0` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 265.29200 | 875.05400 | 627.99950 | **3.30x** | **2.37x** | 18/18 | 18/18 | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 288.04250 | 5489.88550 | 424.31100 | **19.06x** | **1.47x** | 18/18 | 18/18 | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 29.98200 | 31.58470 | 151.47745 | **1.05x** | **5.05x** | 16/18 | 18/18 | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 61.11600 | 57.35905 | 71.72030 | 0.94x | **1.17x** | 0/18 | 18/18 | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 17.68100 | 20.07100 | 52.83695 | **1.14x** | **2.99x** | 16/18 | 18/18 | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 2.59300 | 10.78985 | 9.38330 | **4.16x** | **3.62x** | 18/18 | 18/18 | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 1213.99800 | 1805.25650 | 3718.58000 | **1.49x** | **3.06x** | 18/18 | 18/18 | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 100.27550 | 125.16425 | 207.56275 | **1.25x** | **2.07x** | 18/18 | 18/18 | `4572323.0` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 79.62800 | 92.55230 | 124.88545 | **1.16x** | **1.57x** | 18/18 | 18/18 | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 1135.82450 | 1418.56370 | 1532.46350 | **1.25x** | **1.35x** | 18/18 | 18/18 | `3256555432.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 45.70950 (164.06 KiB/f) | 57.39600 (164.06 KiB/f) | 136.95395 (164.06 KiB/f) | **1.26x** | **3.00x** | 18/18 | 18/18 | `600864.5` (PASS) |

Malphas recorded a lower median on **18/22** cases against Flecs and **22/22** against Bevy ECS.

## Engine Subsystems Excluded from the ECS Count

Case 20 uses a native Malphas snapshot. Case 23 compares the Malphas SIMD animation pool with scalar ECS loops in the other engines.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 20 | `20_snapshot_roundtrip_50k` | 660.86650 (3329.1 MB/s) | N/A* | N/A* | n/a | n/a | n/a | n/a | `25049499.4` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 403.64900 | 1440.25435 | 1540.06400 | **3.57x** | **3.82x** | 18/18 | 18/18 | `60793.0` (PASS) |

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 91.9210 / 98.83400 / 116.5907 | 223.3120 / 247.56400 / 262.9239 | 580.7800 / 610.96750 / 669.2935 |
| `02_batch_insert_10k` | 18.4180 / 19.67300 / 22.3270 | 38.2140 / 41.63000 / 49.4191 | 252.6430 / 263.84950 / 293.5453 |
| `03_simple_iter_10k` | 2.3410 / 2.42200 / 2.7774 | 2.2512 / 2.26070 / 2.2950 | 3.1650 / 3.37585 / 3.6611 |
| `04_frag_iter_26x64` | 0.1920 / 0.20450 / 0.2471 | 0.2419 / 0.24850 / 0.2850 | 0.1686 / 0.21540 / 0.2814 |
| `05_heavy_math_10k` | 8.8450 / 9.04750 / 9.7933 | 22.3352 / 22.70870 / 24.5774 | 26.8569 / 27.01530 / 29.1953 |
| `06_sparse_changed_2rdrs` | 0.3310 / 0.36850 / 0.4232 | 10.7401 / 10.77605 / 14.7376 | 8.0691 / 8.10070 / 8.2417 |
| `07_hierarchy_4lvl_10k` | 7.6640 / 8.06500 / 11.3195 | 16.6131 / 16.66185 / 17.9759 | 118.7043 / 122.61975 / 128.7136 |
| `08_add_remove_10k` | 494.2320 / 500.23200 / 513.8805 | 471.5100 / 477.73200 / 483.8481 | 793.5110 / 804.67250 / 812.5697 |
| `09_random_lookup_10k` | 46.1310 / 46.38500 / 47.9056 | 40.8563 / 41.00250 / 41.9671 | 64.1204 / 64.59705 / 65.5283 |
| `10_parallel_iter_64k` | 3.3560 / 3.52800 / 4.9245 | 3.9064 / 4.07765 / 4.9797 | 22.2816 / 23.05715 / 26.1093 |
| `11_dynamic_blobs_10k` | 1.1700 / 1.20200 / 1.2539 | 4.2989 / 4.35935 / 5.0531 | 4.7709 / 4.98070 / 5.4566 |
| `12_sparse_dontfrag_10k` | 259.1290 / 265.29200 / 269.6835 | 870.7750 / 875.05400 / 888.0314 | 621.3730 / 627.99950 / 643.1371 |
| `13_mn_relations_10k` | 283.1530 / 288.04250 / 291.4057 | 5272.5650 / 5489.88550 / 5817.0150 | 417.5630 / 424.31100 / 465.3656 |
| `14_deep_12lvl_dfs_10k` | 29.8020 / 29.98200 / 33.1107 | 31.2506 / 31.58470 / 32.9020 | 148.8255 / 151.47745 / 153.9611 |
| `15_scale_iter_100k` | 60.4580 / 61.11600 / 63.0467 | 56.5584 / 57.35905 / 59.2460 | 66.0823 / 71.72030 / 76.5867 |
| `16_scale_parallel_250k` | 15.2660 / 17.68100 / 20.7307 | 17.0923 / 20.07100 / 23.7508 | 48.9051 / 52.83695 / 77.0348 |
| `17_sparse_changed_uniform_1pct` | 2.4700 / 2.59300 / 2.7911 | 10.7659 / 10.78985 / 10.9573 | 9.1843 / 9.38330 / 9.5732 |
| `18_churn_spawn_despawn_50k` | 1191.0830 / 1213.99800 / 1230.1315 | 1773.8800 / 1805.25650 / 1828.0645 | 3651.7460 / 3718.58000 / 3864.3523 |
| `19_mixed_frame_sim_50k` | 98.3520 / 100.27550 / 101.4660 | 124.0652 / 125.16425 / 130.5096 | 203.5440 / 207.56275 / 212.0078 |
| `20_snapshot_roundtrip_50k` | 648.2710 / 660.86650 / 761.3454 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 78.0960 / 79.62800 / 85.2713 | 89.3013 / 92.55230 / 98.2952 | 118.3054 / 124.88545 / 129.2350 |
| `22_dirty_tile_broadphase_spatial_50k` | 1064.5150 / 1135.82450 / 1222.1702 | 1385.1787 / 1418.56370 / 1461.4295 | 1472.1756 / 1532.46350 / 1579.1414 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 400.0590 / 403.64900 / 415.9593 | 1431.4461 / 1440.25435 / 1450.2962 | 1526.1376 / 1540.06400 / 1561.1681 |
| `24_ecs_to_gpu_scene_mirror_100k` | 45.4090 / 45.70950 / 49.6073 | 56.9899 / 57.39600 / 63.5026 | 132.9054 / 136.95395 / 150.3029 |

## Measurement Scope

- These timings describe the tested CPU, builds and workloads. Paired wins are descriptive counts.
- Cases 01, 02 and 18 include different allocation and registration paths. Case 02 includes allocating a Bevy ID vector. Malphas reuses a buffer and Flecs returns a pointer.
- Cases 06 and 17 time two readers after the writes. Detection operates on Bevy entities, eight-row Malphas tiles or Flecs tables.
- Case 13 checks 20,000 directed edges in an untimed replay and 15,000 after deletion. The checksum counts sources with at least one target before and after deletion.
- Case 14 measures propagation after the setup reparents.
- Case 22 includes grid queries. The overlap count, ID sum and sum of per-query XORs must each agree exactly.
- Case 24 times CPU staging of aligned batches. It checks 2,100 packets and 168,000 bytes per frame and a sample of the last two buffers. GPU transfers are outside the measurement.
- [Raw timings, round orders, checksums and SHA-256 digests](baseline_linux_x86_64.json)

## AMD EPYC 9B45 (RTX PRO 6000 Blackwell host)

2026-12-25 UTC, commit `0b969b8`, Malphas only. The host is a KVM guest with 48 logical CPUs and 176 GiB RAM, running Linux 6.6.159+ with driver 580.82.07, `Mojo 1.3.0 (421b1046)` and GCC 13.3.0. Flecs and Bevy were not run here, so this section makes no cross-engine claim.

Each run takes the median of three trials pinned to CPUs 40-47 under a lock that serializes CPU benchmarks. Other jobs were active on the machine, and the lock does not reserve the SMT siblings of those CPUs. The two runs, a few minutes apart, show the resulting spread. All 24 checksums passed in both.

| Benchmark | Run 1 (us) | Run 2 (us) | Run 1 / Run 2 |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 220.11 | 136.24 | 1.62x |
| `02_batch_insert_10k` | 63.25 | 45.38 | 1.39x |
| `03_simple_iter_10k` | 2.20 | 1.90 | 1.16x |
| `04_frag_iter_26x64` | 0.29 | 0.16 | 1.81x |
| `05_heavy_math_10k` | 9.09 | 8.23 | 1.10x |
| `06_sparse_changed_2rdrs` | 0.59 | 0.32 | 1.84x |
| `07_hierarchy_4lvl_10k` | 4.30 | 3.25 | 1.32x |
| `08_add_remove_10k` | 726.29 | 474.49 | 1.53x |
| `09_random_lookup_10k` | 57.84 | 39.09 | 1.48x |
| `10_parallel_iter_64k` | 3.06 | 2.55 | 1.20x |
| `11_dynamic_blobs_10k` | 0.98 | 0.99 | 0.99x |
| `12_sparse_dontfrag_10k` | 136.22 | 140.15 | 0.97x |
| `13_mn_relations_10k` | 199.25 | 199.53 | 1.00x |
| `14_deep_12lvl_dfs_10k` | 8.19 | 8.22 | 1.00x |
| `15_scale_iter_100k` | 23.91 | 23.42 | 1.02x |
| `16_scale_parallel_250k` | 11.31 | 9.08 | 1.25x |
| `17_sparse_changed_uniform_1pct` | 1.85 | 1.84 | 1.01x |
| `18_churn_spawn_despawn_50k` | 1157.11 | 1155.10 | 1.00x |
| `19_mixed_frame_sim_50k` | 87.28 | 89.63 | 0.97x |
| `20_snapshot_roundtrip_50k` | 502.04 | 503.43 | 1.00x |
| `21_complex_entity_24comp_hot_cold_50k` | 35.52 | 35.43 | 1.00x |
| `22_dirty_tile_broadphase_spatial_50k` | 293.44 | 288.44 | 1.02x |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 101.57 | 101.39 | 1.00x |
| `24_ecs_to_gpu_scene_mirror_100k` | 33.82 | 34.98 | 0.97x |

Reproduce one run on eight free logical CPUs:

```sh
taskset -c 40-47 python3 bench/run_all.py --engines malphas --trials 3 --no-write
```

### Startup and asset bake

Process wall time in milliseconds, from launch to exit. The files were already in the page cache, so these are new processes, not first reads from disk. The player and editor rows render one 1920 x 1080 headless frame with `showcase.mpak` and include Vulkan setup and teardown. `--check-player` runs init, tick and shutdown without rendering.

| Operation | Runs | First | Min | Median | Max |
| --- | ---: | ---: | ---: | ---: | ---: |
| `malphas_baker.py --generate-showcase` | 5 | 2149.3 | 1994.9 | 2067.9 | 2407.6 |
| Player, `--check-player` | 10 | 83.4 | 80.1 | 86.7 | 177.0 |
| Player, one headless frame | 10 | 1816.3 | 1609.1 | 1628.0 | 2014.4 |
| Editor, one headless frame | 10 | 1802.7 | 1791.8 | 1874.6 | 4438.2 |

The bake writes 11 meshes, 10 materials and 20 textures (8,380,904 bytes).

```sh
python3 scripts/malphas_baker.py --generate-showcase
build/verify/pal_posix --core build/host-player/libmalphas_core.so --check-player
build/verify/pal_posix --core build/host-player/libmalphas_core.so --shaders build/shaders \
  --pak build/assets/showcase.mpak --headless-render --width 1920 --height 1080 --max-frames 1
```

For the editor row, use `build/host-editor/libmalphas_core.so`.
