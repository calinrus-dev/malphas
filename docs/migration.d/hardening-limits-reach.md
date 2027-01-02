## physics, gameplay: array shapes of `VectorizedWorld` and the result of `NavAgents.send`

`VectorizedWorld` loses `obs_shape`, `act_shape`, `obs_strides` and `act_strides`. The arrays are still C-contiguous `Float32`, so the sizes give both. `NavAgents.send` returns a `NavPathStatus`, and the compiler warns about a call that ignores it.

Before:

```mojo
var shape = batch.obs_shape()
var strides = batch.obs_strides()
agents.send(key, goal, grid, scratch)
```

After:

```mojo
var shape = (batch.num_envs(), batch.obs_dim())
var strides = (batch.obs_dim() * 4, 4)
var status = agents.send(key, goal, grid, scratch)
```

A `.mlrp` recording of an earlier version has no hash of its first tick, so a replay with `check` refuses it. Record it again, or replay it with `"check":false`.
