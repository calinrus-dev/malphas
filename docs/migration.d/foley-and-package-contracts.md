## foley, behavior, net, nav, tween, hud and procgen: contracts settled for v0.2

These packages are new in v0.2. Code written against `main` before this change needs the edits below.

### audio_spatial is now foley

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

### behavior: hooks learn that an action was cancelled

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

### net: errors that were silent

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

### Renamed parameters

| Before | After |
| --- | --- |
| `NavGrid.cols`, `NavGrid(cols=)` | `columns` |
| `NavCrowd(max_agents=)`, `nav_crowd_storage(max_agents=)` | `capacity` |
| `nav_crowd_step(dt=)`, `ease_bar_fill(dt=)` | `dt_s` |
| `TweenPool[CAPACITY=]`, `Timeline.append[N=]`, `Timeline.join[N=]` | `capacity` |
| `UtilitySelector.score[n=]`, `UtilitySelector.select[n=]` | `capacity` |

### Results that change

- `NavCrowd` agents that overlap part at their top speed, also through `mnav_crowd_step`. They used to jump apart in one step. `follow` ignores the points past the path storage of the agent.
- `Spline3D.tangent` and `tangent_at` give -Z, forward, where the curve stands still.
- `fbm` and `ridged_fbm` divide by the sum of the absolute amplitudes, which only a negative `gain` can tell.
- `HudText` stores `?` for each character outside ASCII.
