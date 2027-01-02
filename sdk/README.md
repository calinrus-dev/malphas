# Malphas ECS, Physics and Navigation SDK for Linux

Use the entity component system (ECS) to work directly with position and velocity
arrays, the physics library to simulate bodies and query collisions, and the
navigation library to find paths and steer crowds, alone or in one application. Each library exposes a C11 ABI. Applications using the binary
archive run without Mojo, Vulkan, the editor or an engine checkout.

**Target** · Linux with glibc and an x86-64-v3 CPU. This is an alpha SDK.
Keep the headers and libraries from the same archive together. Check the ABI
at startup and rebuild bindings when upgrading.

## Run the packaged examples

Start in a directory containing one SDK archive and its matching
`.tar.gz.sha256` file. The examples below use a writable directory.
The first check verifies the download. The second checks every packaged file.

```sh
sha256sum --check malphas-sdk-*-linux-x86_64-v3.tar.gz.sha256 &&
tar -xzf malphas-sdk-*-linux-x86_64-v3.tar.gz &&
cd malphas-sdk-*-linux-x86_64-v3 &&
sha256sum --check SHA256SUMS
```

Continue from the extracted directory containing `include/`, `lib/` and
`examples/`. Pick any of the following clients. Each exercises ECS and physics.

### Python 3

```sh
python3 -E examples/example_numpy_zerocopy.py "$PWD/lib"
```

Expect `PASS SDK PYTHON` with either `numpy-…` or `ctypes-stdlib`. The client
updates 2,048 entities through borrowed arrays, checks the first X coordinate
through the C interface and drops a sphere from Y = 10 for 30 steps. Its final
Y should be about 8.74. NumPy is optional. Keep assertions enabled because
some API calls are inside assertions.

### C11

Use a C11 compiler and `pkg-config`. For this shell substitution, use a path
without spaces. The compiler reads the headers and link flags from the
packaged `.pc` files. The loader needs the library directory when the
executable runs.

```sh
export PKG_CONFIG_PATH="$PWD/lib/pkgconfig"
cc -std=c11 -O2 examples/test_sdk_c11.c \
  $(pkg-config --cflags --libs malphas-ecs malphas-physics) -o test_c
LD_LIBRARY_PATH="$PWD/lib" ./test_c
```

Expect `PASS SDK C11`. This client checks ABI sizes, iterates 1,000 entities,
restores a snapshot, exercises the physics queries and tests caller-owned
storage at 64 different offsets.

### Rust

```sh
rustc -O examples/example_rust.rs -L native=lib \
  -l dylib=malphas_ecs -l dylib=malphas_physics -o test_rust
LD_LIBRARY_PATH="$PWD/lib" ./test_rust
```

Expect `PASS SDK RUST`. The example borrows mutable slices for 2,000 entities
and checks a ray hit at distance 4.00. When extending it, use `#[repr(C)]`
for structures and end each borrow before calling code that can move or
destroy the underlying storage.

## Connect a physics body to an entity

| Interface | Header in the archive | pkg-config module | Shared library |
| --- | --- | --- | --- |
| ECS | `include/malphas/malphas_ecs.h` | `malphas-ecs` | `libmalphas_ecs.so` |
| Physics | `include/malphas/malphas_physics.h` | `malphas-physics` | `libmalphas_physics.so` |
| Navigation | `include/malphas/malphas_nav.h` | `malphas-nav` | `libmalphas_nav.so` |

Link only the modules you use. Each world owns its own state.
`user_entity_id` stores an application tag. Your application keeps the
entity and body handles together and decides when to copy a position.

Save this as `fall.c` in the extracted directory. It advances one body for
half a second, copies its position into the ECS and reads it back.

