# Malphas Planar ECS Benchmark Results

Generated `2026-12-26T17:21:46Z` at `dcb7fe74b9b19cdc3a6f86164832d5c0422ce1af` (modified working tree). No benchmarked source differs from the commit.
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
| 01 | `01_simple_insert_10k` | 104.85100 | 245.71650 | 626.69900 | **2.34x** | **5.98x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 02 | `02_batch_insert_10k` | 19.20700 | 38.39650 | 265.50300 | **2.00x** | **13.82x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 03 | `03_simple_iter_10k` | 2.33750 | 2.26110 | 3.37160 | 0.97x | **1.44x** | 1/18 | 18/18 | `827932.1` (PASS) |
| 04 | `04_frag_iter_26x64` | 0.17450 | 0.25345 | 0.19960 | **1.45x** | **1.14x** | 18/18 | 14/18 | `3626.0` (PASS) |
| 05 | `05_heavy_math_10k` | 8.96300 | 22.37675 | 26.96985 | **2.50x** | **3.01x** | 18/18 | 18/18 | `13888.0` (PASS) |
| 06 | `06_sparse_changed_2rdrs` | 0.34300 | 10.76370 | 8.08740 | **31.38x** | **23.58x** | 18/18 | 18/18 | `500900.5` (PASS) |
| 07 | `07_hierarchy_4lvl_10k` | 7.25950 | 16.65150 | 121.40420 | **2.29x** | **16.72x** | 18/18 | 18/18 | `16099.6` (PASS) |
| 08 | `08_add_remove_10k` | 351.67550 | 478.11700 | 801.62850 | **1.36x** | **2.28x** | 18/18 | 18/18 | `499950.0` (PASS) |
| 09 | `09_random_lookup_10k` | 49.35500 | 41.01570 | 64.15060 | 0.83x | **1.30x** | 0/18 | 18/18 | `264597219.5` (PASS) |
| 10 | `10_parallel_iter_64k` | 3.29350 | 4.00930 | 22.74435 | **1.22x** | **6.91x** | 17/18 | 18/18 | `21914792.1` (PASS) |
| 11 | `11_dynamic_blobs_10k` | 0.99600 | 4.36040 | 4.99895 | **4.38x** | **5.02x** | 18/18 | 18/18 | `2659995.0` (PASS) |
| 12 | `12_sparse_dontfrag_10k` | 164.29050 | 876.11200 | 626.35950 | **5.33x** | **3.81x** | 18/18 | 18/18 | `8280.0` (PASS) |
| 13 | `13_mn_relations_10k` | 250.52450 | 5414.10700 | 420.26050 | **21.61x** | **1.68x** | 18/18 | 18/18 | `19290.0` (PASS) |
| 14 | `14_deep_12lvl_dfs_10k` | 7.53950 | 31.40575 | 149.90205 | **4.17x** | **19.88x** | 18/18 | 18/18 | `62578.0` (PASS) |
| 15 | `15_scale_iter_100k` | 60.83550 | 57.33425 | 71.83995 | 0.94x | **1.18x** | 1/18 | 18/18 | `50511312.2` (PASS) |
| 16 | `16_scale_parallel_250k` | 18.79300 | 18.89895 | 52.83680 | **1.01x** | **2.81x** | 10/18 | 18/18 | `313139324.2` (PASS) |
| 17 | `17_sparse_changed_uniform_1pct` | 1.83750 | 10.78245 | 9.35830 | **5.87x** | **5.09x** | 18/18 | 18/18 | `496000.0` (PASS) |
| 18 | `18_churn_spawn_despawn_50k` | 1238.47000 | 1791.53700 | 3705.17400 | **1.45x** | **2.99x** | 18/18 | 18/18 | `21874874.5` (PASS) |
| 19 | `19_mixed_frame_sim_50k` | 87.82800 | 125.44680 | 205.50160 | **1.43x** | **2.34x** | 18/18 | 18/18 | `4572323.0` (PASS) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 77.82500 | 90.86485 | 125.94315 | **1.17x** | **1.62x** | 18/18 | 18/18 | `18852815.6` (PASS) |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 400.58100 | 1386.93540 | 1444.67760 | **3.46x** | **3.61x** | 18/18 | 18/18 | `3256555432.0` (PASS) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 43.76700 (164.06 KiB/f) | 57.31680 (164.06 KiB/f) | 135.32755 (164.06 KiB/f) | **1.31x** | **3.09x** | 18/18 | 18/18 | `600864.5` (PASS) |

