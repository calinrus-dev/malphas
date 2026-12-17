# Associate GPU timestamps with the submitted frame

## Observed behavior

After a successful 21 µs sample, an unavailable query left telemetry_valid set and the previous total visible. Replacing the shared plan before readback moved an 11 µs interval from Hi-Z culling to swarm simulation in a controlled test.

## Acceptance criteria

1. At 1 ns per tick return [1000,11000,2000,13000] for SceneScatter and HiZCullP1. Expect a 21 µs sum and a 12 µs span. Return VK_NOT_READY next and require telemetry_valid = 0 with no fresh timing sample.
2. Submit HiZCullP1 as the second pass in slot 0 and GpuSwarmStep in slot 1. Read slot 0 after building slot 1 and require 11 µs of culling and 0 µs of swarm work. Read slot 1 and require the reverse.

## Source references

- [`pal/vk_internal.h`](../../pal/vk_internal.h)
- [`pal/vk_renderer.c`](../../pal/vk_renderer.c)
- [`pal/vk_graph.c`](../../pal/vk_graph.c)
- [`pal/malphas_abi.h`](../../pal/malphas_abi.h)
