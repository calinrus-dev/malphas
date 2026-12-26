// node sdk/wasm/smoke.mjs build/wasm/malphas_core.wasm
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import {
  BODY_DYNAMIC, BODY_STATIC, COMP_TRANSFORM, COMP_VELOCITY, INVALID_HANDLE, SHAPE_PLANE, SHAPE_SPHERE, loadMalphas,
} from "./malphas.mjs";

const bytes = await readFile(process.argv[2]);
assert.deepEqual(WebAssembly.Module.imports(new WebAssembly.Module(bytes)), [], "the core must import nothing");
const malphas = await loadMalphas(bytes);
const { c } = malphas;

function ecs() {
  const count = 2048;
  const world = c.mecs_world_create(count, 0n, 0n);
  assert.notEqual(world, 0);
  assert.equal(c.mecs_spawn_batch(world, COMP_TRANSFORM | COMP_VELOCITY, count, 0), count);
  for (const slab of malphas.slabs(world, COMP_VELOCITY)) {
    for (let i = 0; i < slab.count; i++) {
      slab.localX[i] = Number(slab.entityIds[i] & 0xffffffffn);
      slab.velX[i] = 2;
    }
  }
  for (let step = 0; step < 4; step++) {
    for (const { localX, velX } of malphas.slabs(world, COMP_VELOCITY)) {
      for (let i = 0; i < localX.length; i++) localX[i] += velX[i] * 0.25;
    }
  }
  let seen = 0;
  const slabs = malphas.slabs(world, COMP_TRANSFORM);
  malphas.withBlock(12, (out) => {
    for (const { count: rows, entityIds } of slabs) {
      for (let i = 0; i < rows; i++, seen++) {
        assert.equal(c.mecs_get_pos(world, entityIds[i], out), 0);
        assert.equal(malphas.floats(out, 1)[0], Number(entityIds[i] & 0xffffffffn) + 2);
      }
    }
  });
  assert.equal(seen, count);
  c.mecs_world_destroy(world);
  return count;
}

function physics() {
  const world = c.mphys_world_create(64, 0, 0n);
  assert.notEqual(world, 0);
  malphas.spawnBody(world, { motion: BODY_STATIC, shape: SHAPE_PLANE, pos: [0, 0, 0], halfExtents: [0, 1, 0] });
  const ball = malphas.spawnBody(world, {
    motion: BODY_DYNAMIC, shape: SHAPE_SPHERE, pos: [0, 10, 0], halfExtents: [0.5, 0.5, 0.5], mass: 1,
  });
  assert.notEqual(ball, INVALID_HANDLE);
  const slot = 1;
  const run = (steps) => {
    for (let i = 0; i < steps; i++) assert.equal(c.mphys_step(world, 1 / 60), 0);
    return malphas.bodies(world).posY[slot];
  };
  const falling = run(30);
  assert.ok(Math.abs(falling - 8.7839) < 1e-3, `after 30 steps y = ${falling}`);
  const resting = run(300);
  assert.ok(Math.abs(resting - 0.5) < 0.02, `at rest y = ${resting}`);
  c.mphys_world_destroy(world);
  return [falling, resting];
}

// Covers the sinf and cosf of the runtime through the public interface.
function rotation() {
  const world = c.mphys_world_create(64, 0, 0n);
  const body = malphas.spawnBody(world, {
    motion: BODY_DYNAMIC, shape: SHAPE_SPHERE, pos: [0, 0, 0], halfExtents: [1, 1, 1], mass: 1,
  });
  malphas.withBlock(28, (block) => {
    malphas.floats(block, 3).set([0, 2, 0]);
    assert.equal(c.mphys_set_damping(world, body, 0, 0), 0);
    assert.equal(c.mphys_set_ang_vel(world, body, block), 0);
    for (let i = 0; i < 30; i++) assert.equal(c.mphys_step(world, 1 / 60), 0);
    assert.equal(c.mphys_get_pose(world, body, block, block + 12), 0);
    const [x, y, z, w] = malphas.floats(block + 12, 4);
    const error = Math.hypot(x, y - Math.sin(0.5), z, w - Math.cos(0.5));
    assert.ok(error < 1e-5, `rotation is off by ${error}`);
  });
  c.mphys_world_destroy(world);
}

// Sizes are computed in 32 bits, so these must fail instead of wrapping to a short allocation.
function capacityLimits() {
  for (const capacity of [(1 << 18) + 1, 1 << 24, 1 << 28, -1]) {
    assert.equal(c.mphys_world_create(capacity, 0, 0n), 0, `physics capacity ${capacity >>> 0}`);
    assert.equal(c.mphys_world_required_bytes(capacity), 1n << 32n);
  }
  for (const capacity of [(1 << 24) + 1, 1 << 27, 1 << 28, -1]) {
    assert.equal(c.mecs_world_create(capacity, 0n, 0n), 0, `ECS capacity ${capacity >>> 0}`);
  }
}

const entities = ecs();
const [falling, resting] = physics();
rotation();
capacityLimits();
const pages = c.memory.buffer.byteLength;
for (let i = 0; i < 50; i++) ecs(), physics();
assert.equal(c.memory.buffer.byteLength, pages, "destroyed worlds must return their memory");
console.log(`PASS WASM SMOKE | ${entities} entities, ball y ${falling.toFixed(4)} then ${resting.toFixed(4)}, no imports`);
