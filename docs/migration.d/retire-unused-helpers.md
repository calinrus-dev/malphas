## gameplay, tween, ecs and sim_runtime: helpers that no product used are gone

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
