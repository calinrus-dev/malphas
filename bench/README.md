# Malphas Planar ECS Benchmark Suite

This suite compares 22 CPU workloads across Malphas Planar ECS, Flecs and Bevy ECS. The native Malphas snapshot (20) and SIMD animation pool (23) appear separately. A median win describes one workload on the recorded machine.

## Quick Start

```bash
# Run 18 rounds, three shuffled blocks of all six engine orders
python3 bench/run_all.py --full --seed 0

# Include optional Linux perf counters for case 21
python3 bench/run_all.py --full --perf

# Run smoke checks without updating the baseline
python3 bench/run_all.py --quick
python3 bench/run_all.py --quick --only 22_dirty_tile_broadphase_spatial_50k
python3 bench/run_all.py --quick --engines flecs,malphas

# Example for a host where all listed CPU IDs are available
python3 bench/run_all.py --full --pin-cores 0,2,4,6,8,10 --no-write

# Exercise the protocol with synthetic inputs and no engine builds
python3 -B tests/test_ecs_bench.py
```

Only full runs of all engines and cases with at least 18 rounds in complete blocks of six can update the reports. Use `--no-write` to preserve the published files. Use `--skip-build` only with binaries built for this checkout.

### Prerequisites

- Linux, Python 3.11 or later, GCC with C11, LTO and GNU ld.bfd, Rust with Cargo and edition 2024 support, and Mojo or Pixi.
- CPU pinning uses `taskset` and `os.sched_getaffinity`. Automatic selection uses one allowed thread per core within 10% of the highest advertised frequency when available. Without frequency data it uses the allowed CPU set. A child process verifies the requested mask before timing. If pinning tools are unavailable, automatic runs record unverified affinity and explicit CPU lists fail.
- Optional `--perf` collects hardware counters when the host permits access. The report records limitations.
- The runner caches Flecs v4.2.0 sources under `bench/.cache/flecs/` and checks both source files against pinned SHA-256 digests before each build. It recompiles the C object to avoid stale flags. Bevy uses [Cargo.lock](bevy/Cargo.lock) with `cargo build --release --locked`. Build outputs live under `bench/build/`.

## Suite Layout

- [run_all.py](run_all.py) builds engines, runs the suite and writes the reports. [ecs_protocol.py](ecs_protocol.py) schedules rounds, verifies affinity and validates benchmark output.
- [Malphas](malphas/bench_malphas_lib.mojo) uses `mojo build -I packages -I modules -I runtime --emit shared-lib` and a [C11 driver](malphas/bench_malphas_driver.c).
- [Flecs](flecs/bench_flecs.c) uses GCC with `-O3 -march=native -DNDEBUG -DFLECS_NDEBUG -flto=auto`.
- [Bevy ECS](bevy/src/main.rs) uses [release settings](bevy/Cargo.toml) with thin LTO, one codegen unit and `-C target-cpu=native`.
- [RESULTS.md](RESULTS.md) reports median latency, paired wins and trial spread. The [Linux x86-64 baseline](baseline_linux_x86_64.json) includes raw timings and checksums, round order, seed, machine and toolchain details, Git commit and dirty state, and SHA-256 digests of the binaries and Cargo.lock.

## GPU and frame measurements

Run the [nine-camera scene suite](SCENES.md) with `pixi run bench-scenes` after baking the three packs.
Use [the point-light benchmark](LIGHTS.md) for shading cost. The emissive hall measures a different workload.

For a fixed-exposure comparison, run `pixi run bench-scenes --fixed-ev100 1`. The three individual scene runners and the desktop Player PAL accept the same flag, with finite values from −32 to 32. The default keeps automatic exposure where available and preserves scene compensation.

Fixed mode replaces the scene compensation, skips the `AutoExposure` pass and disconnects its history. Malphas applies `2^(-EV100)` to linear color before tone mapping in both the HDR and direct resolve paths. EV 0 gives unit gain and EV 1 halves it. This convention does not calibrate sun intensity or establish photometric parity with other engines.

