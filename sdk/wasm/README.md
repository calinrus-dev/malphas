# Malphas ECS and Physics for WebAssembly

`scripts/build_wasm.py` compiles the ECS and physics C interfaces of the [SDK](../README.md) into
one `wasm32` module, `build/wasm/malphas_core.wasm`. The module imports nothing, exports its linear
memory and all 88 `mecs_*` and `mphys_*` functions, and needs an engine with WebAssembly SIMD.

This is a feasibility target. The renderer, the Player and the Workbench do not run on it.

## Build and run

Install the Pixi environment and put `node` in `PATH` for the tests.

```sh
pixi run --frozen python3 scripts/build_wasm.py --test
python3 -m http.server 8000
```

`--test` runs `smoke.mjs`, then compiles the C tests and the C11 example of the SDK to WebAssembly
without changing them and runs those. With the server up, open `http://localhost:8000/sdk/wasm/` to
watch 200 spheres whose positions go from physics to the ECS and from its columns to a canvas.

## Call it from JavaScript

```js
import { COMP_TRANSFORM, COMP_VELOCITY, loadMalphas } from "./malphas.mjs";

const response = await fetch("malphas_core.wasm");
const malphas = await loadMalphas(await response.arrayBuffer());
const { c } = malphas;
const world = c.mecs_world_create(1024, 0n, 0n);
c.mecs_spawn_batch(world, COMP_TRANSFORM | COMP_VELOCITY, 1000, 0);
for (const { count, localX, velX } of malphas.slabs(world, COMP_VELOCITY)) {
  for (let i = 0; i < count; i++) localX[i] += velX[i] / 60;
}
c.mecs_world_destroy(world);
```

`c` holds the raw exports. A `uint64_t` is a `BigInt` and a pointer is a number. The two callbacks of
`mecs_world_create` and the result of `mecs_slab_column` are `BigInt` addresses. JavaScript reads
64-bit results as signed, so pass handles through `BigInt.asUintN(64, handle)` before comparing them.

Structs keep the sizes and offsets in `sdk/include/`, so each pointer field takes 8 bytes. The
headers assert 64-bit pointers and do not compile for `wasm32` as they are; the build writes adapted
copies to `build/wasm/include/` for its C tests.

An allocation can grow the memory, which detaches every existing typed array. Take the views again
after a call that creates a world, spawns or adds components.

## How Mojo code gets to WebAssembly

Mojo 1.3.0 (421b1046) has no WebAssembly backend. `mojo build --print-supported-targets` lists
AArch64, RISC-V and x86 only, there is no `--target` option, and the triple is rejected.

```console
$ mojo build --emit object --target-triple wasm32-unknown-unknown ...
mojo: error: could not construct host target info: No available targets are compatible with triple "wasm32-unknown-unknown"
```

Adding `--mcpu generic` makes the same command exit with 0, but the output is an AArch64 ELF object.
`--print-effective-target` shows that the triple became `aarch64-unknown-unknown`.

The build asks Mojo for LLVM IR for `riscv32-unknown-none-elf` instead. That target has the pointer
size and the integer alignment of `wasm32`, so the sizes and offsets that Mojo computed remain valid. The
script then sets the `wasm32` triple and data layout, and Clang and `wasm-ld` do the rest. It stops if
Mojo changes that data layout or emits a RISC-V intrinsic. `tests/test_wasm_target.py` fails once Mojo
accepts the triple, which is the time to remove this step.

## Limits

- `Int` has 32 bits here, and the capacity arithmetic in the packages uses it. `malphas_wasm_rt.c`
  rejects worlds above 2^24 entities or 2^18 bodies, whose sizes would wrap.
- WebAssembly has no fused multiply-add, so `float` ones become a multiply and an add. Results are
  close to those of the native library but not equal bit for bit, and piles of bodies diverge over time.
- The module is single-threaded.
- A pile of 400 bodies took 1.7 s for 600 steps in Node 18, including startup, and 0.3 s in the native
  x86-64-v3 library on the same machine.
