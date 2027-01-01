# Headless scene measurements

The earlier RT runs built the top-level acceleration structure from the Player entity count. Rasterization submitted the packed scene. Retire those RT numbers. The old synthetic hall also indexed 5,120 emissive triangles despite reporting 10,240.

Use a Linux Vulkan device with timestamp support. The two external scene importers need Python with NumPy and Pillow. Use that interpreter for preparation. Fetch the data once, outside measurement. Retain the original attribution and usage terms with the local cache.

~~~sh
python3 scripts/fetch_bistro.py --bake --max-tex 1024
python3 scripts/fetch_sponza2022.py --bake
pixi run python3 scripts/fetch_zeroday.py --synthetic-emissive
pixi run bench-scenes --require-rt
~~~

Omit `--require-rt` to allow a device with only the SDF path. Run `pixi run test-bench` for log fixtures and geometry checks without a GPU. For a built checkout, run `python3 bench/run_scene_suite.py --trials 1 --frames 8 --warmup 4 --out bench/.cache/smoke.json` for a short functional check.

| Workload | Packed instances | Verification |
| --- | ---: | --- |
| [Amazon Lumberyard Bistro Exterior](BISTRO_RESULTS.md) | 1,591 | Three quaternion cameras, 60° vertical FOV |
| [Intel Sample Library, Sponza 2022](SPONZA2022_RESULTS.md) | 405 | Three look-at cameras. The optional swarm runs separately |
| [Synthetic hall](ZERODAY_RESULTS.md) | 141 | Four views, 80 panels × 32 cells × 4 triangles, verified against the packed geometry and the live Vose table |

## Cached materials

Rebuild both external packs after updating the importers. The suite and the standard per-scene reports check the required albedo entries, one-based material assignments and alpha flags before timing. A stale pack can have the correct triangle count and still render a transparent surface as opaque.

| Scene | glTF material index | Mode | Instances | Packed base alpha | Cutoff |
| --- | --- | --- | ---: | ---: | ---: |
| Bistro | Ten foliage materials | MASK | 173 | 255 | 128 |
| Bistro | 65, frosted glass | BLEND | 5 | 84 | — |
| Bistro | 123, lanterns | BLEND | 5 | 255 | — |
| Sponza | 21, dirt decals | BLEND | 4 | 89 | — |

The suite JSON records `bistro_masks` and `blend`. Older Sponza packs omit 8,140 triangles. The full pack has 3,747,018. Bistro keeps its 2,829,226 triangles, including 5,884 on the BLEND path. The Bistro importer inspects full-resolution RGB before resizing. Eight constant emission maps become linear material values. Two patterned signs retain their UVs and sRGB emission maps at the same 1,024 pixel cap as the other textures. The suite checks packed colors, both texture entries and 20,638 triangles in the live Vose table. Triangle selection uses the material factor. The sampled radiance includes the texture at the hit UV. Guide proxies lack UVs and use the coarsest available mip. Sponza also requires 8,098 indexed triangles from the light bulb material. These checks cover material references and packed values. Texture sampling, blending at depth discontinuities and transmission need visual tests. Keep historical timings separate whenever pack hashes or rendering work change.

## Hall sight lines

Run `python3 tests/check_emission.py` on a Vulkan RT device after building shaders, PAL and the host Player. The test samples a red, black and green panel with PNG and native KTX2 emission in opaque and BLEND draws. The general importer requires untransformed TEXCOORD_0. It accepts decoded RGB images or native sRGB RGBA8, BC7 and ASTC 4×4 KTX2 where supported. The Bistro importer uses the external KTX CLI for Basis sources.

Bistro keeps six scalar transmission materials on 46 instances (896 triangles). Material 49 uses 0.8. The other five use 1.0, including the emissive spotlight glass on 25 instances. The suite checks the packed factors and use counts and records them in `bistro_transmission` as bytes. Run `python3 tests/check_transmission.py` with the same build to verify background color, opaque depth, emission and shadow behavior. The forward pass refracts the opaque screen image at half resolution with fixed IOR 1.5. Both RT and SDF still cast a solid shadow in this test.

The ten-camera suite keeps the original nine poses. In the synthetic hall, `cam2_emissive_core` looks into a pillar 1.57 m away and remains an occlusion control. `cam4_ring_open` shifts X from −6.2 m to −2 m with the same target and 54° vertical FOV. The center line to the ring clears all 48 shafts. Compare these views separately. External packs supplied to the hall runner retain their three original poses.

## Reading a run

Both external importers preserve the fourth glTF tangent component. The packed tangent has unit length for positive handedness and half length for negative handedness. The suite rejects stale packs by counting the negative signs before timing. Bistro has 550,768 and Sponza has 134,935. Run `python3 tests/check_tangents.py` with NumPy to compare interleaved tangents against the general importer.

Run `python3 tests/check_normal_map.py` on a Linux Vulkan ray-query device after building the Player, PAL and shaders. At EV100 0, compare parallel tangents with a 120° pair whose midpoint has half length. The test checks both signs, a mirrored nonuniform scale and opposite sun directions on RT and SDF. It samples the median display green in the central 11 × 11 pixels at frame 24. A five-level tolerance allows for temporal noise. `python3 tests/check_shadows.py` also checks the 257th and 1,024th glTF lights against the same source in the first slot.