Malphas recorded a lower median on **19/22** cases against Flecs and **22/22** against Bevy ECS.

Compared with the `v0.2.0` run of the same day (`b4a43936`), `02` goes from 85.6 to 19.2 us, `01` from 186.9 to 104.9 us and `18` from 1315 to 1238 us. Most of the extra time was page faults. Destroying a world returned its memory to the system, so the next world faulted its pages in again while the clock ran. [#527](https://github.com/calinrus-dev/malphas/pull/527) puts the tables of a world in one allocation and stops copying the spawner on each insert. Entity generations keep their 31 bits. The benchmark reuses heap memory. The engine maps new pages for a world, and there #527 measured 183 to 170 us for `01`. No other median moves by more than 6%, those of Flecs and Bevy included.

Compared with the run of 22 December (`3e5f705`), Malphas is slower in four cases: `01` (98.8 to 104.9 us), `09` (46.4 to 49.4 us), `16` (17.7 to 18.8 us) and `18` (1214 to 1238 us). The largest gains are in `14` (29.98 to 7.54 us), `22` (1136 to 401 us) and `23` (403.6 to 174.8 us). Flecs and Bevy stay within 8% of that run in every case.

`16` is a draw with Flecs: the medians differ by 0.6% and Malphas wins 10 of 18 rounds.

## Engine Subsystems Excluded from the ECS Count

Case 20 uses a native Malphas snapshot. Case 23 compares the Malphas SIMD animation pool with scalar ECS loops in the other engines.

| # | Benchmark | Malphas (µs) | Flecs v4.2.0 (µs) | Bevy ECS 0.20.1 (µs) | vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 20 | `20_snapshot_roundtrip_50k` | 626.31700 (3512.9 MB/s) | N/A* | N/A* | n/a | n/a | n/a | n/a | `25049499.4` (PASS) |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 174.77950 | 1431.69155 | 1523.58365 | **8.19x** | **8.72x** | 18/18 | 18/18 | `60793.0` (PASS) |

## Trial Spread (Min / Median / P95 in Microseconds)

| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |
|---|---:|---:|---:|
| `01_simple_insert_10k` | 101.9170 / 104.85100 / 117.5667 | 228.9380 / 245.71650 / 259.3596 | 581.9520 / 626.69900 / 660.8753 |
| `02_batch_insert_10k` | 16.9210 / 19.20700 / 22.8603 | 37.7590 / 38.39650 / 42.4453 | 252.8640 / 265.50300 / 296.2691 |
| `03_simple_iter_10k` | 2.2640 / 2.33750 / 2.5652 | 2.2503 / 2.26110 / 2.2948 | 3.2204 / 3.37160 / 3.5654 |
| `04_frag_iter_26x64` | 0.1690 / 0.17450 / 0.2013 | 0.2439 / 0.25345 / 0.3132 | 0.1679 / 0.19960 / 0.2661 |
| `05_heavy_math_10k` | 8.6950 / 8.96300 / 9.4581 | 22.2945 / 22.37675 / 23.1832 | 26.8274 / 26.96985 / 27.5272 |
| `06_sparse_changed_2rdrs` | 0.3330 / 0.34300 / 0.3601 | 10.7362 / 10.76370 / 11.5729 | 8.0497 / 8.08740 / 8.2108 |
| `07_hierarchy_4lvl_10k` | 7.1620 / 7.25950 / 8.0543 | 16.6038 / 16.65150 / 16.7246 | 118.6560 / 121.40420 / 123.9466 |
| `08_add_remove_10k` | 346.4420 / 351.67550 / 368.6622 | 473.8690 / 478.11700 / 484.6136 | 790.0550 / 801.62850 / 815.9438 |
| `09_random_lookup_10k` | 49.1180 / 49.35500 / 50.8950 | 40.8506 / 41.01570 / 41.2562 | 63.9721 / 64.15060 / 65.3280 |
| `10_parallel_iter_64k` | 3.1440 / 3.29350 / 3.9121 | 3.8668 / 4.00930 / 4.4020 | 22.2515 / 22.74435 / 23.4782 |
| `11_dynamic_blobs_10k` | 0.9590 / 0.99600 / 1.0132 | 4.2991 / 4.36040 / 5.1315 | 4.6460 / 4.99895 / 6.2782 |
| `12_sparse_dontfrag_10k` | 163.0970 / 164.29050 / 168.1037 | 869.7960 / 876.11200 / 910.7953 | 617.2160 / 626.35950 / 631.5785 |
| `13_mn_relations_10k` | 249.6290 / 250.52450 / 252.3849 | 5306.1440 / 5414.10700 / 5526.7221 | 414.0470 / 420.26050 / 425.1322 |
| `14_deep_12lvl_dfs_10k` | 7.5030 / 7.53950 / 7.8148 | 31.2164 / 31.40575 / 32.1992 | 147.9554 / 149.90205 / 154.2150 |
| `15_scale_iter_100k` | 59.5280 / 60.83550 / 61.3419 | 54.6654 / 57.33425 / 59.5381 | 66.7786 / 71.83995 / 86.4116 |
| `16_scale_parallel_250k` | 15.6560 / 18.79300 / 25.4617 | 16.5898 / 18.89895 / 23.8507 | 49.4613 / 52.83680 / 78.6555 |
| `17_sparse_changed_uniform_1pct` | 1.7800 / 1.83750 / 1.8767 | 10.7560 / 10.78245 / 11.2206 | 9.2474 / 9.35830 / 9.6611 |
| `18_churn_spawn_despawn_50k` | 1223.4840 / 1238.47000 / 1245.0408 | 1764.2100 / 1791.53700 / 1821.4364 | 3641.2040 / 3705.17400 / 3981.0641 |
| `19_mixed_frame_sim_50k` | 86.0930 / 87.82800 / 91.6771 | 123.4156 / 125.44680 / 131.6190 | 203.1943 / 205.50160 / 211.0174 |
| `20_snapshot_roundtrip_50k` | 602.1130 / 626.31700 / 704.4629 | N/A | N/A |
| `21_complex_entity_24comp_hot_cold_50k` | 77.0170 / 77.82500 / 78.1216 | 87.2957 / 90.86485 / 91.7658 | 118.6537 / 125.94315 / 128.3402 |
| `22_dirty_tile_broadphase_spatial_50k` | 391.3390 / 400.58100 / 543.7966 | 1369.0560 / 1386.93540 / 1417.4271 | 1429.2822 / 1444.67760 / 1481.8234 |
| `23_skeletal_hierarchy_skinning_2k_rigs` | 173.1900 / 174.77950 / 187.4258 | 1429.5581 / 1431.69155 / 1453.5128 | 1520.4050 / 1523.58365 / 1542.0876 |
| `24_ecs_to_gpu_scene_mirror_100k` | 43.2800 / 43.76700 / 44.4820 | 57.1213 / 57.31680 / 59.9694 | 133.5634 / 135.32755 / 143.3584 |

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

2026-12-26, commit `dcb7fe74`, driver 620.85.02, same laptop as above. The operations ran in turns, with the Vulkan loader limited to the NVIDIA driver through `VK_DRIVER_FILES`. Process wall time in milliseconds, from launch to exit. The files were already in the page cache, so these are new processes, not first reads from disk. The Player and editor rows render one 1920 x 1080 headless frame with `showcase.mpak` and include Vulkan setup and teardown. `--check-player` runs init, tick and shutdown without rendering.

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