```c
#include "malphas_ecs.h"
#include "malphas_physics.h"
#include <stdio.h>

int main(void) {
    if (mecs_abi_version() != MECS_ABI_VERSION ||
        mphys_abi_version() != MPHYS_ABI_VERSION) return 1;

    MecsWorld *ecs = mecs_world_create(64, NULL, NULL);
    MphysWorld *physics = mphys_world_create(64, NULL, 0);
    int status = 1;
    if (!ecs || !physics) goto done;

    MphysBodyDesc ball = {
        .motion_type = MPHYS_BODY_DYNAMIC,
        .shape_kind = MPHYS_SHAPE_SPHERE,
        .pos = {0, 10, 0},
        .half_extents = {0.5f, 0.5f, 0.5f},
        .mass = 1
    };
    uint64_t id = mecs_spawn(ecs, MECS_COMP_TRANSFORM, ball.pos, NULL);
    if (id == MECS_INVALID_ENTITY) goto done;
    ball.user_entity_id = id;
    uint64_t body = mphys_spawn_body(physics, &ball);
    if (body == MPHYS_INVALID_BODY) goto done;

    for (int i = 0; i < 30; ++i) {
        if (mphys_step(physics, 1.0f / 60.0f) != 0) goto done;
    }
    float p[3];
    if (mphys_get_pos(physics, body, p) != 0 ||
        mecs_set_pos(ecs, id, p) != 0 ||
        mecs_get_pos(ecs, id, p) != 0) goto done;
    printf("Entity height %.2f\n", p[1]);
    status = 0;
done:
    if (physics) mphys_world_destroy(physics);
    if (ecs) mecs_world_destroy(ecs);
    return status;
}
```

This command uses explicit paths and also works in directories with spaces.

```sh
cc -std=c11 -O2 -I"$PWD/include/malphas" fall.c -L"$PWD/lib" \
  -lmalphas_ecs -lmalphas_physics -lm -o fall
LD_LIBRARY_PATH="$PWD/lib" ./fall
```

Expected output is `Entity height 8.74`. The example copies one position.
For bulk updates, use the column views below.

## Work with ECS columns and snapshots

A slab groups entities that share a component layout. Each field occupies a
separate array. In one view, `entity_ids[i]`, `local_x[i]` and `vel_x[i]`
refer to the same entity if the velocity column is present.

1. Pass two null callbacks to `mecs_world_create` for the built-in allocator,
   or supply a matching allocation and free pair that honors the requested
   alignment. One callback alone returns `NULL`. The memory need not be zeroed,
   sizes are multiples of the alignment and `free` receives the allocated size.
   Keep the callbacks alive through `mecs_world_destroy`.
2. Both spawn calls include a transform. Passing a velocity to `mecs_spawn`
   adds velocity storage. With `mecs_spawn_batch`, request
   `MECS_COMP_TRANSFORM | MECS_COMP_VELOCITY` explicitly. The return value
   is the number actually spawned. Only that prefix of `out_ids` is valid.
3. Call `mecs_iter_slabs(world, mask, NULL, 0)` to count matching nonempty
   slabs. Allocate that many `MecsSlabView` records and call again with
   the array and its capacity. Keep the world structurally unchanged
   between calls. The return value always counts **all matches**, so a
   truncated call fills only `min(total, capacity)` records.
4. Iterate each view up to its own `count`. Require the columns you need
   in the mask or check for null pointers. Update the data columns in place.
   Treat entity IDs as read-only. Release your view array and reacquire all
   borrowed pointers after spawning, despawning or loading a snapshot.

The world owns the columns. Never free them. Finish using any NumPy arrays,
Rust slices or C pointers before a structural edit or world destruction.
A NumPy view shares storage. Expressions such as `np.arange` can still
allocate temporary arrays.

For an ECS checkpoint, size a buffer with `mecs_snapshot_bytes`, then pass it
to `mecs_snapshot_save`. Zero indicates failure, including insufficient
space. Pass the exact saved length to `mecs_snapshot_load`. On success the
world gets replacement storage and recovers the saved handles. A failed load
leaves the current world in place. Register the same components before loading
into another world. Save physics state separately if your application needs it.

## Add your own components, relations and commands

`mecs_register_component` adds a type at run time. `MECS_STORAGE_TABLE` keeps
one array of structs per slab, `MECS_STORAGE_PLANAR` one array per declared
field, `MECS_STORAGE_SPARSE` a single dense array outside the slabs, and
`MECS_STORAGE_TAG` no data.

```c
typedef struct Health { float hp; float armor; } Health;

MecsComponentDesc desc = { "health", NULL, 0, sizeof(Health), 4, MECS_STORAGE_TABLE };
int32_t health = mecs_register_component(world, &desc);
Health full = { 100, 10 };
mecs_set_component(world, entity, (uint32_t)health, &full);

MecsQuery query = { 0 };
query.all[health / 64] = 1ULL << (health % 64);
MecsSlabView views[64];
int32_t slabs = mecs_query_slabs(world, &query, views, 64);
for (int32_t s = 0; s < slabs && s < 64; s++) {
    Health *column = mecs_slab_column(world, &views[s], (uint32_t)health, 0);
    for (uint32_t i = 0; i < views[s].count; i++) column[i].hp -= 1;
    mecs_slab_mark_changed(world, &views[s], (uint32_t)health);
}
```

