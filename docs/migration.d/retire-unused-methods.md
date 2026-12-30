## gameplay and scene: factories and helpers that no product used are gone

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

## animation and hud: methods that no product used are gone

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
