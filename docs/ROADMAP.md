# Engine Roadmap

## Current priorities

Start with [Malphas Workbench](WORKBENCH.md). The goal is to create a scene, save and reopen it, run project code on a disposable copy and reproduce its behavior in Player. The rows below are in delivery order. The middle column describes the available starting point. The last column lists work that still needs evidence.

| Work | What you can exercise now | Evidence needed to close the work |
| --- | --- | --- |
| Scene editing | Create a project and follow the [Workbench exercise](WORKBENCH.md). Edit materials, lights and transforms. | Undo and redo each edit, then branch after undo. Check the saved marker. Compare ECS and material bytes after saving and reopening an unchanged scene. Check field values after undo. Cover Cancel, Save and Discard on native close, failed writes and recovery after interruption. Keep a capture of the small Sanctum. |
| Projects and systems | Launch a trusted folder through `pixi run project-editor` with its path. Compare the data-only and systems-enabled modes. | Run Spin and MoveWithInput. Edit during Play and verify reload, including a build failure. Stop must restore the authored scene. Replay the same input in Player and compare transforms on the same ticks. |
| Gameplay authoring | Run the isolated packages and [subsystem tests](../tests/test_subsystems.mojo). | Exercise physics, character movement, Phoenix audio, input and animation from both the inspector and the command bus. Check contacts and audio across Play, Pause, Stop and restart. |
| Playable sample | Use the project template and existing scene packs independently. | Run a third-person Sanctum scene with the same project and systems in both entry points. Restart the world twice. Verify scene references and saved state. |
| Distribution | Extract the Linux archives. Check the [platform matrix](../README.md#platform--capability-matrix) and [Android report](../bench/ANDROID.md). | Start from an empty install outside the build tree. Verify loading, a rendered frame, input, audio and saving. Record Android surface creation and resume on a device. |

The target is parity between UI actions and the [command bus](../runtime/workbench/commands.mojo). Test each editing action as an `EditorCommand` sequence. Compare the UI result with the [agent tool mapping](../runtime/workbench/ai_bridge.mojo). Some actions, including single stepping, currently go through the palette. Defer new Sirius features, scene benchmarks, subsystems and renames during the first two steps. Fix reproducible defects as needed.

### Recording progress

Use the [contribution workflow](../CONTRIBUTING.md#find-an-open-task) to check for existing work. Record the commit, submodule revisions, host, command, expected result and observed result on the pull request. Include artifact checksums for packages and the camera and settings for captures. A skipped device check stays open. Repeat checks against the final revision when a change affects their result. [CI](CI.md) records the tested base and head. A draft or a merge into another working branch does not establish availability on `main`.

- **Source checks** · Start with [the test tasks](../pixi.toml). The project generator, systems loader and Workbench tests have distinct responsibilities.
- **Integration checks** · Exercise save, reopen, Play and Stop with a real project folder. Compare with [the Player lifecycle fixture](../tests/test_player_lifecycle.c), which covers a narrower contract.
- **Delivery checks** · Verify files after extraction and exercise the intended target. Retain the report for the matching artifact.

## Deferred verification milestones

1. **Scene parity before performance claims.** Keep one source manifest for Amazon Bistro and Intel Sponza. Compare three poses per scene at native 1920 × 1080 with documented sun, exposure, transfer function, shadows, anti-aliasing and warmup. Pair a controlled profile with native features on each engine. Verify cameras and visible content from unretouched captures. Require complete, matched work before ranking frame times.
   - Make sun and ambient intensity, exposure, local lights, temporal accumulation and post effects controllable. Record their effective values. Check the sun vector in the opaque, shadow and sky passes against one reference. Verify material masks, normal handedness, transmission, emission and decals against the source scene.
   - Run a camera path for flicker, ghosting and disocclusion. Record wall intervals, GPU pass sums, p95/p99, memory and loading time separately. Validate another GPU and a fresh checkout. Preserve losses, failed imports and raw samples.
2. **Comparable measurements.** Validate equal work outside the clock. Separate ECS, CPU staging, GPU pass times and complete frame intervals. Track [CPU](../bench/RESULTS.md) and [GPU](../bench/GPU_RESULTS.md) results independently.
3. **Distribution.** Assemble a Windows ZIP with core and shaders and test an extracted Player. Test Linux editor dependencies and installed headers on a clean host. Exercise the Android surface, multitouch and suspend/resume on hardware.
4. **Playable sample.** Exercise input, animation, physics, audio, save and restart on desktop and Android. Use an external project to test the [Linux SDK](../sdk/README.md) before publishing.
5. **Rust bindings.** Cover the calls exercised by the sample and prevent structural changes while views are borrowed.

## Current implementation and limits

| Area | Available today | What still needs validation |
| --- | --- | --- |
| Editing and projects | [Workbench](WORKBENCH.md) handles authoring and Play. The [project updater](PROJECT_UPDATES.md) compares a local project with the engine template. | Save before closing the native window. Check recovery and the [Workbench update path](WORKBENCH_UPDATE.md) separately from editing. |
| Core and SDK | [Standalone packages and engine modules](ARCHITECTURE.md#package-and-module-matrix) have separate import rules. C11 consumers can embed Planar ECS and physics through the [SDK](../sdk/README.md). | The Linux SDK archive still needs testing in an external project. Recheck borrowed views after structural changes. |
| Rendering | [GPU workloads](../bench/GPU_RESULTS.md) exercise optional swarm simulation. [Scene measurements](../bench/SCENES.md) cover three scenes. | Check buffer allocations and picking during swarm churn. Keep GPU timing separate from presentation. |
| Lighting | The [scene adapter](../modules/scene/scene_components.mojo) packs the first 256 enabled ECS lights. Packed assets can supply [up to 1,024 static lights](../bench/LIGHTS.md#static-gltf-lights) through the larger PAL buffer. | Compare tiled and clustered selection in sparse and dense scenes. Check the unshadowed SDF fallback and measure shadow cost separately from the unshadowed grid. Test animated light imports and editable entities. Check shadow stability when more than six lights per pixel qualify for ray queries. |
| Platforms | [Platform checks](ARCHITECTURE.md#22-native-windows-idle-waits-and-platform-checks) cover different parts of the stack. The [Android device run](../bench/ANDROID.md) used an offscreen target. | Test display surfaces, input and audio on real devices, including suspend and resume. Verify the complete extracted Windows Player and sustained rendering on Windows and macOS. |

### SDF coverage limits

The [regional builder and GPU probe](../bench/SCENES.md#sdf-coverage) cover packed geometry beyond the original 48-instance limit. The clipmap still represents imported meshes with analytic proxies. Compare openings, thin occluders and shadow boundaries with triangle visibility before claiming equivalent quality. Historical captures can predate the coverage change.

### Longer-term work

Use a CC0 rigged glTF character and a Poly Haven HDR environment for automated PSNR and SSIM comparisons against matched frames. Package `libmalphas_android_pal.so` with Gradle. Test rollback and snapshot replication separately.

The [historical milestone record](https://github.com/calinrus-dev/malphas-engine/blob/8541771384d640d3b32b6e32a2af5f29f730fa33/docs/ROADMAP.md#baseline-shipped) preserves earlier designs, performance targets and measurements. For the scope of each result, use the [benchmark index](../bench/README.md) and its linked reports.

## External Library Policy

| Location | Allowed Dependencies | Forbidden |
| :--- | :--- | :--- |
| **`packages/`, `modules/` and `runtime/` (Mojo core and libraries)** | Freestanding Mojo and [permitted package imports](ARCHITECTURE.md#package-and-module-matrix). | Any C/C++/Python library, OS `stdlib` I/O, coroutine `parallelize`, CUDA/vendor-locked SDKs, JSON/image/mesh parsers, third-party GUI/physics/audio headers. |
| **`pal/` (C11 Platform Boundary)** | C11 stdlib, shared universal PAL submodule (`deps/stolas`: Wayland/XCB/macOS Cocoa, lock-free `JobPool` on Linux/macOS/Android, TLSF VRAM allocator, KGEN shim), dynamic Vulkan 1.3+ loader, and audited leaf C/C-ABI shims (`deps/phoenix` PipeWire/ALSA/WASAPI/CoreAudio/AAudio audio + Vulkan/MoltenVK FDTD, `zstd`, optional opaque physics bridge). | C++ STL/exceptions leaking across ABI, heavyweight frameworks (`SDL`, `Qt`, `Boost`), C++ VMA, FreeType/HarfBuzz, `miniaudio`/FMOD/Wwise. |
| **`scripts/` (offline build and bake tools)** | Offline converters and optimizers (`cgltf`, `meshoptimizer`, `Basis Universal`/`libktx`, `msdfgen`, `slangc`, `spirv-val`, `zstd`). | Linking offline tools into the Mojo core or runtime `pal/` binaries. |
| **`bench/` (Comparative Harness)** | The [CPU harness](../bench/README.md#cpu-comparison) caches Flecs under `bench/.cache/` and builds Bevy through Cargo using its lockfile. | Committing vendored third-party source trees, build artifacts, or host-private paths. |