Calls that write a component stamp the current epoch. Record `mecs_epoch`, call
`mecs_advance_epoch`, and a later query with `changed_since` set to the recorded
value returns only slabs written afterwards. Direct writes through a column are
invisible to that filter until `mecs_slab_mark_changed`.

Structural edits move rows, so do not make them while iterating a view. Queue
them with `mecs_cmd_push` and apply them with `mecs_cmd_flush`. Call
`mecs_cmd_reserve` once first; each thread then uses its own `worker` number.

`mecs_set_parent` builds a hierarchy, and `mecs_update_world_positions` writes
each `MECS_ID_WORLD` column as the sum of local positions up the chain. Only
positions are composed. `mecs_register_relation` adds other links between
entities.

## Manage physics memory and queries

**World storage.** Pass `NULL, 0` for a single internal allocation. To
supply storage, call `mphys_world_required_bytes(capacity)` on the loaded
library, allocate that many writable bytes and pass the same capacity and
byte count to `mphys_world_create`. The size includes the handle and alignment
padding. Any starting alignment works. A short buffer returns `NULL`.
Keep the allocation exclusive and at a stable address until
`mphys_world_destroy`, then free the original buffer yourself.

**Body setup.** Zero-initialize `MphysBodyDesc`, choose a motion type and
shape, and set a positive mass for dynamic bodies. Use these conventions
for `half_extents`.

| Shape | Values |
| --- | --- |
| Sphere | Radius on all three axes |
| Box | Half the width, height and depth |
| Vertical capsule | Radius, half the center segment length, radius |
| Plane | Normal, such as `(0, 1, 0)` for a horizontal floor through `pos`; any nonzero length |

**Stepping.** `mphys_advance` takes the frame time, runs fixed steps (1/60 s,
at most 4 per call, both configurable) and drops the excess. Draw bodies with
`mphys_get_interpolated_pose`. `mphys_step` runs a single step of your own
size, which the solver clamps to the interval from 0.0001 to 0.05 seconds.
Setters that can set a body moving, impulses and `mphys_wake_body` wake sleeping bodies.

**Column access.** `mphys_soa_view` borrows six position and velocity arrays.
`mphys_body_columns` adds rotation, angular velocity, user tags, generations
and flags. `body_count` counts live bodies. `high_water` bounds allocated
slots, which can have holes after removal, so test `MPHYS_FLAG_ALIVE`.
Refresh the view after spawning or removing bodies and discard it before
destroying the world.

| Call | How to interpret the result |
| --- | --- |
| `mphys_raycast` | On a hit, `distance_or_toi` is distance along the normalized ray. |
| `mphys_sweep_sphere` | On a hit, `distance_or_toi` is the fraction of travel from start to end. A result of 0.4 over five units means two units of motion. |
| `mphys_sweep_capsule` | As above, for a vertical capsule, optionally ignoring one body. |
| `mphys_overlap_sphere` | Returns the number of handles written. Planes are not reported. |
| `mphys_move_character` | Pass a displacement in `desired_move`. Carry the returned position and grounded flag into the next call. Use `mphys_move_character_ignoring` when the character has its own body. |

Rays and overlaps report triggers; sweeps and character movement skip them.
Joints are not part of this API.

`mphys_events` copies events into a buffer of yours: first one per pair of a
trigger and a body that overlaps it, then one per contact point. Triggers come
first, so a short buffer drops contacts before them. Contacts belong to the last
step, also after `mphys_advance` ran several. Trigger overlaps are tested against
the poses at the time of the call, so a body moved out of a trigger has no event.

