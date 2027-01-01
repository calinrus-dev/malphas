## `ecs` and `math`: `App`, `State`, `Schedule` and eight matrix methods are gone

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
