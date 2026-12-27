## sim_runtime: ThirdPersonCameraRig and the Sanctum arena are gone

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