The JSON `resources` table counts manifest entries, distinct mesh and material IDs referenced by MINST records, triangles summed over those records, extra loaded slots and swarm instances separately. A reference does not imply a visible pixel. The synthetic hall has 260 triangles in four meshes. Its 141 instances expand to 11,896 triangles before culling, including 10,240 emissive triangles. Two additional meshes and two additional materials in the loaded pool are studio reserves. None is referenced by these instances.

The default `bench/.cache/scene-suite.json` contains three independent process runs per camera and path, rotating scene and camera order and reversing the tier order on alternate trials. Each sample measures 120 frames after 20 warmup frames at 1920 × 1080 without presentation, screenshots, local Player lights or swarm. For RT-capable devices the suite collects 60 samples. On SDF-only devices it collects 30. The summary takes the median of each per-run metric, including each run's p99. Keep the samples when publishing a comparison.

The runner checks device, extent, pass list, instance counts, frame counts, and scene and executable hashes. Each frame submits only initialized scene slots to RT or SDF. Both exclude the raster swarm. The PAL reports the last submitted counts, total frame submissions and the one-based index of the last incomplete submission (zero if complete throughout). The runner rejects missing history, incomplete submissions after warmup and a truncated TLAS. The final two submissions drain the timing ring. A partial scene, unexpected light, missing trial or inconsistent fallback aborts publication. GPU times sum timestamped passes. Wall times measure intervals between frame starts. Individual pass entries describe the last completed sample only.

## SDF coverage

The former clipmap considered only the first 48 slots. Discard its timings when measuring the current path. Each 4 × 8 × 8 tile now tests every initialized slot in batches of 1,856. The tile keeps spheres within the eight-voxel distance range and takes the minimum over the surviving analytic proxies. The batch size limits shared storage. It imposes no limit on the number of batches. As each block of 65,536 packed instances arrives, the renderer rebuilds all slices. After a change to the instances, eight frames refresh 16 slices each, and a scene at rest adds no update. When the window follows the camera by 2 m, the update fills the 16-voxel slab that the move exposes.

The SDF count records slots submitted to the builder. Disabled objects, editor gizmos and explicitly marked skylights remain filtered. Box and sphere proxies can over-occlude openings or miss fine detail. Matching slot counts do not imply matching triangle visibility.

The GPU regression permutes matching boxes across mesh IDs 1, 5 and 6 at 16 and 17 instances and checks the explicit sphere and skylight flags.

[Visual CI](../.github/workflows/visual-ci.yml) runs this shader regression and the guide comparison below on Lavapipe. To run it elsewhere, use a Linux Vulkan 1.3 device with buffer device addresses, scalar layout, 64-bit shader integers, the Vulkan development headers and loader. From the repository root run

~~~sh
pixi run build-shaders
cc -std=c11 -O2 -Wall -Wextra -Werror -Ipal -Ideps/stolas/pal -Ideps/phoenix/pal \
  tests/test_sdf_clipmap.c tests/sdf_dispatch.c -lvulkan -lm -o build/verify-sdf
build/verify-sdf build/shaders/sdf_clipmap.comp.spv
~~~

The probe reads back 16 slices in each cascade. It requires every sampled byte to be +127 (maximum distance) for empty and excluded inputs, including across world Y = 0. It also checks signed samples inside and outside a box and 786,432 voxel bytes after permuting 513 instances in sparse and dense tiles. A slab filled after a 2 m move along each axis must match a rebuild byte for byte.

### Guide BVH comparison

Run `pixi run bash tests/check_guide.sh`. The [fixture](../tests/test_guide_bvh.c) compares a full scan and the software guide BVH for 256 rays in each of eleven arrangements. It checks shadow and bounce hits, material, depth and entity lookup, including late instances, partial upload, self-exclusion, equal distances, rotating anchors, empty coverage and meshes that need a distance volume. Its `field=0..4` lines cover both sides of the 8,192-slot limit, where a march of the clipmap replaces the scan, and the instance that each hit resolves to. The guide uses mesh proxies. Triangle and alpha-mask coverage need separate checks.

Use [the separate light test](LIGHTS.md) for 0–1024 unshadowed points. A count of emissive triangles is neither a count of local lights nor a measure of samples per pixel.

## Cross-engine comparison

Camera poses and resolution alone cannot establish equal work. Match the input geometry, masks, PBR maps, samplers, sun, exposure, ambient lighting, antialiasing and output path first. Check a reference shadow and neutral material before timing. A failed feature match belongs in a separate native-renderer comparison.

Malphas currently uses a fixed solar color scaled by the environment, automatic exposure and temporal filtering. The sun metadata alone does not calibrate output. Use `LOCAL_SHADOWS | resolve_rt` to check the selected opaque pipeline. This suite disables local lights. The [local shadow test](LIGHTS.md) uses separate captures. Record missing features, shader variants, import losses and the original screenshots alongside release builds, repeated timings, frame tails and memory on the same device. Keep slow and inconclusive views in the report.
