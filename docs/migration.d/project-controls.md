## sim_runtime: a project that binds its input map owns R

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
