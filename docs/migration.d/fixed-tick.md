## sim_runtime: `tick` runs 60 times per second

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
