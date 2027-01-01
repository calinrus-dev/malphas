## sirius, physics, vfs, tween: exports without a product caller are gone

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