**Collision geometry & broadphase.** Raycasts test exact sphere, AABB, plane,
and vertical capsule (cylinder plus hemispherical end-caps) shapes. Sphere sweeps
and sphere-casts test exact Minkowski-sum capsules and rounded boxes (faces, edge
cylinders, and corner spheres), overlap queries test exact collider distances,
and character movement sweeps the full vertical capsule segment without vertical
gaps. The broadphase sorts the bounds of all bodies along the axis on which they
spread the most and sweeps them eight at a time, so body sizes can differ by any
factor. A few very wide bodies cost one bounds test per body and step. A world
holds 16 candidate pairs and 24 contacts per body of its capacity; beyond that,
pairs between moving bodies are dropped before pairs with fixed ones. Use a plane
for an unbounded floor.

## Find paths and steer a crowd

The navigation library never allocates. Ask for the size of a grid or a crowd,
create it inside your own buffer and free the buffer when you are done.

```c
const float corner[3] = {0, 0, 0}, lo[3] = {15, 0, 0}, hi[3] = {17, 2, 24};
const float from[3] = {4, 0, 4}, to[3] = {28, 0, 4};
MnavAgentShape agent = {.radius = 0.4f, .height = 1.8f, .step_height = 0.3f};
uint64_t bytes = mnav_grid_required_bytes(64, 64);
void *buffer = malloc(bytes);
MnavGrid *grid = mnav_grid_create(64, 64, corner, 0.5f, buffer, bytes);
mnav_grid_block_aabb(grid, lo, hi, &agent);
mnav_grid_build(grid);

float points[16][3];
uint32_t count;
if (mnav_find_path(grid, from, to, points[0], 16, &count) == MNAV_PATH_FOUND)
    printf("%u turns\n", count);
free(buffer);
```

Obstacles only add up. To remove one, create the grid again in the same buffer.
After `mnav_grid_block_aabb`, searches and crowd steps return
`MNAV_ERR_NOT_BUILT` until the next `mnav_grid_build`. A search returns how it
ended: `MNAV_PATH_TRUNCATED` still leaves a usable prefix in the points.

A crowd stores a path per agent. `mnav_crowd_set_goal` searches it,
`mnav_crowd_step` moves every agent around the others and `mnav_crowd_view`
borrows the position and velocity columns, which keep their address.

## Diagnose an integration

| Symptom | Check |
| --- | --- |
| `pkg-config` cannot find a module | From the archive root, run `PKG_CONFIG_PATH="$PWD/lib/pkgconfig" pkg-config --cflags --libs malphas-ecs malphas-physics`. The paths should point into this archive. |
| Loader cannot find a library | Run `LD_LIBRARY_PATH="$PWD/lib" ldd ./test_c` and check both Malphas entries resolve inside this archive. |
| ABI mismatch | Compare both runtime ABI functions against the matching header constants. On this target `sizeof(MecsSlabView)` is 72 bytes. The 64-byte alignment applies to data columns. |
| Creation or spawn fails | Check for `NULL` worlds, `MECS_INVALID_ENTITY` and `MPHYS_INVALID_BODY`. Check allocation size and capacity. The physics world allows up to 32 planes. |
| A call fails | `int32_t` results are `0` on success, `-1` for a null or invalid argument and `-2` for a stale handle; the headers list the rest. Retain the full 64-bit handle. |
| A query appears to hit everything | Raycasts and sweeps return `1` for a hit, `0` for a miss and a negative code for invalid input, leaving the output untouched. Read hit data only when the return value equals `1`. |

## Build from a source checkout

Run these tasks at the repository root with Pixi and the Git submodules
initialized. Choose the task that matches the artifact you need.

| Task | Result |
| --- | --- |
| `pixi run build-sdk` | Build host libraries and pkg-config files in `build/sdk/`. Source headers live in `sdk/include/`. |
| `pixi run test-sdk` | Build the host libraries, run the tests of every export in `sdk/tests/` and the three example clients. Rust runs when `rustc` is available. Ends with a 200-cycle soak. |
| `pixi run python3 scripts/build_sdk.py --soak [CYCLES]` | Build the host libraries, copy them out of the checkout and repeat world lifetimes from C11 and Python (2000 cycles by default). Fails on stale handles that resolve, diverging results or, on Linux, growing resident memory. |
| `pixi run package-sdk` | Build the Linux x86-64-v3 archive, extract it, verify checksums and run all three installed clients. The archive and its checksum appear in `dist/`. |

Packaging needs a C11 compiler, `pkg-config`, `rustc`, `readelf` and
`sha256sum` in the build environment. The archive includes both license
texts. Choose MIT or Apache-2.0.
