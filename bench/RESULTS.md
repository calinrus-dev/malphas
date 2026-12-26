# Malphas Planar ECS Benchmark Results

Generated `2026-12-26T11:54:23Z` at `b4a4393681bf403adfcb4740e799f0f566d602b7` (modified working tree). No benchmarked source differs from the commit.
Each engine ran 18 rounds with seed `0` and verified CPU list `0,2,4,6,8,10`. Build mode was build from source.

## Test Environment

- 12th Gen Intel(R) Core(TM) i7-12700H (20 logical CPUs), 15.3 GiB RAM, Linux 7.4.0-3-cachyos (x86_64)
- Malphas Planar ECS with `Mojo 1.3.0 (421b1046)`
- Flecs v4.2.0 with `gcc (GCC) 16.2.1 20261122`
- Bevy ECS 0.20.1 with `rustc 1.100.1 (20ddd0171 2026-11-25)`

## Shared ECS Benchmarks

Lower median latency wins. Ratios divide each competitor's median by the Malphas median. Wins count rounds where Malphas was strictly faster than that competitor. Ties count for neither engine.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 01 | `01_simple_insert_10k` | 186.91550 | 243.32100 | 609.16350 | **1.30x** | **3.26x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 85.61900 | 38.43050 | 258.03300 | 0.45x | **3.01x** | 0/18 | 18/18 | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 2.29600 | 2.25755 | 3.41235 | 0.98x | **1.49x** | 3/18 | 18/18 | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.17250 | 0.25615 | 0.19135 | **1.48x** | **1.11x** | 18/18 | 17/18 | `3626.0` (PASS) |
| 05 | `05_heavy_math_10k` | 9.02500 | 22.37050 | 27.01690 | **2.48x** | **2.99x** | 18/18 | 18/18 | `13888.0` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.33900 | 10.76515 | 8.08770 | **31.76x** | **23.86x** | 18/18 | 18/18 | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 7.23150 | 16.62445 | 121.03355 | **2.30x** | **16.74x** | 18/18 | 18/18 | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 352.49250 | 479.57850 | 802.48550 | **1.36x** | **2.28x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 49.35400 | 41.05160 | 64.37385 | 0.83x | **1.30x** | 0/18 | 18/18 | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 3.37350 | 4.26220 | 23.07990 | **1.26x** | **6.84x** | 17/18 | 18/18 | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 0.99400 | 4.31885 | 5.23695 | **4.34x** | **5.27x** | 18/18 | 18/18 | `2659995.0` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 165.59700 | 875.75100 | 623.11550 | **5.29x** | **3.76x** | 18/18 | 18/18 | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 248.89950 | 5416.10300 | 422.59650 | **21.76x** | **1.70x** | 18/18 | 18/18 | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 7.51700 | 31.40385 | 150.04900 | **4.18x** | **19.96x** | 18/18 | 18/18 | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 60.84950 | 57.13775 | 71.49910 | 0.94x | **1.18x** | 0/18 | 18/18 | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 17.79300 | 18.83945 | 52.77520 | **1.06x** | **2.97x** | 14/18 | 18/18 | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 1.83350 | 10.78630 | 9.34230 | **5.88x** | **5.10x** | 18/18 | 18/18 | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 1314.90350 | 1796.33500 | 3681.28700 | **1.37x** | **2.80x** | 18/18 | 18/18 | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 87.32950 | 125.43380 | 205.44695 | **1.44x** | **2.35x** | 18/18 | 18/18 | `4572323.0` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 77.63300 | 91.21455 | 125.67890 | **1.17x** | **1.62x** | 18/18 | 18/18 | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 398.87500 | 1388.46655 | 1444.54575 | **3.48x** | **3.62x** | 18/18 | 18/18 | `3256555432.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 45.40850 (164.06 KiB/f) | 57.33370 (164.06 KiB/f) | 134.66145 (164.06 KiB/f) | **1.26x** | **2.97x** | 18/18 | 18/18 | `600864.5` (PASS) |

Malphas recorded a lower median on **18/22** cases against Flecs and **22/22** against Bevy ECS.

Compared with the run of 22 December on the same laptop (`3e5f705`), Malphas is slower in four cases. `01` goes from 98.8 to 186.9 us, `02` from 19.7 to 85.6 us, `09` from 46.4 to 49.4 us and `18` from 1214 to 1315 us. A bisection puts the cost of `02` and most of that of `01` at `8af48b5`, which widened entity generations from 16 to 31 bits. The largest gains are in `14` (29.98 to 7.52 us), `22` (1136 to 399 us) and `23` (403.6 to 174.4 us). Flecs and Bevy stay within 11% of that run in every case.

## Engine Subsystems Excluded from the ECS Count

Case 20 uses a native Malphas snapshot. Case 23 compares the Malphas SIMD animation pool with scalar ECS loops in the other engines.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 20 | `20_snapshot_roundtrip_50k` | 622.57050 (3534.1 MB/s) | N/A* | N/A* | n/a | n/a | n/a | n/a | `25049499.4` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 174.39750 | 1436.33705 | 1522.69180 | **8.24x** | **8.73x** | 18/18 | 18/18 | `60793.0` (PASS) |

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 180.8160 / 186.91550 / 209.8278 | 226.6460 / 243.32100 / 272.9818 | 582.6670 / 609.16350 / 643.8703 |
| `02_batch_insert_10k` | 80.6600 / 85.61900 / 97.5132 | 37.8160 / 38.43050 / 41.0055 | 249.8020 / 258.03300 / 286.7724 |
| `03_simple_iter_10k` | 2.2490 / 2.29600 / 2.5949 | 2.2496 / 2.25755 / 2.3023 | 3.3604 / 3.41235 / 3.5908 |
| `04_frag_iter_26x64` | 0.1690 / 0.17250 / 0.1991 | 0.2419 / 0.25615 / 0.3113 | 0.1719 / 0.19135 / 0.2542 |
| `05_heavy_math_10k` | 8.7130 / 9.02500 / 9.8805 | 22.3132 / 22.37050 / 23.4409 | 26.8667 / 27.01690 / 28.3652 |
| `06_sparse_changed_2rdrs` | 0.3260 / 0.33900 / 0.3864 | 10.7443 / 10.76515 / 10.8713 | 8.0415 / 8.08770 / 8.1755 |
| `07_hierarchy_4lvl_10k` | 7.0880 / 7.23150 / 9.4466 | 16.5947 / 16.62445 / 16.7545 | 118.6003 / 121.03355 / 123.4543 |
| `08_add_remove_10k` | 350.5580 / 352.49250 / 363.2333 | 474.2710 / 479.57850 / 483.8963 | 790.3260 / 802.48550 / 816.5602 |
| `09_random_lookup_10k` | 49.1740 / 49.35400 / 49.7507 | 40.7365 / 41.05160 / 42.6060 | 63.9571 / 64.37385 / 65.4488 |
| `10_parallel_iter_64k` | 3.1810 / 3.37350 / 5.7101 | 3.9570 / 4.26220 / 5.5530 | 22.1731 / 23.07990 / 24.9216 |
| `11_dynamic_blobs_10k` | 0.9590 / 0.99400 / 1.0156 | 4.3002 / 4.31885 / 4.5876 | 4.7941 / 5.23695 / 6.0931 |
| `12_sparse_dontfrag_10k` | 163.1230 / 165.59700 / 169.1654 | 869.2040 / 875.75100 / 881.2946 | 616.7340 / 623.11550 / 628.0982 |
| `13_mn_relations_10k` | 247.8320 / 248.89950 / 254.3380 | 5314.3710 / 5416.10300 / 5531.4865 | 417.9330 / 422.59650 / 426.9846 |
| `14_deep_12lvl_dfs_10k` | 7.4060 / 7.51700 / 7.8578 | 31.2690 / 31.40385 / 31.6784 | 148.6361 / 150.04900 / 153.2312 |
| `15_scale_iter_100k` | 59.7340 / 60.84950 / 65.7919 | 56.1994 / 57.13775 / 58.3618 | 66.9388 / 71.49910 / 73.1396 |
| `16_scale_parallel_250k` | 16.1590 / 17.79300 / 23.4328 | 17.5019 / 18.83945 / 20.6682 | 47.9710 / 52.77520 / 61.2002 |
| `17_sparse_changed_uniform_1pct` | 1.7910 / 1.83350 / 1.8937 | 10.7606 / 10.78630 / 11.0525 | 9.2075 / 9.34230 / 9.5112 |
| `18_churn_spawn_despawn_50k` | 1307.1590 / 1314.90350 / 1323.0609 | 1760.0980 / 1796.33500 / 1820.5685 | 3633.2680 / 3681.28700 / 3753.0984 |
| `19_mixed_frame_sim_50k` | 86.0710 / 87.32950 / 88.6370 | 123.3587 / 125.43380 / 127.3856 | 202.9601 / 205.44695 / 214.8856 |
| `20_snapshot_roundtrip_50k` | 595.4380 / 622.57050 / 645.2801 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 77.2030 / 77.63300 / 80.1458 | 86.8392 / 91.21455 / 94.7458 | 118.3652 / 125.67890 / 133.5428 |
| `22_dirty_tile_broadphase_spatial_50k` | 391.9670 / 398.87500 / 435.0400 | 1372.0142 / 1388.46655 / 1407.3135 | 1427.3260 / 1444.54575 / 1479.4749 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 172.5130 / 174.39750 / 192.2236 | 1430.0640 / 1436.33705 / 1483.3935 | 1520.8358 / 1522.69180 / 1548.8641 |
| `24_ecs_to_gpu_scene_mirror_100k` | 45.2250 / 45.40850 / 46.8885 | 56.8349 / 57.33370 / 64.4413 | 133.5140 / 134.66145 / 137.0763 |

## Measurement Scope

- These timings describe the tested CPU, builds and workloads. Paired wins are descriptive counts.
- Cases 01, 02 and 18 include different allocation and registration paths. Case 02 includes allocating a Bevy ID vector. Malphas reuses a buffer and Flecs returns a pointer.
- Cases 06 and 17 time two readers after the writes. Detection operates on Bevy entities, eight-row Malphas tiles or Flecs tables.
- Case 13 checks 20,000 directed edges in an untimed replay and 15,000 after deletion. The checksum counts sources with at least one target before and after deletion.
- Case 14 measures propagation after the setup reparents.
- Case 22 includes grid queries. The overlap count, ID sum and sum of per-query XORs must each agree exactly.
- Case 24 times CPU staging of aligned batches. It checks 2,100 packets and 168,000 bytes per frame and a sample of the last two buffers. GPU transfers are outside the measurement.
- [Raw timings, round orders, checksums and SHA-256 digests](baseline_linux_x86_64.json)

## Startup and asset bake on the RTX 3070 Ti Laptop

2026-12-26, commit `b4a43936`, driver 620.85.02, same laptop as above. Process wall time in milliseconds, from launch to exit. The files were already in the page cache, so these are new processes, not first reads from disk. The Player and editor rows render one 1920 x 1080 headless frame with `showcase.mpak` and include Vulkan setup and teardown. `--check-player` runs init, tick and shutdown without rendering.

| Operation | Runs | First | Min | Median | Max |
| --- | ---: | ---: | ---: | ---: | ---: |
| `malphas_baker.py --generate-showcase` | 5 | 525.6 | 500.1 | 525.6 | 540.4 |
| Player, `--check-player` | 5 | 280.6 | 217.0 | 223.6 | 280.6 |
| Player, one headless frame | 5 | 674.3 | 667.0 | 693.5 | 706.1 |
| Editor, one headless frame | 5 | 883.0 | 858.9 | 874.9 | 883.7 |
| Player, empty driver shader cache | 3 | 3559.8 | 3489.8 | 3548.9 | 3559.8 |
| Editor, empty driver shader cache | 3 | 3738.0 | 3637.8 | 3738.0 | 3772.0 |

The last two rows start with an empty `__GL_SHADER_DISK_CACHE_PATH`, as the first launch after an install or a driver update does. The commands are the ones listed for the [EPYC host](#startup-and-asset-bake).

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
