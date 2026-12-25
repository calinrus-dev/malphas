# Batched worlds from Python

`sim_batch.mojo` steps up to 4096 independent physics worlds and builds as a shared library.
`sim_batch.py` wraps its observations, actions and reset mask without a copy. Both use only
`packages/physics`, `packages/ecs` and `packages/math`: no Vulkan, no PAL and no Workbench.

In each environment a ball takes a force and can push a box. `VectorizedWorld` holds the scenes, and
one ECS row per environment counts the steps of its episode. An environment takes about 1.1 MiB.

## Run it

```sh
pixi run test-sim-batch
```

The task runs `main.mojo` at `-O0` and `-O3`, builds `build/sim_batch/libsim_batch.so` and checks from
Python that every array starts at the address that the library uses:

```text
obs_data_ptr 0x7d62324ce040 == asarray.ctypes.data 0x7d62324ce040, from_dlpack.ctypes.data 0x7d62324ce040
```

Without NumPy the same check runs through `ctypes`. The library links the Mojo runtime
(`libKGENCompilerRTShared.so`), so load it where the Mojo toolchain is installed.

## Use the arrays

```python
import numpy as np
from sim_batch import SimBatch

sim = SimBatch("build/sim_batch/libsim_batch.so", 256)
arrays = sim.arrays()
obs, act, mask = (np.asarray(arrays[name]) for name in ("obs", "act", "reset_mask"))
act[:, 0] = 8.0       # Force along X, in newtons
sim.step(1 / 60)      # Writes obs in place and sets mask where an episode ran out
mask[3] = 1           # The host can end an episode too
sim.reset()           # Restarts the marked environments and clears the mask
```

| Array | Type and shape | Row |
| --- | --- | --- |
| `obs` | `f32 [N, 28]` | Ball, then box: position, quaternion, velocity, spin and contact impulse |
| `act` | `f32 [N, 6]` | Force and torque on the ball |
| `reset_mask` | `u8 [N]` | Not zero to restart |

The arrays are C-contiguous, start on 64 bytes and keep their address for the life of the batch, which
lasts until the last NumPy or DLPack array goes. `__dlpack__` exports `dltensor_versioned` capsules, so
it needs a consumer of DLPack 1.0 or later, such as NumPy 2.1. Older ones get a `BufferError`; use
`__array_interface__` there. A call to `step` or `reset` overwrites `obs`: copy the rows that you keep.
