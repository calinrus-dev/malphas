## packages: exports without a product are gone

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
