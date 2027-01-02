# Migration Guide

One section per release, the newest first. A pull request that breaks the API adds its note to `docs/migration.d/`, and the release commit moves the notes here ([API policy](API_POLICY.md#add-a-migration-note)).

## v0.11 to v0.12

### `animation`: `AnimStateMachine.update` removed

Code that drives an `AnimStateMachine` directly has to act. `update` sampled the clips of a new transition, started its inertial offset and then called `step`. Objects that the engine animates do not change.

Before:

```mojo
fsm.update(dt, clips, clip_count)
```

After:

```mojo
if fsm.inertia_pending:
    # Sample both clips, each at two times, and pass the poses to the offset.
    # _sample_pose used the state's looping flag rather than clip.looping, and
    # set source speed to 0 when prev_holding was true and the state did not loop.
    fsm.inertia.begin(source, source_other, source_dt, target, target_other, target_dt, fsm.blend_duration_s)
    fsm.inertia_pending = False
var state = fsm.states[fsm.current_state]
fsm.step(dt, 1.0, clips[unsafe_offset=Int(state.clip_idx)].duration, state.looping)
```

`anim_velocity_sample` of `animation.inertia` gives the second time of each clip and the `dt` between the two.

## v0.10 to v0.11

### `physics`: `physics_collect_events` writes triggers first

The events of a trigger come before those of contacts. A loop that stops at the first event of another kind has to start with triggers now. One that reads `kind` needs no change.

Before:

```mojo
var i = 0
while i < bank.event_count and bank.events()[unsafe_offset=i].kind == PHYS_EVENT_COLLISION: i += 1
```

After:

```mojo
var i = 0
while i < bank.event_count and bank.events()[unsafe_offset=i].kind == PHYS_EVENT_TRIGGER: i += 1
```

Scenes and saved games keep their layout. A `Joint` of kind distance with `rest_length` 0 and a `high_limit` above 0, which did nothing before, now has a cone: set `high_limit` to -1 to take it away. Build the systems of a project again.

### packages: exports without a product are gone

Code that imports a name of this table has to change. The exports that stay without a product are stable, and `scripts/reach_exceptions.json` lists them. To keep a removed one, copy it from the tag `v0.10.0`.

| Package | Gone | Use instead |
| --- | --- | --- |
| `animation` | `RootMotionDelta`, `extract_root_motion_delta`, `anim_extract_root_motion`, `anim_clip_sample_bone` | Nothing. No product moved an object by its root bone. |
| `animation` | `CurveInterp`, `CURVE_STEP`, `CURVE_LINEAR`, `CURVE_EASE_IN_OUT`, `CURVE_CUBIC_HERMITE`, `ScalarKeyframe`, `TransformKeyframe`, `curve_wrap_time`, `eval_scalar_curve`, `eval_transform_curve`, `verify_curve_layouts` | `Ease` and `TweenPool` of `tween`. Import `CurveWrap` and `WRAP_*` from `animation` or `animation.cues`. |
| `animation` | `anim_pose_blend`, `anim_pose_blend_masked`, `BlendSpace2D` | `BlendSpace1D`, the layers and `PoseInertializer`. |
| `animation` | `AnimTransition`, `MAX_ANIM_TRANSITIONS`, `AnimStateMachine.add_transition`, `AnimStateMachine.sample_pose` | For transitions, `AnimStateMachine.force_state(state, fade_duration_s)`. `trigger` only stores an id for the caller. For `sample_pose`, `anim_clip_sample_pose` and then `fsm.inertia.apply`, with the clip of `prev_state` at `prev_time_s` while `inertia_pending` is true (`anim_clip_sample_pose` uses `clip.looping`, not the flag of the state). `step` no longer returns a `Bool`. |
| `ecs` | `PlanarView`, `EcsStatus`, `ecs_arch_planar_view`, `ecs_for_each_planar`, `ecs_for_each_planar_ctx`, `planar_col_named`, `planar_field_index`, `planar_load_tile_named`, `planar_read_row`, `planar_span_named`, `planar_store_tile_named`, `planar_write_row` | `MutPlanar` and `ReadPlanar`, from the slabs of a query. |
| `ecs` | `SoATileView`, `ecs_arch_blob_view`, `ecs_arch_cold_view`, `slab_load_blob_f32_tile`, `slab_store_blob_f32_tile` | `MutSlab.blob`, `MutSlab.mut_blob` and `ReadSlab.blob`. |
| `ecs` | `ecs_get_cold`, `ecs_register_cold`, `ecs_set_cold` | `Cold[T]` in a query. |
| `ecs` | `add_col_4x`, `copy_col_4x`, `fma_col_4x`, `scale_col_4x` | `add_field`, `fma_all` and `scale_field` of `MutPlanar` and `MutSlab`. To copy, a loop of `load_tile` and `store_tile`. |
| `ecs` | `ecs_make_query_typed`, `ecs_make_query_cache_256`, `EcsWorld.query_scratch` | `World.query`. |
| `ecs` | `ecs_cmd_push` | `World.commands`. |
| `ecs` | `ecs_read_events`, the `EventReader` of `ecs.registry` | The typed `EventReader` that `ecs` exports. |
| `ecs` | `RelationId` | Nothing. No function took or returned it. |
| `math` | `Mat3x4Tile`, `aabb_sphere_overlap_tile`, `aabb_transform_tile`, `mat3x4_mul_tile`, `quat_from_yaw_tile`, `quat_rotate_vec3_tile`, `quat_to_mat3x4_tile` | `Quat` and `Mat3x4`, one at a time. |
| `math` | `Mat4f.perspective_vk`, `Mat4f.transform_point`, `FrustumSIMD.from_box`, `FrustumSIMD.from_view_proj` | `sim_view_projection` in a project, and `FrustumSIMD.from_planes`. |
| `math` | `FloatingOriginPos`, `remap_f32` | Nothing. No world has a floating origin. |
| `physics` | `BodyKind`, `body_kind_from_u32`, `ShapeKind`, `shape_kind_from_u32`, `shape_kind_to_u32`, `collider_shape_kind`, `JointKind`, `PhysicsEventKind` | The `UInt32` constants, which every function takes. |
| `physics` | `physics_mesh_raycast`, `physics_trimesh_raycast`, `physics_spherecast`, `physics_trimesh_resolve_sphere`, `TriMeshTriangle`, `verify_trimesh_layout` | `physics_raycast` and `physics_sweep_sphere`, with the mesh in a static body. |
| `physics` | `physics_sync_from_soa`, `physics_sync_from_spans`, `physics_sync_to_soa`, `physics_sync_to_spans` | The columns of `PhysicsWorld`. C has `mphys_soa_view` and `mphys_body_columns`. |
| `physics` | `physics_solve_joints` | `physics_step` with a joint bank. |
| `sirius` | `sirius_aabb_overlaps`, `sirius_cell_world_bounds`, `sirius_luminance_adaptive_ema_alpha` | Nothing. The shaders have their own. |
| `tween` | `CubicBezier`, `Timeline`, `TimeScaleController`, `SpringVec3`, `SpringQuat`, `springs_advance` | `Ease`, `TweenPool`, `Spring` and one `SpringFloat` for each component. |
| `vfs` | `MpakWriter`, `MpakEntryMode`, `mpak_write_begin`, `mpak_write_begin_span`, `mpak_write_add_entry`, `mpak_write_add_entry_path`, `mpak_write_add_span`, `mpak_write_finish`, `mpak_write_finish_status`, `mpak_write_abort`, `vfs_align_up_8`, `vfs_zero_bytes` | `scripts/baker/mpak_writer.py`. |
| `vfs` | `MpakSlice`, `mpak_read_slice`, `mpak_read_slice_hash` | `mpak_open_span` and `MpakReader.slice_span_hash`, as below. |
| `vfs` | `vfs_rd_u16_span`, `vfs_wr_u16_span`, `vfs_wr_u32_span` | `vfs_rd_u32_span`, `vfs_rd_u64_span` and `vfs_wr_u64_span`. |
| `vfs` | `mscene_save_span`, `mscene_load_span` | `mscene_save` and `mscene_load`. |
| `vfs` | `mscene_encode_overrides_span`, `mscene_overrides_required_size` | Nothing writes an override section. `mscene_open_overrides_span` still reads one. |
| `net` | The whole package and `samples/net_loopback` | The tag `v0.10.0`. |

Before:

```mojo
var slice = MpakSlice.empty()
var rc = mpak_read_slice(reader, "hit.wav", slice)
```

After:

```mojo
var bytes = reader.slice_span_hash(archive, vfs_fnv1a_64_span("hit.wav".as_bytes()))  # None without that entry
```

The layouts of `AnimStateMachine` and `SkinAnimGraph` are smaller, so rebuild the host, the core and the systems of a project together. Scenes, packs and saved games do not change.

## v0.9 to v0.10

### `animation`: `BlendWeights.sync_phase`, `RagdollBoneMap.unbind` and `RagdollBoneMap.bind_at_rest` are gone

No product called them. Code that advances a shared phase, or that takes the offset of a bone from a rest pose, now does so itself. To leave a bone to the animation, give it weight 0 in the mask of `blend_ragdoll_poses`.

Before:

```mojo
phase = weights.sync_phase(phase, dt)
_ = bones.bind_at_rest(bone, body, bone_pos, bone_rot, body_pos, body_rot)
bones.unbind(bone)
```

After:

```mojo
phase += dt / weights.duration_s
phase -= floor(phase)
var inv = body_rot.normalized().conjugate()
_ = bones.bind(bone, body, inv.rotate_vec3(bone_pos - body_pos), inv.mul(bone_rot))
mask.set_weight(bone, 0.0)
```

### physics, gameplay: array shapes of `VectorizedWorld` and the result of `NavAgents.send`

`VectorizedWorld` loses `obs_shape`, `act_shape`, `obs_strides` and `act_strides`. The arrays are still C-contiguous `Float32`, so the sizes give both. `NavAgents.send` returns a `NavPathStatus`, and the compiler warns about a call that ignores it.

Before:

```mojo
var shape = batch.obs_shape()
var strides = batch.obs_strides()
agents.send(key, goal, grid, scratch)
```

After:

```mojo
var shape = (batch.num_envs(), batch.obs_dim())
var strides = (batch.obs_dim() * 4, 4)
var status = agents.send(key, goal, grid, scratch)
```

A `.mlrp` recording of an earlier version has no hash of its first tick, so a replay with `check` refuses it. Record it again, or replay it with `"check":false`.

## v0.8 to v0.9

Rebuild every project library together with the host. The host ABI stays on 7. Code from `v0.7` also needs the edits of the [next section](#v07-to-v08).

### `ecs` and `math`: `App`, `State`, `Schedule` and eight matrix methods are gone

A program that builds its `World` in an `App` or runs systems from a `Schedule` now calls its systems itself, in order. No project template or sample with a `malphas.project` used them.

Before:

```mojo
var app = App(world^)
app.add_system[integrate, Mut[Pos], Read[Vel]](Stage.update)
app.update(dt)
```

After:

```mojo
def integrate(mut world: World, dt: Float32):
    var moving = world.query[Mut[Pos], Read[Vel]]()
    for slab in moving.slabs(world): slab.fma_all[Pos, Vel](dt)

integrate(world, dt)
```

- Keep the state of a game in a resource, and compare it in the tick in place of `State`, `NextState`, `on_enter`, `on_exit` and `run_if_state`. Count fixed steps in the caller in place of `FixedTime` and `FrameTime`. A project gets one tick of 1/60 s from its host.
- `Query.par_each_slab` still splits a system over the threads of the host. Call `world.flush_commands()` where the schedule had a barrier.
- Also gone from `ecs`: `Plugin`, `AppError`, `Stage`, `StageSlot`, `ScheduleSet`, `RunCondition`, `in_state`, `SystemCtx`, `ReadRes`, `MutRes`, `ACCESS_READ_RES`, `ACCESS_MUT_RES`, `World.schedule`, `ecs_schedule_add_typed`, `ecs_make_schedule`, `ecs_schedule_run`, `schedule_add_system_256`, `schedule_build`, `systems_conflict`, `EcsSchedule`, `SystemNode`, `ScheduleWaveDispatchCtx` and `SystemRunFn`. `access_is_disjoint` and `assert_disjoint_access` stay.

| Gone from `math` | Use |
| --- | --- |
| `Mat4f.from_trs(pos, rot, scale)` | `rot.to_mat3x4(pos, scale)` |
| `Mat4f.inverse_affine`, `Mat4f.from_mat3x4` | `Mat3x4.inverse_affine`, and keep the `Mat3x4` |
| `Mat4f.transform_dir`, `Mat3x4.transform_dir` | `Quat.rotate_vec3`, or the difference of two `transform_point` |
| `Mat4f.orthographic_vk` | The eight values of its `Mat4f` |
| `Quat.from_euler_xyz(x, y, z)` | `Quat.from_angles(x, y, z)`, which applies the roll, then the pitch and then the yaw |
| `Vec4f.xyz()` | `Vec3f(v.x, v.y, v.z)` |

`hud_resource` also changes what a host shares with the systems of a project, so build the project library together with the host.

### `behavior`: `Blackboard.scalar` is removed

A key keeps the type of its first write, so read it with the getter of that type. `get_f32` does not convert: for a key that `set_i32` or `set_bool` wrote, it returns its default.

Before:

```mojo
_ = board.set_f32(SPEED, 2.5)
var speed = board.scalar(SPEED).or_else(0.0)
var ammo = board.scalar(AMMO).or_else(0.0)  # Written with set_i32
```

After:

```mojo
_ = board.set_f32(SPEED, 2.5)
var speed = board.get_f32(SPEED, 0.0)
var ammo = Float32(board.get_i32(AMMO, 0))
```

### `sim_runtime.replay` and `input`: one replay codec with raw input events

`replay_encode` and `replay_decode` take `RecordedInput` from `input` in place of `ReplayTickEvent`, which is gone. A project that wrote one action mask per tick now writes the events of the tick, and replays them through its `InputActionMap`.

Before:

```mojo
from sim_runtime.replay import ReplayTickEvent, replay_encode

events.append(ReplayTickEvent(tick, action_mask, axis_x, axis_y, pointer_x, pointer_y, buttons, 0))
```

After:

```mojo
from input import INPUT_EVENT_POINTER_MOV, RawInputEvent, RecordedInput
from sim_runtime.replay import replay_encode

events.append(RecordedInput(tick, modifiers, RawInputEvent(INPUT_EVENT_POINTER_MOV, 0, pointer_x, pointer_y)))
```

`replay_decode` now also fills its header when it returns `err_overflow`, so a caller can pass empty spans first and allocate room for the counts of a sound file. To record a running game, use `SessionTape` from `sim_runtime`.

A host that calls `sim_step_frame` passes a `SessionTape` after the clock. `SessionTape()` records nothing.

These symbols of `input` are gone: `ReplayStream`, `ReplayMode`, `ReplayRecord`, `ReplayStatus`, `ReplayHeader`, `ReplayCheckpoint`, `REPLAY_MAGIC`, `REPLAY_VERSION`, `REPLAY_MAX_EVENTS`, `REPLAY_MAX_CHECKPOINTS`, `verify_replay_layouts`, `RecordedInput.empty`, `fnv1a_64_init`, `fnv1a_64_bytes` and `fnv1a_64_mix_f32`. Use the types of `sim_runtime.replay`, `FNV64_OFFSET_BASIS` for `fnv1a_64_init()`, a loop over `fnv1a_64_mix_u8` for `fnv1a_64_bytes`, and `replay_fnv64_mix_f32` of `sim_runtime.replay` for `fnv1a_64_mix_f32`.

The `.mlrp` format goes to version 2, and version 1 files are refused with `err_version`. Record them again.

## v0.7 to v0.8

Rebuild every project library together with the host. The host ABI stays on 7. Code from `v0.6` also needs the edits of the [next section](#v06-to-v07).

### sim_runtime: a project that binds its input map owns R

Nothing changes for a project without `sim_bind_input`, except that its library has to be rebuilt with the host. Once a project calls it, R no longer restarts the scene in the Player. To keep a restart, bind an action to R and ask for the running scene.

Before:

```mojo
var trigger = keys.is_key_down(UInt32(ord("F")))  # R restarts the scene by itself.
```

After:

```mojo
var map = make_third_person_input_map()
_ = map.bind_key_action(FIRE, UInt32(ord("F")))
_ = map.bind_key_action(RESTART, UInt32(ord("R")))
_ = sim_bind_input(world, map)  # Once, in the first tick of the session
if keys.action_just_pressed(RESTART): _ = sim_change_scene(world, "main")
```

Resources with the `SessionState` trait go on in such a restart, which the one of the host ends.

### ecs: unused typed methods are gone

Only code that calls one of these has to act. Snapshots and component layouts do not change.

| Removed | Use instead |
| --- | --- |
| `Query.each_slab`, `each_slab_ctx` | `for slab in query.slabs(world)`, or `par_each_slab` |
| `Query.each_tiles`, `each_tiles_ctx` | `for tile in query.tiles(world)` |
| `load_tile_idx`, `unsafe_load_tile_idx` of `ReadPlanar` and `MutPlanar` | `load_tile` and `unsafe_load_tile` with the field name |
| `store_tile_idx`, `unsafe_store_tile_idx` of `MutPlanar` | `store_tile` and `unsafe_store_tile` with the field name |
| `fma_field` of `MutPlanar` and `MutSlab` | `tile.load` and `tile.store` in `query.tiles(world)`, or `fma_all` for every field |
| `copy_field` of `MutPlanar` and `MutSlab` | `tile.load` and `tile.store` in `query.tiles(world)` |
| `full_tiles` of `ReadPlanar`, `MutPlanar`, `ReadSlab` and `MutSlab` | `len(view) // TILE_WIDTH` |
| `opt_planar` of `ReadSlab` and `MutSlab` | `row.opt[T]()` in `iter` or `read_iter` |
| `CompMask256.bit(id)`, `from_128(lo, hi)` | `CompMask256.zero().with_bit(id)`, `CompMask256(lo, hi, 0, 0)` |
| `CompMask256.is_zero()` | `mask.equals(CompMask256.zero())` |
| `ColumnDirtyMasks.mark_tile_written`, `mark_row_written`, `mark_all_tiles`, `clear_editor` | Write `changed_sim_mask` and `changed_editor_mask` |
| `StorageClass.from_u8` | Compare with `StorageClass.to_u8()` |
| `PlanarSchema.abi_schema(id)` | Fill a `PlanarSchemaInfo` from `SCHEMA_HASH`, `SIZE_BYTES`, `ALIGN_BYTES`, `IS_COLD` and `IS_GPU_POD` |
| `World.into_raw` | `World.raw_mut()`, while the `World` keeps its pages |

Before:

```mojo
def integrate[o: MutOrigin](slab: MutSlab[o, Mut[Pos], Read[Vel]]):
    slab.fma_field[Pos, "x", Vel, "vx"](0.016)

query.each_slab[integrate](world)
```

After:

```mojo
for tile in query.tiles(world):
    tile.store[Pos, "x"](tile.load[Pos, "x"]() + tile.load[Vel, "vx"]() * 0.016)
```

## v0.6 to v0.7

Rebuild the host, the core and every project library together (`v0.6.0` stayed on ABI 6 and only needed a rebuild for changed shared project types). Code from `v0.5` also needs the edits of the [next section](#v04-to-v05).

### malphas_abi.h: MalphasSkinDesc has the morph weights of the pack, host ABI 7

`MalphasSkinDesc` grows from 56 to 64 bytes and `MALPHAS_ABI_VERSION` is 7. Hosts and cores that implement or call `skin_describe` have to rebuild together, and so does every project library. Offsets 0 to 55 do not move.

Before:

```c
unsigned char desc[56];
table->skin_describe(table->ctx, slot, desc);
```

After:

```c
MalphasSkinDesc desc;
table->skin_describe(table->ctx, slot, &desc);
const float* weights = (const float*)(uintptr_t)desc.morph_weights_ptr; /* morph_target_count values, or NULL without targets */
```

The pointer is valid until `skin_generation` changes. Scenes, saved games and packs still load. To play the `weights` animations of a glTF file, bake its pack again. A host with ABI 6 skips the clips of such a pack that have them.

### sirius, physics, vfs, tween: exports without a product caller are gone

No engine module, tool or sample called these. Only code that imports the packages on its own has to change.

| Removed | Use instead |
| --- | --- |
| `vfs_fnv1a_64(path)` | `vfs_fnv1a_64_span(path.as_bytes())` |
| `mpak_find`, `MpakReader.slice_span` | `mpak_find_hash`, `MpakReader.slice_span_hash`, with that hash |
| `AssetKind`, `ASSET_KIND_*` | Your own constants. An archive stores the kind of an entry and does not interpret it |
| `MsceneView.payload_span` | `payload_ptr` and `payload_size` of the view |
| `MsceneSchemaEntry.from_name`, `name_equals` | The constructor with the name in four little-endian words, and `name_byte` |
| `MscenePrefabOverride.from_paths` | The constructor, with the `vfs_fnv1a_64_span` of both paths |
| `BodyDesc.from_shape`, `collider_shape_to_raw`, `body_kind_to_u32` | The constructors of `BodyDesc`, such as `BodyDesc.dynamic_sphere` |
| `PhysicsWorld.contacts_span` | `contacts_ptr()` and `stats.contact_count` |
| `PhysicsWorld.pos_x_span`, `pos_y_span`, `pos_z_span`, `i32_col` | `physics_get_position`, or `f32_col` with `off_px`, `off_py` and `off_pz` |
| `PhysicsWorld.body_shape` | `collider()` of the `BodyDesc` that spawned the body |
| `CharacterState.can_stand_up` | A `physics_sweep_capsule`, as below |
| `TweenDesc.total_s` | `delay_s + max(duration_s, 1e-4) * plays()` |
| `LightGuideCell` sampling, EMA and bin methods, `sirius_ema_alpha`, `unpack_rgb9e5`, `SiriusGlobalsLayout.default_config`, `MIN_GUIDE_SAMPLES`, `INVALIDATION_SAMPLE_CAP`, `DEFENSIVE_BSDF_PROB`, `DEFAULT_BASE_CELL_SIZE`, `DEFAULT_CASCADE_COUNT`, `DEFAULT_LRU_EVICT_AGE` | `shaders/sirius_guide.slang` (updates), `shaders/sirius_restir.slang` (sampling), or the standalone CPU model in `tests/test_sirius_standalone.mojo` |

Before:

```mojo
var fits = state.can_stand_up(world, crouched, standing_half_height)
```

After:

```mojo
var start = state.position + Vec3f(0.0, crouched.skin_width, 0.0)
var rise = Vec3f(0.0, 2.0 * (standing_half_height - crouched.half_height), 0.0)
var fits = physics_sweep_capsule(world, start, start + rise, crouched.radius, crouched.half_height, ignore_body, mask).hit == 0
```

This replacement requires finite inputs and `standing_half_height > crouched.half_height` (the removed method returned `False` for non-finite inputs and `True` when the standing height did not exceed the crouched one).

### physics: `dispatch_jobs` asks for one share per job

`physics_step` now passes `crew[].jobs` items at grain 0 instead of 16. Custom hosts implementing `dispatch_jobs` must launch `min(threads, items)` shares with worker IDs `0..N-1` (item 0 on the caller). An older pool that wakes more workers produces the same bits with fewer helpers.

Saved scenes and packs do not change.

## v0.4 to v0.5

Rebuild the host, the core and every project library together. Code from `v0.3` also needs the edits of the [next section](#v03-to-v04).

### packages/ecs and malphas_abi.h: worlds of 65,536 slots and host ABI 6

`DEFAULT_MAX_ENTITIES` is 65,536, up from 4,096. `World.create` without `max_entities` now reserves 2.3 MiB instead of 0.9 MiB, and a world with a hierarchy 7.5 MiB more for its relations. Code that creates many small worlds has to pass their size.

Before:

```mojo
var world = World.create(alloc_fn, free_fn)
```

After:

```mojo
var world = World.create(alloc_fn, free_fn, 4096)
```

The surface buffer of a frame grows from 295,424 to 4,726,784 bytes, so `MALPHAS_ABI_VERSION` is 6. Rebuild the host, the core and every project library together. A swarm now starts at GPU slot 65,536 instead of 4,096.

A host has to answer `read_file` with -2 and the length of the file in `out_size` when the buffer is too small, as the hosts of Malphas do. The scene loader asks for the length first.

Scenes and saved games of earlier releases load as before. An earlier release does not open a scene that uses the new room. It says `is too large` for one above 4 MiB, and `is damaged` for a smaller one with an entity slot from 4,096 on. The file is intact.

### packages/hud: proportional text and glyph quads that span an atlas cell

The signatures of `draw_text_ascii`, `measure_text_ascii` and `draw_button` stay, but three results change. Projects that size a panel by the number of letters have to measure the text. Renderers that read `HUD_SHAPE_GLYPH` quads have to follow the new rect.

- Width: each letter has its own advance instead of 6 font pixels. W takes 8.6 and I takes 3.1.
- Line pitch: 12 font pixels instead of 9. One line is still 7 high.
- Rect of a `HUD_SHAPE_GLYPH` quad: the cell of the letter in the font atlas, a square of `HUD_GLYPH_CELL` (14) font pixels centered on the advance and on the capitals, instead of the 5 by 7 box of its ink. `HudQuad.covers` takes UVs of that cell.

Before:

```mojo
var width = 13.0 * 6.0 * pixel + 2.0 * pad  # RESPAWN START has 13 letters
```

After:

```mojo
var width = measure_text_ascii("RESPAWN START", pixel).x + 2.0 * pad
```

`hud_draw_frame` of `modules/hud_overlay` takes a third argument, the answer of `HudFont.prepare`: whether the frame can sample the font atlas.

Rebuild the host cores and every project library together. A library from before this change is refused with `Incompatible project module`.

## v0.3 to v0.4

Rebuild the host, the core and every project library together. Code from `v0.2` also needs the edits of the [next section](#v02-to-v03).

### malphas_abi.h: host ABI 5

A core refuses a host with another `MALPHAS_ABI_VERSION`, so rebuild the host, the core and every project library together. C hosts and code that reads the tables directly also have to change:

- `MalphasHostRenderTable.skin_slot_count` is gone, and `skin_set_instances` takes its place. It takes the whole list of skinned instances, up to 64, and poses 16 to 79 of `skin_set_palette` and `skin_set_morph_weights` are its entries. Send the list again when `skin_generation` changes. Count slots by calling `skin_describe` until it returns -1.
- `MalphasSkinDesc` has 56 bytes and no copy of clip 0. Read `clips_ptr[0]`.
- `MalphasHostIoTable` has 48 bytes, with `file_table_ptr` at the end. `MalphasGlbInstance` has 80 and `MalphasGlbImport` 136.
- `MALPHAS_WRITE_EXISTS` is now `MALPHAS_FILE_ERR_EXISTS`, with the same value.
- On Android, `read_file` returns -4 for a short read, as on the other hosts.

Before:

```c
for (uint32_t slot = 0; slot < table->skin_slot_count(table->ctx); ++slot) {
    table->skin_describe(table->ctx, slot, &desc);
    use_clip(desc.clip_channels_ptr, desc.clip_duration);
}
```

After:

```c
for (uint32_t slot = 0; table->skin_describe(table->ctx, slot, &desc) == 0; ++slot) {
    const MalphasAnimClipDesc* clips = (const MalphasAnimClipDesc*)(uintptr_t)desc.clips_ptr;
    if (desc.clip_count) use_clip(clips[0].channels_ptr, clips[0].duration);
}
```

Scenes, snapshots and packs do not change.

### gameplay and scene: factories and helpers that no product used are gone

`gameplay` drops `TriggerContacts.stayed`. The components of `scene.scene_components` drop `Joint.slider` and `SceneEnvironment.outdoor_daylight`. A project that calls one of them has to change.

Before:

```mojo
var stayed = contacts.stayed()
var joint = Joint.slider(target, a, b, axis, low, high, speed, force)
var env = SceneEnvironment.outdoor_daylight()
```

After:

```mojo
var stayed = contacts.inside & ~contacts.entered

var joint = Joint.hinge(target, a, b, axis, low, high, speed, force)
joint.kind = JOINT_COMP_SLIDER  # From scene.scene_components

var env = SceneEnvironment.studio_default()
env.sky_mode = SKY_MODE_ATMOSPHERE  # From scene.scene_components
env.sun_azimuth_deg = -24.0
env.sun_elevation_deg = 54.0
env.sun_intensity = 1.15
env.bloom_threshold = 1.25
env.bloom_strength = 0.10
env.fog_density = 0.0012
```

### animation and hud: methods that no product used are gone

`animation` drops `AnimStateMachine.blend_alpha`, `BoneMask.weights_span`, `BoneTransform.to_mat3x4` and `PoseBuffer.bones_span`. `hud` drops `HudDrawList.narrow_clip`. A project that calls one of them has to change.

Before:

```mojo
var alpha = fsm.blend_alpha()
var weight = mask.weights_span()[bone]
var matrix = transform.to_mat3x4()
var local = pose.bones_span()[bone]
var previous = list.narrow_clip(rect)
```

After:

```mojo
var alpha = max(min(fsm.blend_elapsed_s / fsm.blend_duration_s, 1.0), 0.0) if fsm.is_blending() else Float32(1.0)
var weight = mask.get_weight(bone)
var matrix = transform.rot.to_mat3x4(transform.pos, transform.scale)
var local = pose.get_bone(bone)
var previous = list.clip
list.clip = previous.intersect(rect)
```

### vfs: a view of a scene file tells the state of a saved game apart

`MsceneView` has two more fields, `state_ptr` and `state_size`, and `MSCENE_UNKNOWN_FLAGS` no longer has bit 2, which marks a saved game. `payload_ptr`, `payload_size` and `header.payload_offset` of the view describe the ECS snapshot, after the state. A program that opens `.mscene` files and writes them again has to refuse one with state, or the state is lost.

Before:

```mojo
if mscene_load(bytes, size, view) == VFS_OK:
    edit(view)
```

After:

```mojo
if mscene_load(bytes, size, view) == VFS_OK and view.state_size == 0:
    edit(view)
```

Scenes do not change. v0.3.0 refuses a saved game with `needs a newer Malphas (flags 0x0004)`.

### sim_runtime: scene loads report missing meshes and saved records

`sim_load_mscene` takes one more output argument, a `Bool` that tells whether objects of .glb files show as cubes for lack of memory. `sim_enter_scene` now also requires `save_note`, a `LogText` that names the records of a saved game that do not fit.

## v0.2 to v0.3

### ecs: components have a name of 1 to 31 bytes in files

A scene file identifies a component by name. The default is the type name without its module, and `Cold[T]` and `Sparse[T]` use that of `T`. A type with parameters, or with a name over 31 bytes, no longer compiles as a component until it declares one. The prefix `malphas.` is reserved for the types of the engine.

Before:

```mojo
@fieldwise_init
struct Slots[count: Int](Copyable, Movable):
    var used: UInt32
```

After:

```mojo
from ecs import PersistedComponent

@fieldwise_init
struct Slots[count: Int](Copyable, Movable, PersistedComponent):
    comptime COMPONENT_NAME: StaticString = "Slots"
    var used: UInt32
```

`sim_load_mscene` takes one more output argument, a `LogText` with the reason of a failure or with what a save would drop. In the Inspector, a field called `value` of an annotated cold struct keeps `value.` in the names of its own fields.

### sim_runtime: `tick` runs 60 times per second

Workbench Play and the Player call the `tick` of a project in steps of 1/60 s instead of once per rendered frame, and `dt` is always 1/60. A project that splits a long `dt` itself no longer has to. One that counts its calls as frames has to count seconds instead, or ticks at 60 per second.

Before:

```mojo
var steps = Int(ceil(min(dt, 0.25) * 60.0))
for _ in range(steps):
    player.step(inp, dt / Float32(steps))
```

After:

```mojo
player.step(inp, dt)
```

The `state_hash` of `play_state` differs from that of earlier builds. Do not compare the two.

### net: frames are FrameNumber, and None replaces -1

`RollbackSession` counts frames with `FrameNumber`, the `UInt32` that snapshots already used, where it took and returned `Int`. `received_through` and `confirmed_frame` return `Optional[FrameNumber]`, `None` where they returned -1. Callers that keep frames in an `Int` or test for -1 have to change.

Before:

```mojo
var acknowledged = session.received_through(player)  # -1 before the first input
if session.confirmed_frame() >= 0:
    checksum = saved[session.confirmed_frame() & 15]
_ = session.add_input(player, Int(r.read_varuint()), input)
```

After:

```mojo
var acknowledged = session.received_through(player)  # None before the first input
var confirmed = session.confirmed_frame()
if confirmed:
    checksum = saved[Int(confirmed.value() & 15)]
_ = session.add_input(player, r.read_varuint(), input)
```

`encode_snapshot` returns `NetStatus.malformed` for a baseline newer than the frame, and `read_snapshot_header` sets it for a baseline from before frame 0. Both used to wrap around. Valid snapshots keep their bytes.

### ecs and audio: EcsWorld and MalphasAudioWorld are move-only

`EcsWorld` and `MalphasAudioWorld` no longer implement `Copyable`. A copy held the page addresses of the original, so destroying both freed the pages twice. `PlayerWorldState` and `EditorWorldState` own such a world and are move-only too. Functions that take `world: EcsWorld` or `mut world: EcsWorld` need no change.

Before:

```mojo
ecs_world_destroy(world, free_fn)
world = staged.copy()
```

After:

```mojo
ecs_world_destroy(world, free_fn)
world = staged^
```

To duplicate the contents of a world, load the output of `ecs_world_snapshot_save` into a second one with `ecs_world_snapshot_load`.

### physics: `dispatch_jobs` is called with a grain of 0

`physics_step` calls `dispatch_jobs` once or a few times per step for one share per job (`crew[].jobs`; previously hardcoded to 16) with a grain of 0, as `par_each_slab` does: every thread runs one share of the items. They used to ask once per step for the threads they wanted, with a grain of 1. Only a host with a dispatch function of its own has to act. The job pool of Malphas needs no change.

Before:

```mojo
for i in range(0, items, grain):
    start_job(function, context, i, min(i + grain, items), worker=0)
```

After:

```mojo
threads = min(threads, items)
for worker in range(threads):
    start_job(function, context, items * worker // threads, items * (worker + 1) // threads, worker)
```

The call whose non-empty share holds item 0 leads and the others wait for its loops, so a host without threads must make that call first. `worker` identifies each thread in `0..threads-1` without gaps, and a step sends those with the highest numbers back first.

### physics: `PhysicsFixedStepper` is gone

`PhysicsFixedStepper`, `physics_step_fixed`, `physics_stepper_init`, `physics_stepper_destroy`, `physics_stepper_forget` and `physics_stepper_interp_pos` are removed. No host used them. A program that uses `packages/physics` alone keeps its own accumulator. A project needs none, because the host calls it once per tick of 1/60 s.

Before:

```mojo
_ = physics_step_fixed(world, stepper, bank, frame_dt)
```

After:

```mojo
accumulator += min(frame_dt, 0.1)
while accumulator >= DT:
    physics_step(world, bank, DT)
    accumulator -= DT
_ = physics_collect_events(world, bank)
```

`physics_collect_events` returns the events of the last step. To have those of every step, call it inside the loop.

### ecs and scene: resource borrows and acoustic materials without raw handles

`ResMut` loses `is_changed`, and its constructor takes only the pointer. `World.resource_mut` stamps the resource when it lends it, so the method never told anything about earlier writes. Call `is_changed` on the `Res` of `World.resource`. `ecs_set_acoustic_material` of `scene` is gone, because `World.insert` does the same with the allocator of the world.

Before:

```mojo
var changed = world.resource_mut[Score]().value().is_changed(since)
_ = ecs_set_acoustic_material(world, alloc_fn, free_fn, entity, AcousticMaterial.wood())
```

After:

```mojo
var changed = world.resource[Score]().value().is_changed(since)
_ = world.insert(Entity.from_raw(entity), AcousticMaterial.wood())
```

Projects keep compiling with `.raw()`. To move one to the typed calls, see "Write systems" in `docs/GETTING_STARTED.md`.

### sim_runtime: path of any scene of a project

`project_scene_path` replaces `project_first_scene_path`. It takes the name of the scene and returns `None` if the manifest does not list it. An empty name is the first scene. Only a host that opens projects has to change. Project systems call `sim_change_scene`.

Before:

```mojo
var path = project_first_scene_path(spec)
```

After:

```mojo
var path = project_scene_path(spec, StringSpan("").as_bytes()).value().copy()
```

Rebuild project systems, because the layout that they share with the host changed.

### ecs: a resource can own memory and has no size cap

`World.insert_resource` and `App.insert_resource` take the value instead of a copy, so a variable of a type without implicit copies needs `^`. A resource type no longer has to be `Copyable`. `World.take_resource` moves a value out, for a system that changes it and the world.

Before:

```mojo
if not world.resource[Player]():
    _ = world.insert_resource(Player())
var player = world.resource[Player]().value().get().copy()
player.step(world)
_ = world.insert_resource(player)
```

After:

```mojo
var kept = world.take_resource[Player]()
if not kept:
    kept = Player()
var player = kept.take()
player.step(world)
_ = world.insert_resource(player^)
```

A hot reload keeps plain state with the same type name and fields. State that owns memory, such as a `List` or a `String`, starts anew at every hot reload.

`PhysicsWorld` and `MalphasAudioWorld` have trivial destructors. A state that holds one has to free its pages in a `__deinit__` of its own. `RESOURCE_ARENA_BYTES`, `OFF_RESOURCE_ARENA` and `EcsWorld.resource_arena_addr` are gone.

Build project libraries again. The `malphas` commands do it by themselves, and a host refuses an old library with `Incompatible project module`. The `state_hash` of `play_state` differs from that of earlier builds during Play, also without a `Hashable` resource. Do not compare the two.

### vfs and animation: AssetRegistry and XPBD cloth are gone

No engine module or sample used either one. `vfs` drops `AssetRegistry`, `AssetHandle`, `AssetSlot`, `INVALID_ASSET_HANDLE`, `ASSET_FLAG_*` and the `asset_*` functions. `AssetKind` and `ASSET_KIND_*` stay.

Before:

```mojo
var reg = AssetRegistry.empty()
_ = asset_reg_init(reg, alloc_fn, 64)
var h = asset_register(reg, path_hash, ASSET_KIND_TEXTURE, data_ptr, data_size, mtime_ns)
if asset_needs_reload(reg, h, observed_mtime_ns):
    _ = asset_mark_reloaded(reg, h, new_ptr, new_size, observed_mtime_ns)
var evicted: UInt64 = 0
_ = asset_release(reg, h, evicted)
asset_reg_destroy(reg, free_fn)
```

After: keep the handles, the payload addresses and the file times in the project. `vfs` has no replacement.

`animation` drops `step_cloth_xpbd`, `ClothMesh`, `ClothParticle`, `ClothConstraint`, `ClothCollider`, `ClothConfig` and `CLOTH_*`, with no replacement. A project that uses them can copy `packages/animation/cloth.mojo` from `v0.2.1`. That file imports only `std.math` and `math.vec`.

Two internal modules moved to the benchmark harness, `physics.spatial` to `bench/malphas/spatial.mojo` and `animation.rig_pool` to `bench/malphas/rig_pool.mojo`. `runtime/workbench/export_profiles.mojo`, which no command used, is deleted.

### gameplay, tween, ecs and sim_runtime: helpers that no product used are gone

`gameplay` drops `JumpAssist`, and `tween` drops `TweenPool.pause` and `resume`. `ThirdPersonController` of `sim_runtime` no longer looks for bodies tagged with `encode_trigger_entity_tag`, so `GameplayTriggerKind`, `controller_emit_audio` and the fields `active_trigger`, `entered_trigger`, `trigger_enter_count` and `goal_reached` are gone too. A project that uses any of them has to change.

Before:

```mojo
if assist.step(grounded, jump_pressed, dt):  # JumpAssist
    velocity.y = jump_speed

_ = pool.pause(handle)

controller.step(physics, forward, right, input, dt)
if controller.entered_trigger == GameplayTriggerKind.checkpoint:
    save()
```

After:

```mojo
controller.cfg.coyote_duration = 0.1  # ThirdPersonController times both windows
controller.cfg.jump_buffer_duration = 0.12

var reached = pool.value(handle)  # Start a new tween here to go on
_ = pool.cancel(handle)

controller.step(physics, forward, right, input, dt)
triggers.update(contacts, controller.body.position)  # TriggerSystem and TriggerContacts of `gameplay`
if checkpoints.visit(contacts.entered):  # CheckpointTracker
    save()
```

A project with its own character controller can copy `JumpAssist` from `modules/gameplay/triggers.mojo` of `v0.2.1`. `ecs` drops `CompMask256.from_mask128` and `to_mask128`: the package never exported `CompMask128`, so build the mask with `from_lo` and `with_bit`.

### ecs and SDK: a snapshot no longer invents components

`ecs_world_snapshot_load` returns -5 for a column that neither the world nor the schema section of the snapshot describes. `mecs_snapshot_load` returns `MECS_ERR_SCHEMA_MISMATCH` in that case, and the world does not change. It used to register the column as an unnamed component with the hash `0x5000 + id`, or `0x6000 + id` in cold storage, and the next save wrote that hash over the real one.

This only affects buffers from v0.1.0, which have no schema section. Register every component of such a buffer, with the ids it had when it was saved, before loading it.

Before:

```c
MecsWorld* world = mecs_world_create(&world_desc);
mecs_snapshot_load(world, buf, size); /* MECS_OK, with an unnamed component */
```

After:

```c
MecsWorld* world = mecs_world_create(&world_desc);
mecs_register_component(world, &health_desc);
mecs_snapshot_load(world, buf, size); /* MECS_ERR_SCHEMA_MISMATCH without the line above */
```

Snapshots from v0.2.0 on describe their components and load as before.

### sim_runtime: ThirdPersonCameraRig and the Sanctum arena are gone

`gameplay.SpringArmCamera` replaces `ThirdPersonCameraRig`, a second spring-arm camera. Projects from the v0.1 `third-person` template import the old one. The Sanctum arena (`SanctumDemoArena`, `sanctum_demo_*` and `GameplayStepReport`) has no replacement. `examples/sanctum_demo/` shows the same character and camera as a project.

Before:

```mojo
from sim_runtime import ThirdPersonCameraRig

var rig = ThirdPersonCameraRig.default()
rig.add_orbit_input(inp.orbit_yaw, inp.orbit_pitch)
controller.step(physics, rig.forward_xz(), rig.right_xz(), inp, dt)
rig.update(physics, controller.body.position, dt)
rig.sync_to_ecs_camera(world)
```

After:

```mojo
from gameplay import SpringArmCamera

var camera = SpringArmCamera(position)
camera.orbit(inp.orbit_yaw, inp.orbit_pitch)
var s = sin(camera.yaw)
var c = cos(camera.yaw)
controller.step(physics, Vec3f(-s, 0.0, -c), Vec3f(c, 0.0, -s), inp, dt)
camera.update(physics, controller.body.position, dt)
var focus, distance = camera.orbit_view()
scene_set_camera(world, camera.view_yaw, camera.view_pitch, distance, focus.x, focus.y, focus.z)
```

Keep the camera between ticks, as `malphas new --template third-person` does. It looks over the right shoulder. Set `cfg.shoulder_offset` to 0 for the centered view of the old one.

### vfs: AssetServer and PakStreamCache are gone

No product loaded anything through them. The package drops `vfs.asset_server` (`AssetServer`, `TypedAssetHandle`, `AnyAssetHandle`, `ASSET_TAG_ANY`, `AssetEvent`, `AssetEventKind`, `AssetInfo`, `LoadState`, `PendingLoad`) and `vfs.pak_stream` (`PakStreamCache` and the `Stream*` types of that file). A project that uses them has to change.

Before:

```mojo
var server = AssetServer[64]()
var h = server.load(vfs_fnv1a_64_span(path.as_bytes()), AssetKind.texture)
```

After:

```mojo
var slice = MpakSlice.empty()
var rc = mpak_read_slice(reader, path, slice)  # Bytes of an entry in an open MPAK archive
```

A project that needs either type can copy `packages/vfs/asset_server.mojo` or `packages/vfs/pak_stream.mojo` from `v0.2.1`. `AssetKind`, the C ABI and `StreamTable` do not change. The schema hash of the Player changes, so restart a running Player instead of reloading its core.

### Retire unconsumed ECS and Workbench modules

Removed four Mojo modules that had zero consumers outside unit tests:

- `runtime/workbench/splines.mojo`
- `runtime/workbench/viewport_split.mojo`
- `packages/ecs/signals.mojo`
- `packages/ecs/reflect_ui.mojo`

Their corresponding test files (`tests/test_workbench_splines_viewports.mojo`,
`tests/test_ecs_signals.mojo`, and `tests/test_ecs_reflect_ui.mojo`) were also
removed. Replace typed signal queues with ECS event channels (`EventWriter` /
`EventReader`), and retrieve any historical code from Git history if needed.

### Retire unconsumed render graph, Sirius copies, mixer buses, curve sync, and utility AI

Removed ten unconsumed Mojo modules (reducing standalone packages from 17 to 16):

- `packages/render_graph/` (`graph.mojo`, `__init__.mojo`) and `modules/renderer/graph.mojo`: the native renderer compiles its frame graph in `pal/vk_graph.c`.
- `packages/sirius/{sirius,restir,sampling_bank,sdf_clipmap}.mojo`: `packages/sirius/light_guide.mojo` remains active and is re-exported directly from `packages/sirius/__init__.mojo`.
- `modules/audio/mixer_buses.mojo`: audio mixing lives on `modules/audio/audio.mojo` over `phx_audio`.
- `modules/anim_runtime/curve_sync.mojo`: unused transform curve helper.
- `packages/behavior/utility.mojo`: unused utility selector; behavior trees and blackboards remain in `packages/behavior/`.

Tests `tests/test_render_graph.mojo`, `tests/test_render_graph_standalone.mojo`, and
`tests/test_audio_mixer_buses.mojo` were removed alongside the modules.

### Project systems boundary takes owned `World`

Project `systems.tick` entrypoints now receive `mut world: World` (`from ecs import World`) instead of raw `EcsWorld`.

- `malphas_system_tick` receives the address of the `World` that the host keeps, so its identity, epoch and job pool last from tick to tick. `project_layout_hash()` covers the size and the fields of `World` and of the joints, hulls and meshes of the level. Build the systems again with the host.
- The host rotates the events after each tick. Remove `world.swap_events()` from project systems: with two rotations, an event is gone before the next tick can read it.
- `par_each_slab` and `Schedule.run` now use the threads of the host. They ran on one thread in project systems, so check kernels that write shared state.
- `World.observe` keeps one entry when the same callback observes the same component and trigger again. Call it in every tick, because a reload drops the observers and hooks of the previous build. `docs/HOT_RELOAD.md` has the rules.
- The functions of `scene`, `renderer`, `anim_runtime` and `sim_runtime` that took an `EcsWorld` now take the `World`. Pass `world`, not `world.raw()` or `world.raw_mut()`.
- External project templates (`blank`, `third-person`), `examples/project`, `examples/sanctum_demo`, and `samples/playable_slice` have been updated to `tick(mut world: World, keys: InputActionMap, dt: Float32)`.

## v0.1 to v0.2

Everything from `v0.1.0` that needs a change in a project, a tool or a C client. The [changelog](../CHANGELOG.md) has the rest.

### ECS

`ecs_world_init` lost its third parameter, `sim_running`. A positional `max_entities` moves up one place.

```mojo
_ = ecs_world_init(world, alloc, 0, 4096, free)  # v0.1
_ = ecs_world_init(world, alloc, 4096, free)     # v0.2
```

`entity_generation` returns `UInt32`, where it returned `UInt16`. Do not store generations in 16 bits.

`packages/ecs` no longer exports engine and demo state:

| v0.1 export of `ecs` | v0.2 |
| --- | --- |
| `ScalarKeyframe`, `TransformKeyframe`, `eval_scalar_curve`, `eval_transform_curve`, `curve_wrap_time`, `CURVE_*`, `WRAP_*` | `animation`. The interpolation and wrap parameters take `CurveInterp` and `CurveWrap`. |
| `SpatialGrid`, `Aabb32`, `spatial_*` | the internal module `physics.spatial`, which v0.3 moves to `bench/malphas/spatial.mojo` |
| `ecs_apply_transform_curve` | `modules/anim_runtime/curve_sync.mojo` |
| `SceneRoleBindings`, `AuthoredMeshRef`, `ecs_bind_role`, `ecs_resolve_role` and the other scene references | `modules/scene/scene_refs.mojo` |
| `replay_encode`, `replay_decode`, `replay_fnv64_*`, `ecs_world_state_hash_fnv64` | `modules/sim_runtime/replay.mojo` |
| `ecs_spawn_from_prefab` | `scene_spawn_from_prefab` in `modules/scene/scene_prefabs.mojo` |

`World`, `Query` and `Commands` are new and own their storage. New code should use them instead of `ecs_*` functions on an `EcsWorld`.

A v0.2 world snapshot that holds runtime components has a schema section, and v0.1 rejects it. `ECS_WORLD_SCHEMA_HASH` changed, so a live world does not pass from a v0.1 core to a v0.2 core. Save it as a snapshot or a scene.

#### Output spans are mutable

`World.spawn_empty_batch`, `spawn_batch_into`, `relation_targets`, `relation_sources`, `instantiate_prefab` and `save_snapshot` take `Span[mut=True, ...]` for the buffer that they fill. They accepted a read-only span and wrote through it. A call that passes a `List`, or a `Span` over one, compiles unchanged. A function of yours that forwards a `Span[T, _]` has to ask for a mutable one.

Before:

```mojo
def save(world: World, buffer: Span[UInt8, _]) -> Int:
    return world.save_snapshot(buffer)
```

After:

```mojo
def save(world: World, buffer: Span[mut=True, UInt8, _]) -> Int:
    return world.save_snapshot(buffer)
```

#### Slab callbacks refuse structural changes

`Query.each_slab`, `each_slab_ctx` and `par_each_slab` count as query loops, as `slabs`, `tiles` and `iter` do. While a callback runs, `despawn`, `remove`, `flush_commands`, `load_snapshot` and `insert` of a new component refuse instead of moving the rows under it. Record those changes with `world.commands()` and flush after the call.

#### Planar layouts

`EcsWorld.comp_planar_layouts_addr()` is gone. `comp_planar_layouts()` returns the same table as a typed pointer.

`PlanarSchema.emit_field_descs` accepts `Pointer[FieldDesc, origin]` for any `origin: MutOrigin`, where it took `Pointer[FieldDesc, MutUntrackedOrigin]`. Calls that pass `MutUntrackedOrigin` pointers compile unchanged. Callers with a stack or array buffer can drop the cast.

Before:

```mojo
var n = PlanarSchema[MyComp].emit_field_descs(
    descs.unsafe_ptr().origin_cast[mut=True, origin=MutUntrackedOrigin](),
    MAX_FIELDS,
    comp_id,
)
```

After:

```mojo
var n = PlanarSchema[MyComp].emit_field_descs(
    descs.unsafe_ptr(),
    MAX_FIELDS,
    comp_id,
)
```

### Physics

`physics_world_init` and `physics_world_init_in_buffer` have no `cell_size`. Remove the argument.

`PhysicsEvent.pad0` is now `began`, 1 in the first step of a contact. `PhysicsStats` has two more fields at the end. Code that builds either by position needs the new arguments.

`physics_snapshot_save` and `physics_snapshot_load` are new. A snapshot is a memory image of the world, its contacts and its joints, and it has no version field. It loads into a world of the same capacity from the same build. Use it for rollback, never as a save file, because any change to `PhysicsWorld` or the joint structs changes its bytes.

### Render graph, Sirius, input and VFS

`rg_add_resource`, `rg_add_pass`, `rg_pass_use` and `rg_usage_to_vk` take `RgResourceKind`, `RgPassKind` and `RgUsage` instead of `UInt32`. Calls that pass the `RG_*` constants compile unchanged. A bare number does not.

`sirius_ema_alpha` takes `added_samples` before `warmup_samples`. Pass the later arguments by name.

`sdf_clipmap_sample_cascade`, `sdf_clipmap_sphere_trace`, `anim_compute_skin_palette` and `fnv1a_64_bytes` take a `Span` where they took a pointer.

`InputActionMap.bind_pointer_axis` takes an `InputDevice` instead of a `UInt8`.

### Workbench hot reload

`WORKBENCH_SCHEMA_HASH` went from `0x6D616C706861731E` to `0x6D616C7068617326`. A core built from v0.2 refuses the state of a running v0.1 Workbench. Save the scene and restart instead of reloading.

### Release archive

The Linux engine archive is `malphas-<version>-linux-x86_64.tar.gz`, the name that `pixi run dist` writes. v0.1 published it as `malphas-engine-<version>-linux-x86_64.tar.gz`, so a script that downloads it needs the new name.

### New packages and C functions

`nav`, `hud`, `tween`, `foley`, `behavior`, `net` and `procgen` are new in `packages/` and depend only on `math`. Nothing has to change for them in code written for v0.1. A list of packages in your build needs an entry for each one that you import.

The C headers add 31 functions to `malphas_ecs.h` and 30 to `malphas_physics.h`. Existing structs, prototypes and constants are the same, and `MECS_ABI_VERSION` and `MPHYS_ABI_VERSION` stay at 1. Three results changed:

- `mecs_despawn` and `mphys_despawn_body` return `-2` for a stale handle.
- `mecs_spawn` returns `MECS_INVALID_ENTITY` on failure. Do not compare with 0.
- Physics queries with invalid arguments return `-1`. Test for `> 0`, since a negative code is not a hit.

### Code written against main before the release

The seven new packages changed until the release. Code that used them from `main` needs the edits below.

#### audio_spatial is now foley

`packages/audio_spatial` is gone, with `SpatialMixer`, `VoiceHandle`, `Listener3D`, `SpatialEmitter`, the rolloff models, the Doppler shift, `soft_clip` and the exported filters. `packages/foley` keeps the synthesizer. In the engine, `audio_play_foley` places each one-shot in the spatial mix. A program with its own mixer reads one mono signal per voice from `FoleyBank.render_tile`.

Before:

```mojo
from audio_spatial import FoleyKind, SpatialEmitter, SpatialMixer

_ = mixer.play(FoleyKind.footstep, SpatialEmitter(foot, occlusion=0.5), 0.6, step_index)
_ = mixer.render(stereo)
```

After:

```mojo
from audio import audio_play_foley
from foley import FoleyKind

_ = audio_play_foley(world, FoleyKind.footstep, foot, intensity=0.6, seed=step_index, occlusion=0.5)
```

`audio_world_init` and `audio_render_block` return -1 for a block that is not a multiple of 32 frames, the control step of the synthesizer. `audio` no longer exports `audio_spawn_voice_3d`.

#### behavior: hooks learn that an action was cancelled

`BtHooks` requires a third method. `BehaviorTree.halt`, and a parallel that decides while some children run, call it once for each action that had returned `running`.

Before:

```mojo
tree.halt(runtime)
```

After:

```mojo
struct Hooks(BtHooks):
    # condition and action as before
    def halted(mut self, agent: Int, hook: UInt32):
        self.paths[agent].stop()

tree.halt(runtime, hooks, agent)
```

#### net: errors that were silent

`encode_snapshot` returns a `NetStatus`, `malformed` when the ids of a span repeat or break the ascending order. `select_relevant` returns `Optional[Int]`, `None` when `dst` has no room.

Before:

```mojo
encode_snapshot(w, frame, baseline_frame, baseline, current)
var count = select_relevant(area, states, relevant)
```

After:

```mojo
if encode_snapshot(w, frame, baseline_frame, baseline, current) != NetStatus.ok:
    return
var count = select_relevant(area, states, relevant).or_else(0)
```

`NetEntityState.id` is `net_id`. Assign it yourself and never give it to a second entity, so an ECS slot does not serve. An input that arrives between `begin_frame` and `end_frame` and contradicts the prediction now rolls back. Before, the frame counted as confirmed.

#### Renamed parameters

| Before | After |
| --- | --- |
| `NavGrid.cols`, `NavGrid(cols=)` | `columns` |
| `NavCrowd(max_agents=)`, `nav_crowd_storage(max_agents=)` | `capacity` |
| `nav_crowd_step(dt=)`, `ease_bar_fill(dt=)` | `dt_s` |
| `TweenPool[CAPACITY=]`, `Timeline.append[N=]`, `Timeline.join[N=]` | `capacity` |
| `UtilitySelector.score[n=]`, `UtilitySelector.select[n=]` | `capacity` |

#### Results that change

- `NavCrowd` agents that overlap part at their top speed, also through `mnav_crowd_step`. They used to jump apart in one step. `follow` ignores the points past the path storage of the agent.
- `Spline3D.tangent` and `tangent_at` give -Z, forward, where the curve stands still.
- `fbm` and `ridged_fbm` divide by the sum of the absolute amplitudes, which only a negative `gain` can tell.
- `HudText` stores `?` for each character outside ASCII.