The runners verify `BENCH_EXPOSURE` and the pass list. The suite stores fixed samples separately, for example in `bench/.cache/scene-suite-ev1.0.json`. Use `--out` for another suite JSON file or `--out-json` for individual scenes. Fixed mode rejects `--write-md` to protect the tracked reports. Keep fixed and automatic runs separate when comparing timings because their GPU workloads differ.

Run `pixi run bench-gpu --headless` for the [swarm report](GPU_RESULTS.md) or `pixi run bench-bistro` for [Bistro](BISTRO_RESULTS.md). The offscreen target excludes presentation. The swarm report lists the median of per-trial frame statistics separately from the last completed per-pass sample of each trial. The CPU suite's scene mirror test measures packet preparation before a GPU transfer.

## Benchmark Catalog (01–24)

| # | ID | Workload |
|---:|---|---|
| 01 | `01_simple_insert_10k` | 10,000 one-by-one entity spawns (`Pos`, `Vel`), median of 15 rounds |
| 02 | `02_batch_insert_10k` | 10,000 bulk spawns ingesting external AoS RAM buffers (240 KB), median of 21 rounds |
| 03 | `03_simple_iter_10k` | 10,000 dense `Pos += Vel * dt` iterations (L1/L2 cache regime) |
| 04 | `04_frag_iter_26x64` | 26 distinct tag archetypes × 64 entities (`DataVal *= 1.0001`) |
| 05 | `05_heavy_math_10k` | 10,000 entities: integrate + Cody-Waite/minimax `fast_sincos` rotation |
| 06 | `06_sparse_changed_2rdrs` | 10,000 entities, 1% clustered mutations (`ents[0..100]`), 2 independent non-destructive readers |
| 07 | `07_hierarchy_4lvl_10k` | 10,000 entities in 4-level tree (`125 → 625 → 3125 → 6125`) full propagation |
| 08 | `08_add_remove_10k` | 10,000 archetype transitions: add `Vel` + remove `Vel`, median of 21 rounds |
| 09 | `09_random_lookup_10k` | 10,000 deterministic `xorshift32` checked entity lookups (`Pos.x + Pos.y + Pos.z`) |
| 10 | `10_parallel_iter_64k` | 65,536 entities parallel `Pos += Vel * dt` using six threads |
| 11 | `11_dynamic_blobs_10k` | 10,000 heterogeneous variable-size user structs (`4B`/`12B`/`32B`/`64B` across 4 archetypes; True Per-Field SoA `PlanarView[T]`) |
| 12 | `12_sparse_dontfrag_10k` | 10,000 non-fragmenting sparse-set insert + read + remove roundtrip |
| 13 | `13_mn_relations_10k` | 20,000 M:N `Likes` edges (10k sources × 2k targets) + wildcard query + 500 target deletes |
| 14 | `14_deep_12lvl_dfs_10k` | Propagation over 833 chains of 12 entities plus four roots after 100 setup reparents |
| 15 | `15_scale_iter_100k` | 100,000 dense `Pos += Vel * dt` (L2/L3 cache regime) |
| 16 | `16_scale_parallel_250k` | 250,000 parallel `Pos += Vel * dt` using six threads (L3/DRAM scaling) |
| 17 | `17_sparse_changed_uniform_1pct` | 10,000 entities, 1% uniformly scattered mutations (`i % 100 == 0`), 2 non-destructive readers |
| 18 | `18_churn_spawn_despawn_50k` | 50k spawn + 25k interleaved despawn + 25k respawn + iterate surviving checksum |
| 19 | `19_mixed_frame_sim_50k` | Unified 50k game frame: 30k integrate + 10k 4-level hierarchy + 1% dirty read + 2,000 deferred structural commands |
| 20 | `20_snapshot_roundtrip_50k` | 50,000-entity binary world snapshot save + fresh-world restore + Float64 checksum & MB/s (Malphas native) |
| 21 | `21_complex_entity_24comp_hot_cold_50k` | 50,000 complex 24-component entities (~416 B/ent: 6 Hot + 4 Medium + 14 Cold): 100% hot spatial (True Per-Field SoA `PlanarView[T]`) + 10% medium gameplay + 0.5% `Cold[T]` update over 100 frames |
| 22 | `22_dirty_tile_broadphase_spatial_50k` | 50,000 entities in `[0, 200)^3`: 5% moving/frame incremental Fat-AABB broadphase (packed 32B `Aabb32` `SpatialGrid`) + 2,000 deterministic `4x4x4` AABB overlap queries |
| 23 | `23_skeletal_hierarchy_skinning_2k_rigs` | 2,000 animated rigs × 64 topological bones (128,000 joints): frustum culling (~60% visible = 76,800 joints) + shortest-path NLERP + sequential `Mat3x4` palettes (`6.14 MB` capacity) |
| 24 | `24_ecs_to_gpu_scene_mirror_100k` | 100,000 renderables (32-bit `gpu_slot`): 2,000 aligned mutations + 100 despawns + 100 respawns per frame -> sequential write-only `80 B` `DirtyXformPacket` staging (`164.06 KiB/frame`) |

