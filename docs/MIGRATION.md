# Migration Guide

One section per release, the newest first. A pull request that breaks the API adds its note to `docs/migration.d/`, and the release commit moves the notes here ([API policy](API_POLICY.md#add-a-migration-note)).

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
