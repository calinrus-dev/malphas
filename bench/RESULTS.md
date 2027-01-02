# Malphas Planar ECS Benchmark Results

Generated `2027-01-02T05:33:52Z` at `a7b8ba3fe8ecfe6d99c7e6fd99cd3a26864941ac` (modified working tree). No benchmarked source differs from the commit.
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
| 01 | `01_simple_insert_10k` | 115.97050 | 255.68950 | 626.11850 | **2.20x** | **5.40x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 17.97900 | 51.26800 | 259.73350 | **2.85x** | **14.45x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 2.41650 | 2.29295 | 3.38060 | 0.95x | **1.40x** | 4/18 | 18/18 | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.17900 | 0.25200 | 0.22585 | **1.41x** | **1.26x** | 17/18 | 15/18 | `3626.0` (PASS) |
| 05 | `05_heavy_math_10k` | 9.13150 | 22.79495 | 27.32045 | **2.50x** | **2.99x** | 18/18 | 18/18 | `13888.0` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.34350 | 10.79470 | 8.18850 | **31.43x** | **23.84x** | 18/18 | 18/18 | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 7.34600 | 16.74245 | 123.03945 | **2.28x** | **16.75x** | 18/18 | 18/18 | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 373.80800 | 480.71700 | 798.29150 | **1.29x** | **2.14x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 49.86850 | 41.17515 | 64.43580 | 0.83x | **1.29x** | 0/18 | 18/18 | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 3.89850 | 4.97600 | 24.24555 | **1.28x** | **6.22x** | 15/18 | 17/18 | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 1.02250 | 4.55380 | 5.36905 | **4.45x** | **5.25x** | 18/18 | 18/18 | `2659995.0` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 191.51250 | 877.01000 | 630.06500 | **4.58x** | **3.29x** | 18/18 | 18/18 | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 249.22300 | 6609.44100 | 417.45750 | **26.52x** | **1.68x** | 18/18 | 18/18 | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 7.52000 | 32.48340 | 149.98745 | **4.32x** | **19.95x** | 18/18 | 18/18 | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 63.93800 | 58.55915 | 70.23955 | 0.92x | **1.10x** | 0/18 | 17/18 | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 25.95500 | 19.37240 | 58.56970 | 0.75x | **2.26x** | 7/18 | 17/18 | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 1.98200 | 10.80730 | 9.28870 | **5.45x** | **4.69x** | 18/18 | 18/18 | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 1246.71850 | 1801.30250 | 3775.94400 | **1.44x** | **3.03x** | 18/18 | 18/18 | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 87.86650 | 122.26305 | 205.77290 | **1.39x** | **2.34x** | 18/18 | 18/18 | `4572323.0` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 80.54200 | 79.80455 | 122.24415 | 0.99x | **1.52x** | 4/18 | 18/18 | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 383.73600 | 1409.44640 | 1490.43520 | **3.67x** | **3.88x** | 18/18 | 18/18 | `3256555432.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 46.05300 (164.06 KiB/f) | 58.44055 (164.06 KiB/f) | 137.60505 (164.06 KiB/f) | **1.27x** | **2.99x** | 18/18 | 18/18 | `600864.5` (PASS) |

Malphas recorded a lower median on **17/22** cases against Flecs and **22/22** against Bevy ECS.

## Engine Subsystems Excluded from the ECS Count

Case 20 uses a native Malphas snapshot. Case 23 compares the Malphas SIMD animation pool with scalar ECS loops in the other engines.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 20 | `20_snapshot_roundtrip_50k` | 699.55850 (3145.1 MB/s) | N/A* | N/A* | — | — | — | — | `25049499.4` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 176.02950 | 1437.79490 | 1535.32900 | **8.17x** | **8.72x** | 18/18 | 18/18 | `60793.0` (PASS) |

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 106.9740 / 115.97050 / 126.5792 | 233.0710 / 255.68950 / 300.3436 | 582.1240 / 626.11850 / 678.3771 |
| `02_batch_insert_10k` | 16.4900 / 17.97900 / 21.0483 | 38.8930 / 51.26800 / 58.0709 | 251.0400 / 259.73350 / 310.4582 |
| `03_simple_iter_10k` | 2.2620 / 2.41650 / 2.8259 | 2.2574 / 2.29295 / 2.5105 | 3.3619 / 3.38060 / 4.1053 |
| `04_frag_iter_26x64` | 0.1730 / 0.17900 / 0.2233 | 0.2436 / 0.25200 / 0.3038 | 0.1680 / 0.22585 / 0.3018 |
| `05_heavy_math_10k` | 8.8690 / 9.13150 / 9.8419 | 22.3888 / 22.79495 / 23.8873 | 26.9370 / 27.32045 / 29.8626 |
| `06_sparse_changed_2rdrs` | 0.3300 / 0.34350 / 0.3700 | 10.7421 / 10.79470 / 11.9525 | 8.0542 / 8.18850 / 8.9482 |
| `07_hierarchy_4lvl_10k` | 7.1740 / 7.34600 / 12.0943 | 16.6197 / 16.74245 / 16.8199 | 117.5724 / 123.03945 / 129.7992 |
| `08_add_remove_10k` | 361.4440 / 373.80800 / 399.7830 | 474.7320 / 480.71700 / 494.8076 | 785.5730 / 798.29150 / 811.0736 |
| `09_random_lookup_10k` | 49.0460 / 49.86850 / 52.1552 | 41.0475 / 41.17515 / 42.3223 | 63.9974 / 64.43580 / 67.8670 |
| `10_parallel_iter_64k` | 3.4380 / 3.89850 / 15.1656 | 4.2806 / 4.97600 / 37.5166 | 22.7949 / 24.24555 / 24.7913 |
| `11_dynamic_blobs_10k` | 0.9650 / 1.02250 / 1.1214 | 4.3639 / 4.55380 / 5.7950 | 4.8751 / 5.36905 / 5.7874 |
| `12_sparse_dontfrag_10k` | 188.1910 / 191.51250 / 201.6831 | 872.8120 / 877.01000 / 968.1051 | 619.9190 / 630.06500 / 649.3627 |
| `13_mn_relations_10k` | 247.6900 / 249.22300 / 255.2450 | 5575.2250 / 6609.44100 / 6795.6256 | 411.7680 / 417.45750 / 442.4134 |
| `14_deep_12lvl_dfs_10k` | 7.4520 / 7.52000 / 7.7512 | 31.2749 / 32.48340 / 34.6963 | 148.3230 / 149.98745 / 164.2866 |
| `15_scale_iter_100k` | 62.4540 / 63.93800 / 66.8415 | 57.2796 / 58.55915 / 59.3578 | 68.3128 / 70.23955 / 75.1141 |
| `16_scale_parallel_250k` | 16.2940 / 25.95500 / 72.7105 | 15.8656 / 19.37240 / 60.7424 | 49.9540 / 58.56970 / 104.2111 |
| `17_sparse_changed_uniform_1pct` | 1.9180 / 1.98200 / 2.1462 | 10.7812 / 10.80730 / 12.1266 | 9.1535 / 9.28870 / 9.8888 |
| `18_churn_spawn_despawn_50k` | 1240.4720 / 1246.71850 / 1271.6230 | 1735.3260 / 1801.30250 / 1889.2666 | 3625.9090 / 3775.94400 / 3898.8143 |
| `19_mixed_frame_sim_50k` | 86.8660 / 87.86650 / 94.3987 | 120.2785 / 122.26305 / 141.2220 | 202.0268 / 205.77290 / 223.2428 |
| `20_snapshot_roundtrip_50k` | 646.6350 / 699.55850 / 765.7895 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 79.3550 / 80.54200 / 88.3249 | 79.0743 / 79.80455 / 84.0647 | 118.1910 / 122.24415 / 128.2687 |
| `22_dirty_tile_broadphase_spatial_50k` | 370.9100 / 383.73600 / 403.6228 | 1361.3809 / 1409.44640 / 1457.2095 | 1427.6415 / 1490.43520 / 1656.9361 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 173.2020 / 176.02950 / 201.5619 | 1430.6679 / 1437.79490 / 1471.0416 | 1523.8150 / 1535.32900 / 1559.9545 |
| `24_ecs_to_gpu_scene_mirror_100k` | 44.7190 / 46.05300 / 47.3888 | 57.6563 / 58.44055 / 72.2699 | 135.4160 / 137.60505 / 147.6355 |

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

2026-12-26, commit `dcb7fe74`, driver 620.85.02, same laptop as above. Not repeated at `a7b8ba3f`. The operations ran in turns, with the Vulkan loader limited to the NVIDIA driver through `VK_DRIVER_FILES`. Process wall time in milliseconds, from launch to exit. The files were already in the page cache, so these are new processes, not first reads from disk. The Player and editor rows render one 1920 x 1080 headless frame with `showcase.mpak` and include Vulkan setup and teardown. `--check-player` runs init, tick and shutdown without rendering.

| Operation | Runs | First | Min | Median | Max |
| --- | ---: | ---: | ---: | ---: | ---: |
| `malphas_baker.py --generate-showcase` | 9 | 557.1 | 351.5 | 559.9 | 598.0 |
| Player, `--check-player` | 9 | 139.9 | 73.9 | 115.6 | 171.6 |
| Player, one headless frame | 9 | 644.0 | 424.5 | 589.9 | 702.1 |
| Editor, one headless frame | 9 | 582.1 | 582.1 | 757.0 | 769.3 |
| Player, empty driver shader cache | 5 | 2077.9 | 2077.9 | 2106.3 | 2214.2 |
| Editor, empty driver shader cache | 5 | 2279.5 | 2276.6 | 2279.5 | 3678.7 |

The last two rows start with an empty `__GL_SHADER_DISK_CACHE_PATH`, as the first launch after an install or a driver update does. The commands are the ones listed for the [EPYC host](#startup-and-asset-bake).

No process was pinned, so each run depends on the core where Linux places it. In five more runs of each kind, the medians on P-cores are 356 ms for the bake, 500 ms for the Player frame and 595 ms for the editor frame. On E-cores they are 615, 568 and 750 ms.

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
