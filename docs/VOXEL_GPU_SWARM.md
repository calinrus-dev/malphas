# GPU-First Voxel World Readiness Audit (`MALPHAS_SWARM_MODE_EXTERNAL_VOXEL`)

Technical readiness audit and integration contract for GPU-first destructible voxel games (such as **Goetia**) built externally on top of **Malphas**.

---

## 1. Verified Engine Capacities & Hardware Limits

Every limit below is verified directly against the current C11 PAL and Slang shaders:

| Subsystem | Symbol / Location | Verified Capacity / Value | Notes |
| --- | --- | --- | --- |
| GPU Swarm entity cap | `MALPHAS_SWARM_MAX_ENTITIES` (`pal/vk_swarm.h`) | **1,048,576** slots | Clamped safely in `malphas_vk_swarm_configure()` |
| CPU-hot ECS reserve | `MALPHAS_SWARM_CPU_RESERVE` (`pal/vk_swarm.h`) | **65,536** slots (`0..65535`) | One per entity of a world. Swarm occupies `[65536, 65536 + count)` |
| Initial GPU instance table | `MAX_SCENE_INSTANCES` (`pal/vk_internal.h`) | **65,536** slots | Reported at startup in `MalphasVkCaps.max_gpu_instances` |
| Dynamic instance table growth | `grow_instance_buffers()` (`pal/vk_swarm.c`) | Up to **1,114,112** slots | Automatically reallocates `buf_inst_xform`, `buf_inst_meta`, `buf_indirect_p1`, `buf_indirect_p2`, and `buf_vis_flags` when `65536 + count > instance_capacity`, so any swarm grows the initial table |
| Indirect-count draw cap | `vk_graph.c` (`max_draws`) & `vk_renderer.c` (`maxDrawCount`) | `r->instance_capacity` | Both cull phases and both `vkCmdDrawIndexedIndirectCount` passes use grown capacity |
| Mesh asset pool | `MAX_MESH_ASSETS` (`pal/vk_internal.h`) | **2,048** meshes | Slot `0` is the built-in unit cube (`[-0.5, 0.5]^3`) |
| Swarm event ring | `MALPHAS_SWARM_EVENT_RING_CAP` (`pal/vk_swarm.h`) | **1,024** events/frame | Host-cached coherent RAM (`GpuSwarmEvent32`, zero WC BAR reads) |
| Inactive swarm tax | `swarm_count == 0` (`pal/vk_swarm.c`) | **0 bytes VRAM / 0 dispatches** | Strictly opt-in; zero overhead for non-voxel projects |

> **Hardware Limit Check (`65,536` vs `1,048,576`):**
> Malphas already grows all five GPU instance and indirect-draw buffers beyond `65,536` up to `1,114,112` slots when `malphas_vk_swarm_configure(r, count, MALPHAS_SWARM_MODE_EXTERNAL_VOXEL)` is invoked. However, note two practical hardware details:
> 1. `MalphasVkCaps.max_gpu_instances` reflects the initial `65,536` allocation at device init (before swarm configuration).
> 2. `vkCmdDrawIndexedIndirectCount` is subject to the GPU driver's `VkPhysicalDeviceLimits::maxDrawIndirectCount` (typically `>= 2^30` on desktop Vulkan 1.3 drivers, though some mobile/integrated GPUs cap it lower). With 6-neighbor surface culling + 2-phase Hi-Z occlusion culling, visible surface voxel draws per frame typically stay well below `100,000`.

---

## 2. Memory Budget (`16x16x16` Chunk = 4,096 Voxels)

### CPU-Side Chunk Storage (Game Layer)

| Field | Footprint per `16x16x16` Chunk | 1,024 Chunks (`16x4x16` ring) |
| --- | --- | --- |
| `color_argb: UInt32[4096]` | 16,384 B (16.0 KiB) | 16.0 MiB |
| `hardness_damage: UInt8[4096]` | 4,096 B (4.0 KiB) | 4.0 MiB |
| `surface_bitset: UInt64[64]` | 512 B (0.5 KiB) | 0.5 MiB |
| Chunk header + slot map metadata | ~512 B | 0.5 MiB |
| **Total CPU Chunk RAM** | **~21.0 KiB / chunk** | **~21.0 MiB** |

### GPU-Side Surface Voxel Pool (`MALPHAS_SWARM_MODE_EXTERNAL_VOXEL`)

Only **exposed surface voxels** (typically `10%–18%` of solid blocks = `400–740` voxels/chunk) occupy GPU Swarm slots. In voxel mode, Malphas skips allocating the three orbit/field SOA buffers (saving 48 B/slot):

