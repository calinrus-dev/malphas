# Malphas benchmarks

Choose the workload that matches your question. CPU cases time specific
operations in three ECS implementations. Vulkan runs exercise the Malphas
Player. A faster CPU staging loop alone says little about frame delivery.

| Question | Run or read | Recorded results |
| --- | --- | --- |
| How long does an ECS operation take? | [CPU protocol](#cpu-comparison) · [24 cases](#cpu-workloads) | [CPU report](RESULTS.md) · [Linux x86-64 trial data](baseline_linux_x86_64.json) |
| How close is Sirius GI to path-traced references? | `bench/run_golden_master.py` with a local reference cache | 12 scenes on [RTX 3070 Ti Laptop](GPU_RESULTS.md#sirius-reference-scenes-on-nvidia-geforce-rtx-3070-ti-laptop-gpu) and [RTX PRO 6000 Blackwell](GPU_RESULTS.md#sirius-reference-scenes-on-nvidia-rtx-pro-6000-blackwell-server-edition) |
| What does a larger GPU swarm cost? | [Swarm and visibility](#swarm-and-visibility) | [GPU frame and pass timings](GPU_RESULTS.md) |
| How do camera position and scene geometry affect frame time? | [Ten-camera suite](#ten-camera-scene-suite) · [Scene preparation and coverage](SCENES.md) | [Bistro](BISTRO_RESULTS.md) · [Sponza](SPONZA2022_RESULTS.md) · [Emissive hall](ZERODAY_RESULTS.md) |
| What does the local light loop cost? | [Point lights](#point-lights) | [Light measurements and separate shadow checks](LIGHTS.md) |
| How do the physics compare with other engines? | [Scenes, method and limits](PHYSICS.md) | A cloud Xeon against Box3D, Jolt, Rapier, PhysX and MuJoCo, and an i7-12700H against the first three |
| Can an Android device render the showcase offscreen? | [Android device check](ANDROID.md) | One device and driver, with two rendering paths. This checks rendering and teardown only. |

Run commands from the **repository root**. The recipes below keep new
measurements separate from the checked-in reports. Read
[which files get replaced](#output-files) before refreshing a reference.

## Quick start

These checks use synthetic records and fixtures. They require Python 3.11+
and run without building the engines, downloading scenes or starting Vulkan.

```sh
python3 -B tests/test_ecs_bench.py
python3 -B tests/test_gpu_bench.py
```

For the broader Python suite, run `pixi run test-bench` with the submodules
initialized. Some tests compile small C or Slang programs. Check the skip
count when tools are missing. Passing the tests verifies the harness and
specific fixtures. Timing a machine requires a separate run.

## CPU comparison

The [runner](run_all.py) compares **22 shared ECS workloads**. It reports
two subsystems separately. Only Malphas runs the native snapshot case (20).
All three engines run case 23, which compares the Malphas SIMD animation
pool with scalar ECS loops in Flecs and Bevy.

On Linux, use Python 3.11+ and the toolchains for the engines you select.
The first build may need network access. Outputs go to `bench/build/`.

| Implementation | Build and inputs |
| --- | --- |
| [Malphas](malphas/bench_malphas_lib.mojo) | Mojo on PATH or through Pixi. The runner builds a shared library (`-I packages -I bench/malphas`, with zero `modules/` or `runtime/` imports) from the safe public `ecs` API, a thin [C-ABI shim](malphas/bench_abi.mojo), and a [C11 driver](malphas/bench_malphas_driver.c) with GCC. |
| [Flecs](flecs/bench_flecs.c) | GCC, GNU ld.bfd and LTO. The runner checks SHA-256 for the Flecs 4.2.0 amalgamation and recompiles its object. Seed missing `flecs.c` and `flecs.h` from `FLECS_CACHE_DIR` or let it fetch them into `bench/.cache/flecs/`. |
| [Bevy ECS](bevy/src/main.rs) | Rust with edition 2024 support and Cargo. The [release profile](bevy/Cargo.toml) uses thin LTO and one codegen unit. Cargo builds with [the lockfile](bevy/Cargo.lock), `--release --locked` and a native CPU target. |

```sh
# One round per engine, including correctness checks
python3 bench/run_all.py --quick

# Limit the build and run to the listed engines and one workload
python3 bench/run_all.py --quick --engines flecs,malphas \
  --only 22_dirty_tile_broadphase_spatial_50k

# Three complete blocks of the six possible engine orders
python3 bench/run_all.py --full --seed 0 --no-write
```

The [protocol](ecs_protocol.py) runs each selected engine in a separate
process, sequentially within each round. The default 18 rounds give each
ordering three appearances. A seed reproduces the order. The timed code
inside each process can repeat a case many times. For example, case 01
reports a median of 15 internal samples per process.

- **Affinity.** With `taskset` and `sched_getaffinity`, automatic selection
  takes one allowed thread per core within 10% of the highest advertised
  frequency, falling back to the allowed CPU set if frequency data is
  missing. A child verifies the mask. Inspect `taskset -pc $$` first and
  use e.g. `--pin-cores 0,2,4,6,8,10` only if all six IDs are available.
  Without these tools the automatic run records unverified affinity and
  an explicit list fails.
- **Counters.** Add `--perf` for a separate Linux `perf stat` invocation
  of case 21 per engine. It covers the process, including setup. If the
  host denies hardware counters, the runner reports the reason.
- **Build reuse.** `--skip-build` trusts the binaries already in
  `bench/build/`. Rebuild after source, compiler, flag or machine changes.
  `--no-write` protects the two reference files while still allowing
  compilation, cache updates and console output.

### Read the CPU results

Read the report date, Git revision, dirty state, toolchains and CPU list
first. The JSON also retains build flags, binary and lockfile hashes,
round order, timings and checksums. Latencies are in microseconds. The p95
is interpolated across process results. A ratio above one means the
competitor's median was higher than the Malphas median.

A paired win counts a strictly lower Malphas time in the same round.
Ties give neither side a win. In the 16 December 2026 reference, case 07
gave Flecs a lower median (18.1943 µs against 18.4305 µs) while Malphas
won 11 of 18 paired rounds. These statistics describe that sample and
provide no significance test.

Recompute a comparison from the recorded trials without rerunning the engines.

```sh
python3 - <<'PY'
import json
from statistics import median

with open("bench/baseline_linux_x86_64.json") as source:
    report = json.load(source)
print(report["generated_at_utc"], report["git_commit"])
cases = [row for row in report["benchmarks"] if row["shared"] and not row["subsystem"]]
for rival in ("flecs", "bevy"):
    faster = wins = pairs = 0
    for row in cases:
        a = row["results"]["malphas"]["trials_us"]
        b = row["results"][rival]["trials_us"]
        faster += median(a) < median(b)
        wins += sum(x < y for x, y in zip(a, b, strict=True))
        pairs += len(a)
    print(rival, f"lower median {faster}/{len(cases)}, paired wins {wins}/{pairs}")
PY
```

The runner rejects missing or duplicate results, nonfinite values and
nonpositive timings. It checks the smallest and largest checksums across
rounds and engines with relative tolerance `1e-5` and absolute tolerance
`1e-2`. Three cases also have exact controls, even in single-engine runs.

| Case | Required result |
| --- | --- |
| 13 | An untimed insertion replay checks 20,000 directed edges. After deletion 15,000 remain. The checksum counts sources with a target across both states, 10,000 + 9,290 = 19,290. |
| 22 | 81,152 overlaps, ID sum 2,020,520,488 and sum of per-query XORs 1,235,953,792. The checksum must equal their sum. |
| 24 | 2,100 packets and 168,000 bytes per frame. The checksum samples three transform fields in the final two buffers. |

All 22 shared CPU workloads in [bench_malphas_lib.mojo](malphas/bench_malphas_lib.mojo)
use ordinary user-defined structs (`Pos`, `Vel`, `WorldPos`, `DataVal`,
`Blob4..64`, `SparseTagData`, `RenderTransform`, `GpuRenderMeta`, etc.) through
the safe public Mojo 1.3 `World`/`Query` API with automatic per-component
change detection, zero `unsafe_*`/`MutUntrackedOrigin`, zero built-in `COMP_*`
shortcuts, and zero `modules/renderer` imports, enforced by
`tests/test_ecs_bench.py`.

Case 22 also times the grid in [spatial.mojo](malphas/spatial.mojo), and case
23 the rig pool in [rig_pool.mojo](malphas/rig_pool.mojo). Both own raw storage
and live in this harness. The engine ships neither.

Interpret cases 01, 02 and 18 with their allocation and registration paths
in mind. In case 02 Bevy allocates an ID vector in the timed interval,
Malphas reuses a buffer and Flecs returns an internal pointer. Cases 06
and 17 time two non-destructive readers after the writes. Detection operates
on Bevy entities, eight-row Malphas per-component tiles or Flecs tables.

## Vulkan frame measurements

Use 64-bit Linux, a Vulkan 1.3 device and driver with GPU timestamp support,
a C11 compiler, Pixi and initialized Git submodules. The [Pixi tasks](../pixi.toml)
build the PAL, Player and shaders. The swarm and light tasks also bake
`build/assets/showcase.mpak`. A headless run still needs a Vulkan device.
It omits presentation and cannot measure display latency.

### Swarm and visibility

```sh
mkdir -p bench/.cache
pixi run bench-gpu --headless --out bench/.cache/swarm.md
```

The [swarm runner](run_gpu_bench.py) tests 0, 2,500, 100,000, 250,000 and
1,000,000 entities at 3840 × 2160 by default. It runs three trials with
10 warmup and 30 measured frames each. If hardware ray queries are active,
it repeats **only the zero-swarm case** with RT disabled. A separate
six-frame pass checks picking sphere 500,275 at the center pixel.

The first table reports medians of frame statistics in milliseconds. The
second reports medians of the last completed telemetry sample from each
trial in microseconds. Its Sirius column sums `SiriusInvalidate` and
`SiriusUpdate`, which also times the shadow, specular and fog dispatches
that run beside it. The step rate describes `GpuSwarmStep` alone.

Each trial samples a pass time from one frame. If p99 is far above the
average, another process may have used the GPU, and its time can land on
any pass. Repeat the run on an idle GPU first.

### Ten-camera scene suite

Prepare the packs once outside the timed run. Use a Python interpreter with
NumPy and Pillow for the two external scenes. Bistro uses Git LFS. Sponza
uses HTTP range requests. The importers use an installed KTX CLI or cache
a Linux x86-64 build. Retain the source credits and terms alongside the
local assets. Read [scene preparation](SCENES.md) for material and
geometry checks.

```sh
python3 scripts/fetch_bistro.py --bake --max-tex 1024
python3 scripts/fetch_sponza2022.py --bake --max-tex 1024
pixi run python3 scripts/fetch_zeroday.py --synthetic-emissive

# Short functional check, with no report changes outside the cache
pixi run bench-scenes --trials 1 --frames 8 --warmup 4 --out bench/.cache/smoke.json
```

| Scene | Cameras | Pack under `bench/.cache/` | Workload checks |
| --- | ---: | --- | --- |
| Bistro Exterior | 3 | `bistro/bistro_exterior.mpak` | 1,591 instances, 2,829,226 packed triangles, 266 PBR textures |
| Intel Sponza 2022 | 3 | `sponza2022/intel_sponza_2022.mpak` | 405 instances, 3,747,018 packed triangles, 49 PBR textures |
| Synthetic emissive hall | 4 | `zeroday/zeroday_emissive_10k.mpak` | 141 instances expand 260 packed triangles to 11,896 before culling, including 10,240 indexed emissive triangles |

The hall is generated locally. Its historical filename also appears in the
[standalone runner](run_zeroday_bench.py), which accepts a separate external
pack with three camera poses. Keep the pillar-occluded and open ring views
of the synthetic hall separate.

```sh
# Full run with automatic exposure
pixi run bench-scenes --out bench/.cache/scene-suite.json

# Separate run with fixed exposure
pixi run bench-scenes --fixed-ev100 1 --out bench/.cache/scene-suite-ev1.0.json
```

The [suite](run_scene_suite.py) rotates scene and camera order and alternates
path order between trials. Default settings use 1920 × 1080, three trials
per camera and path, 20 warmup frames and 120 measured frames. The final
two submissions drain the timing ring. Each sample represents one process.
Expect 60 samples on an RT-capable run or 30 on SDF alone. Add
`--require-rt` to fail when hardware ray queries are unavailable.

There are no timed screenshots, local Player lights or swarm instances.
The suite checks the device, backend, exposure, scene coverage and packed
inventory. It hashes the executable, Player, shaders and packs before and
after the run. Keep the JSON with its individual samples and hashes.

Fixed exposure accepts finite values from −32 to 32. It replaces scene
compensation, skips `AutoExposure` and applies `2^(-EV100)` before tone
mapping. EV 0 gives unit gain and EV 1 halves it. The runners check
`BENCH_EXPOSURE` and the pass list. Fixed runs reject `--write-md` and
require a separate output from the automatic suite. Compare like modes
because the pass lists differ.

### Point lights

```sh
pixi run bench-lights --width 640 --height 360 --counts 0 1 257 1024 \
  --frames 4 --warmup 2 --trials 1 --out bench/.cache/lights-smoke.json
pixi run bench-lights --out bench/.cache/lights.json
pixi run bench-lights --disable-rt --out bench/.cache/lights-sdf.json
```

The [runner](run_lights.py) compiles a temporary [Player adapter](lights_player.c)
that writes unshadowed point lights directly into the camera buffer.
It measures the opaque light loop at EV100 0, bypassing ECS packing and
asset import. The default sequence uses 0, 1, 16, 64, 256, 257 and 1,024
lights. Four trials alternate ascending and descending counts, with 30
warmup and 120 measured frames per count. Check `profile.rt` for the
actual scene path. Both runs can use SDF.

For equal wall-time windows, use `--seconds 4` in place of `--frames` and
`--warmup`. Read `wall_us` for the selected window. The PAL's `avg_wall_ms`
covers the entire post-warmup budget. `process_cpu_cores` can exceed one
when threads overlap. The [light guide](LIGHTS.md) explains spacing,
last-slot pixel controls, shadow checks and the earlier live-exposure data.

## Output files

All paths below are relative to `bench/` unless specified. The cache and
build directories are ignored by Git. Copy the evidence you want to keep
before reusing an output path. The RTX PRO 6000 Blackwell sections, the
startup tables of `RESULTS.md`, the reference scenes of `GPU_RESULTS.md` and
the host notes and captures of the scene reports are added by hand, so any
command below that replaces one of those files drops them.

| Command from the repository root | Output and replacement behavior |
| --- | --- |
| `python3 bench/run_all.py --full --seed 0` | Replaces `RESULTS.md` and `baseline_<system>_<arch>.json`. A bare invocation also defaults to full. Only all-engine, all-case runs with at least 18 rounds in complete blocks of six can write. Use `--no-write` to retain the references. |
| `pixi run bench-gpu --headless` | Replaces `GPU_RESULTS.md` by default. Use `--out` for another Markdown path and create its parent directory first. |
| `pixi run bench-scenes` | Writes `.cache/scene-suite.json` or an exposure-specific JSON. `--out` changes the JSON destination. Adding `--write-md` also replaces all three tracked camera reports, even with custom trial counts. |
| `pixi run bench-lights` | Writes `.cache/lights.json`. Use `--out` for another path. Control images are temporary unless you supply `--captures DIR`. |
| `pixi run bench-bistro`, `pixi run bench-sponza2022`, `pixi run bench-zeroday` | Prepare the corresponding pack and replace its tracked Markdown with a single run per camera and path. Use the ten-camera suite for repeated reference reports. |

For a single-scene investigation after the builds, call the
[Bistro](run_bistro_bench.py), [Sponza](run_sponza2022_bench.py) or
[hall](run_zeroday_bench.py) runner directly. Use `--headless`,
`--include-tier0` for an extra SDF run when RT is active and
`--out-json PATH` to save data. Omit `--write-md` to preserve the tracked
report. Bistro and Sponza also capture images under the scene's
`captures/` directory unless you add `--no-captures`. The
[three-scene Colab script](colab_l4_aaa_suite.sh) installs dependencies and
writes individual reports. Review it before use.

## Compare runs

1. **Match inputs.** Record the commit and local edits, exact command,
   device, driver, power mode, toolchains and hashes. Keep background builds
   out of timed runs. Separate preparation and first-run checks from
   measurement. Preserve slower trials and repeat close results.
2. **Match metrics.** GPU time sums timestamped passes. Overlapping passes
   can make the sum exceed elapsed time. Wall time measures intervals
   between frame starts. Scene reports take the median of each trial's
   statistic, including p99. PAL percentiles use linear interpolation.
   The light runner uses nearest rank for each trial's p99. Short smoke
   runs verify execution only.
3. **Check historical coverage.** Discard earlier RT timings with partial
   scene submission, SDF measurements limited to the first 48 slots and
   hall runs indexing only 5,120 triangles. Rebuild stale packs after
   importer changes. Matching instance counts alone cannot establish
   image parity between SDF proxies and ray-traced triangles.
4. **Investigate failed checks.** Start with the requested frame count,
   extent, actual GPU path and pass list. Check the pack hash and live
   inventory before comparing camera timings. For a cross-engine comparison,
   also match materials, light sources, exposure, antialiasing and output
   targets, then inspect reference images.

## CPU workloads

Pass the exact ID to `--only`. Case 24 ends at CPU packet preparation,
before transfer or rendering.

| ID | Timed workload |
| --- | --- |
| `01_simple_insert_10k` | Spawn 10,000 entities with position and velocity one at a time. |
| `02_batch_insert_10k` | Ingest 10,000 entities from 240 KB of external interleaved data. |
| `03_simple_iter_10k` | Integrate positions for 10,000 entities. |
| `04_frag_iter_26x64` | Update a scalar across 26 tagged archetypes of 64 entities. |
| `05_heavy_math_10k` | Integrate and rotate 10,000 entities with a sine and cosine approximation. |
| `06_sparse_changed_2rdrs` | Run two readers after clustered changes to 1% of 10,000 entities. |
| `07_hierarchy_4lvl_10k` | Propagate transforms through a four-level tree of 10,000 entities. |
| `08_add_remove_10k` | Add and remove velocity for 10,000 entities. |
| `09_random_lookup_10k` | Perform 10,000 checked lookups in deterministic pseudorandom order. |
| `10_parallel_iter_64k` | Integrate 65,536 entities on six threads. |
| `11_dynamic_blobs_10k` | Process components of 4, 12, 32 and 64 bytes across four archetypes. |
| `12_sparse_dontfrag_10k` | Insert, read and remove sparse components on 10,000 entities. |
| `13_mn_relations_10k` | Build and query 20,000 directed edges and delete 500 targets. |
| `14_deep_12lvl_dfs_10k` | Propagate 833 chains of 12 entities plus four roots after 100 setup reparents. |
| `15_scale_iter_100k` | Integrate 100,000 entities. |
| `16_scale_parallel_250k` | Integrate 250,000 entities on six threads. |
| `17_sparse_changed_uniform_1pct` | Run two readers after changing every hundredth entity in a set of 10,000. |
| `18_churn_spawn_despawn_50k` | Spawn 50,000, remove 25,000, respawn 25,000 and iterate survivors. |
| `19_mixed_frame_sim_50k` | Combine movement, hierarchy, dirty reads and 2,000 deferred commands. |
| `20_snapshot_roundtrip_50k` | Save and restore 50,000 entities in a fresh Malphas world. |
| `21_complex_entity_24comp_hot_cold_50k` | Update hot, medium and cold fields at different rates on 50,000 entities. |
| `22_dirty_tile_broadphase_spatial_50k` | Move 5% of 50,000 entities and run 2,000 bounding-box overlap queries. |
| `23_skeletal_hierarchy_skinning_2k_rigs` | Cull, interpolate and build skinning palettes for 2,000 rigs of 64 bones each. |
| `24_ecs_to_gpu_scene_mirror_100k` | Update 2,000 of 100,000 renderables, remove and replace 100, then stage 80-byte transform packets. |