## Interpreting the Results

Each round runs the selected engines sequentially. A fixed seed reproduces the order. The default 18 rounds give each of the six permutations three appearances. A paired win counts a strictly lower Malphas time for the same case in the same round. Equal timings give neither side a win. The median comparison and the paired counts answer different questions and provide no statistical significance test.

The runner rejects missing or duplicate results, nonfinite values and nonpositive times. Floating-point checksums use a relative tolerance of `1e-5` and an absolute tolerance of `1e-2` within and across engines. Additional checks apply to every round, including single-engine runs.

- **13** checks the live destinations for every source after deletion. An untimed insertion replay checks the original graph. The two states contain 20,000 and 15,000 edges. The historical checksum counts sources with at least one target and must equal `10000 + 9290 = 19290`.
- **22** requires exactly 81,152 overlaps, an ID sum of 2,020,520,488 and a sum of per-query XORs of 1,235,953,792. Their integer sum must equal the reported checksum. The timing includes spatial grid queries.
- **24** requires 2,100 packets and 168,000 bytes per frame. The checksum samples three transform fields in the final two buffers. This is a CPU staging workload with aligned mutations. GPU transfer and rendering are outside its scope.

Cases 01, 02 and 18 use engine-specific allocation and registration paths. In case 02 Bevy allocates an ID vector inside the timed interval, Malphas reuses an existing buffer and Flecs returns an internal pointer. Cases 06 and 17 time two readers after the writes. Bevy detects changes by entity, Malphas by eight-row tile and Flecs by table.

---

## Live Vulkan 1.3 GPU & AAA Scene Benchmarks

- **Synthetic & Swarm GPU Suite (`bench/run_gpu_bench.py` -> [`GPU_RESULTS.md`](GPU_RESULTS.md)):** Benchmarks `#25` (2-phase Hi-Z indirect culling) and `#27` (`GPU_SWARM` up to `1,000,000` entities) plus Tier-1 HW RayQuery vs Tier-0 Global SDF Clipmap parity at native 4K.
- **Amazon Lumberyard Bistro Exterior (`scripts/fetch_bistro.py` + `bench/run_bistro_bench.py` -> [`BISTRO_RESULTS.md`](BISTRO_RESULTS.md)):** Ephemeral CC-BY 4.0 fetcher & mipmapped BC7 KTX2 baker (`2.83M` tris, `1,591` `MINST001` instances/BLASes, `132` materials, `264` BC7 KTX2 textures) benchmarked across 3 official Bevy Bistro exterior camera poses (`1920x1080`, `fov=60°`, Bevy sun direction) with `avg`/`p50`/`p99`/`1% low` GPU timestamp metrics. Run locally via `pixi run bench-bistro` or headless on cloud GPUs (e.g., Google Colab NVIDIA L4 24 GB) via `bash bench/colab_l4_bistro.sh`.