| Buffer | Bytes / Slot | 65,536 Slots | 262,144 Slots | 1,048,576 Slots |
| --- | --- | --- | --- | --- |
| `buf_voxel_in` (`MalphasVoxelInstance32`, ReBAR coherent, one per frame in flight) | 64 B | 4.00 MiB | 16.00 MiB | 64.00 MiB |
| `buf_alive_bitset` + `buf_free_stack` (DEVICE_LOCAL) | 4.125 B | 0.26 MiB | 1.03 MiB | 4.13 MiB |
| `buf_inst_xform` (`GpuInstanceXform`) | 64 B | 4.00 MiB | 16.00 MiB | 64.00 MiB |
| `buf_inst_meta` (`GpuInstanceMeta`) | 16 B | 1.00 MiB | 4.00 MiB | 16.00 MiB |
| `buf_indirect_p1` + `buf_indirect_p2` (2 × 20 B) | 40 B | 2.50 MiB | 10.00 MiB | 40.00 MiB |
| `buf_vis_flags` (`uint32_t`) | 4 B | 0.25 MiB | 1.00 MiB | 4.00 MiB |
| **Total GPU Swarm + Instance VRAM** | **192.125 B** | **~12.0 MiB** | **~48.0 MiB** | **~192.1 MiB** |

