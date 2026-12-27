# Sanctum Project

A small project that walks an avatar and turns a relic. For a character that collides and jumps, start from the
`third-person` template or the [playable slice](../../samples/README.md).

## What Is Included

- `malphas.project`: `schema=1` project manifest matching the Workbench/Player manifest parser.
- `systems/sanctum_systems.mojo`: `tick`, which moves the entity of the role `move` with the shared input map, orbits the camera around it and turns the entity of the role `spin`.

## Running & Verifying

Run the suite of these systems and of the third-person controller with warnings treated as errors:

```bash
pixi run mojo run --Werror -I packages -I modules -I runtime -I deps/stolas/src -I deps/phoenix/src -I examples/sanctum_demo tests/test_gameplay_sanctum.mojo
```

Verify static architecture hygiene and Play/Player runtime parity:

```bash
pixi run test-hygiene
pixi run test-project-parity
```