A **262,144-slot** surface pool fits **350–650 active chunks** in just **~48 MiB** of VRAM while maintaining `<= 2` CPU draw calls per frame. The [lighting grid](#44-voxels-in-shadows-and-gi) adds 16 MiB to a pool of any size.

---

## 3. What Malphas Already Provides

External voxel games inherit the full engine stack without forking internals:

1. **GPU-Driven Visibility Pipeline:** Two-phase compute Frustum + Conservative Hi-Z Indirect Occlusion Culling (`shaders/cull_hiz.slang`) feeding a compact `R32G32_UINT` + `D32_SFLOAT` Visibility Buffer (`shaders/visibility.slang`). Occluded cave walls, underground chunks, and back-side terrain are rejected on GPU with zero CPU draw-call scaling.
2. **0.00 ms GPU Cursor Picking:** Visibility Resolve writes the hovered pixel's `entity_id` (`0x80000000 | inst_slot`) directly to coherent readback memory (`MalphasVkCaps.picked_entity_id`), enabling exact O(1) hovered-voxel identification alongside DDA raycasts.
3. **Sirius RCPG Global Illumination & PBR Resolve:** Cook-Torrance GGX direct lighting, multi-light BDA (`1,024` dynamic lights), Sirius GI world cache, AgX/ACES/Neutral tonemapping, TAA, bloom, and atmospheric sky (`shaders/visibility_resolve.slang`).
4. **Freestanding Mojo Simulation Packages:**
   - `packages/ecs` (archetype ECS). Deterministic FNV-64 state hashing and replay live in `modules/sim_runtime/replay.mojo`.
   - `packages/physics` (rigid-body simulation for shattered voxel debris bursts & swept queries).
   - `packages/input`, `packages/math`, `packages/vfs`, `deps/stolas` (GPU SDF UI).
   - `deps/phoenix` (`phx_audio` real-time modal impact synthesis scaled by material hardness + Vulkan FDTD acoustic IR baking).

---

## 4. What This Integration Adds

### 4.1 `MalphasVoxelInstance32` (32-Byte Portable POD)

Defined in [pal/malphas_abi.h](../pal/malphas_abi.h), verified in [pal/vk_swarm.h](../pal/vk_swarm.h), and mirrored in [runtime/abi/host.mojo](../runtime/abi/host.mojo) (`VoxelInstance32`):

| Offset | Field | Type | Semantics |
| --- | --- | --- | --- |
| `0` | `pos[3]` | `float[3]` | World-space voxel center `(x, y, z)` |
| `12` | `scale` | `float` | Uniform voxel edge scale (`<= 0.0f` hides & culls slot) |
| `16` | `color_argb` | `uint32_t` | `0xAARRGGBB`: `R,G,B` = sRGB albedo; `A` = `0` or `255` for default matte dielectric (`roughness=0.82, metallic=0.0`), `1..254` encodes roughness (`A & 0x0F`) and metallic (`(A >> 4) & 0x0F`) |
| `20` | `damage_u8_packed` | `uint32_t` | `[7:0]` = grayscale hardness/damage mask (`0` = darkest/hardest intact, `255` = pure white/fractured shatter threshold); `[31:8]` = user chunk/mesh tags |
| `24` | `mesh_id` | `uint32_t` | Mesh asset index (`0` = unit cube) |
| `28` | `flags` | `uint32_t` | Bit 0 (`MALPHAS_VOXEL_FLAG_HIDDEN = 1u`) hides slot; Bit 1 (`MALPHAS_VOXEL_FLAG_EMISSIVE = 2u`) enables linear emissive glow |

### 4.2 External Voxel Mode & Zero-Tax Static Frames

- `malphas_vk_renderer_set_swarm(renderer, count, MALPHAS_SWARM_MODE_EXTERNAL_VOXEL)` (`mode = 2u`) allocates the ReBAR host-coherent `MalphasVoxelInstance32` input buffer (`buf_voxel_in`) and skips orbit SOA buffers.
- `malphas_vk_swarm_write_voxels(r, first_slot, voxels_ptr, count)` (and public wrapper `malphas_vk_renderer_write_swarm_voxels`) validates bounds against overflow, copies the updated slice into host memory, and adds it to the ranges of the next frame.
- `shaders/gpu_swarm.slang` (`cs_swarm_step`) scatters active voxels directly into `GpuInstanceXform` (axis-aligned scale + exact bounding sphere) and `GpuInstanceMeta` (`material_id = color_argb`, `flags = 1 | INSTANCE_VOXEL_ARGB | (damage_u8 << 8)`), clearing `flags = 0` for hidden/empty slots so `cull_hiz.slang` skips them immediately.
- When no voxels change between frames, `malphas_vk_swarm_record_pass()` emits **0 compute dispatches** (`0.0 us` GPU scatter cost) while `DEVICE_LOCAL` instance buffers remain live for Hi-Z culling and rendering.

### 4.3 Visibility Buffer ARGB & Grayscale Damage Mask Shading

- `shaders/visibility.slang` sets bit 31 on the vertex-to-fragment `material_id` for `INSTANCE_VOXEL_ARGB` instances so `fs_main` bypasses bindless alpha-mask table lookups (preventing false discards from unrelated `.mpak` material slots).
- `shaders/scene_common.slang` (`eval_voxel_material`, `eval_voxel_damage_albedo`) and `shaders/visibility_resolve.slang` unpack `color_argb` via exact sRGB-to-linear conversion with **zero texture fetches and zero extra BDA loads**, progressively whitening albedo and carving procedural fracture cracks from `damage_u8 = 0` (hardest/intact) to `damage_u8 = 255` (pure white / about to shatter).

### 4.4 Voxels in Shadows and GI

`shaders/voxel_grid.slang` keeps the voxels around the camera in a grid of `128 x 128 x 128` cells, with flags for bricks of `8 x 8 x 8` to skip empty space. Sun shadows, ray-traced AO, ReSTIR visibility and bounces, spatial reuse, the World Cache, reflections, volumetric fog and the shadows of local lights trace it beside the meshes. Each ray tests the exact cube of a voxel and reads its color, roughness and emission from the instance.

- **Cells.** The scale and the alignment that most visible voxels share set the edge and the corners of the cells. With voxels of 1 m, the window reaches 56 to 72 m from the camera, depending on its position in the window. It moves once the camera is 8 cells off its center.
- **Cost.** 16 MiB for each pool. The `VoxelGrid` pass clears and fills the grid in a frame where a cube appears, moves, changes size or goes, or where the window moves. A new color or damage value needs no build, but a change of `MALPHAS_VOXEL_FLAG_EMISSIVE` does. A pool with a voxel that moves in every tick rebuilds in every frame. Without a pool there is no buffer and no pass.
- **Two voxels per cell.** A third one in the same cell is left out, the one that covers least of it. Voxels much smaller than most others can leave gaps that let light through. A voxel wider than 16 cells is left out.
- **Shape.** The cube of a voxel stands for it, also with another `mesh_id`.
- **Local lights.** Voxels stop the first six lights with shadows that reach a pixel, in both tiers. `visibility_resolve_voxel.frag.spv` and its ray-query variant do this, and only a frame with a pool and such a light uses them. Without ray query, meshes still let local lights through. A light inside a voxel lights nothing outside of it, so place it beside the cube.
- **Lamps.** The grid lists up to 1,024 emissive voxels in the window. GI samples them directly and weights each sample against the bounces that meet the same lamp. With more of them in the window, only bounces find them, and small lamps are noisy.
- **Edits.** A cube that appears, moves, changes size or goes marks the World Cache within 1.5 m. Marked cells keep their light and settle a little sooner: 90% of the old light is gone after 20 updates instead of 22. Cubes written one after another share boxes of up to 4 m. Past 8,192 boxes in a frame, the whole cache is marked. A new color or emission marks nothing. Rays read it in the same frame, and bounced light follows over some frames.
- **Not covered.** Voxels outside of the window cast no shadow and appear in no reflection.

`tests/test_voxel_grid.c` compares the rays with a test of every cube. `tests/test_voxel_lighting.py` renders closed rooms, one of them glossy and one with a lamp, and a wall in front of the sun and of a point light.

---

## 5. Boundary Audit: Game Layer vs Optional Future Engine Upgrades

### Belongs in the External Game Repository (Goetia)

- Deterministic procedural world generation (FNV-64 seed, 2D terrain heightmap, 3D cave noise, depth-stratified hardness curves, biome ARGB palettes).
- `16x16x16` chunk streaming ring around the player camera (fixed-size pool, zero per-frame heap allocations).
- Per-chunk 6-neighbor surface extraction & O(1) neighbor reveal on block destruction (no full-chunk remeshing needed).
- Free-list allocator mapping exposed surface voxels to `[0, swarm_count)` slots and calling `write_swarm_voxels` on dirty ranges.
- DDA 3D mining/placement raycast, O(1) voxel-grid player collision, first/third-person camera controller, dynamic debris bursts (`packages/physics` + `packages/ecs`), and hardness-scaled modal audio (`deps/phoenix`).

### Implemented v0.2.0 Upgrades

1. **Direct Core ABI `MalphasSwarmTable` (32B POD):** Exposed at `MalphasGpuTelemetry.swarm_table_ptr` (byte offset `120`, preserving the 128-byte telemetry layout and 64-byte `MalphasHostRenderTable`) and mirrored in `runtime/abi/host.mojo` (`SwarmTable`). `sim_bind_host_swarm_resource()` keeps the address in the ECS resource `SwarmLink` under `RESOURCE_HOST_SWARM_HASH` (`0x4D4C50485357524D`), before `sim_tick_project_systems()` in both Workbench Play and standalone Player. The `systems/` of a project call `sim_configure_voxels(world, slots)` once and `sim_write_voxels(world, first, voxels)` for each changed range, both from `sim_runtime`. The voxels belong to the world: a scene change, a restart and the end of Play free them. A pool from `--swarm N` stays until a project configures its own. [`samples/procgen_nav_terrain`](../samples/procgen_nav_terrain/README.md) is an example.
2. **Sub-Range Compute Scatter:** `SwarmPushConstantsGPU` (`120 B <= 128 B`) now passes `(dirty_first, dirty_count)`. `malphas_vk_swarm_write_voxels()` keeps up to 32 half-open ranges of written slots, joined when fewer than 1,024 slots lie between them. The next frame copies and dispatches each on its own, `ceil(dirty_count / 64)` workgroups, so two blocks edited at both ends of the world cost two workgroups. Meanwhile `ctrl->alive_count` uses the exact CPU-cached visibility counter (zero write-combined BAR reads and zero global atomics).
3. **Live `VkCaps.max_gpu_instances` Sync & `maxDrawIndirectCount` Clamp:** `malphas_vk_renderer_begin_frame()` refreshes `caps->max_gpu_instances = r->instance_capacity` so dynamic buffer growth beyond `65,536` slots propagates cleanly to Mojo, and `malphas_vk_effective_max_draws()` clamps both Hi-Z cull dispatches and `vkCmdDrawIndexedIndirectCount` against `VkPhysicalDeviceLimits::maxDrawIndirectCount` (offset `560`).

### Collision of a Chunk

`sim_set_voxel_collider` in `sim_runtime` turns the solid bits of a chunk into a static triangle mesh, two triangles per exposed face. Rays, characters and debris meet it from the next physics step on. An edit rebuilds the whole chunk, so its cost follows the exposed faces of the chunk and not the size of the edit. Each chunk also closes its own sides, which neighbors then cover. On the `16 x 12 x 16` sample chunks, the slowest of 40 rebuilds measured `1.20 ms` idle (`2.40 ms` under heavy host load; face emission and mesh build, excluding the next-step body swap), so collect all edits of a tick into one call and use smaller chunks (for example `8 x 8 x 8` or `12 x 8 x 12`) if you rebuild them frequently on a 60 Hz budget. See [Colliders and bodies](WORKBENCH.md#colliders-and-bodies).

### Optional Future Malphas Upgrades

1. **Optional GPU Compute 6-Neighbor Surface Culler & Chunk Pre-Cull:** Only needed if a future game streams `>500,000` raw voxel edits per second or exceeds `1,048,576` active surface voxels simultaneously.
