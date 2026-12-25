// Typed-array access to malphas_core.wasm for browsers and Node.
//
// Struct layouts are those of sdk/include/*.h: an address inside a struct takes 8 bytes. Growing
// memory detaches every typed array, so read a view again after any call that can allocate.

export const COMP_TRANSFORM = 1n;
export const COMP_VELOCITY = 2n;
export const INVALID_HANDLE = 0xffffffffffffffffn;
export const BODY_STATIC = 0;
export const BODY_DYNAMIC = 2;
export const SHAPE_SPHERE = 0;
export const SHAPE_BOX = 1;
export const SHAPE_PLANE = 3;

const SLAB_VIEW_BYTES = 72;
const BODY_DESC_BYTES = 72;
const SOA_VIEW_BYTES = 56;

/** Instantiates the module, which imports nothing. */
export async function loadMalphas(bytes) {
  const { instance } = await WebAssembly.instantiate(bytes, {});
  return new Malphas(instance.exports);
}

export class Malphas {
  constructor(exports) {
    this.c = exports;
  }

  /** Address of `bytes` uninitialized, 64-byte aligned bytes. Release it with `c.malphas_free`. */
  alloc(bytes) {
    const address = this.c.malphas_alloc(BigInt(bytes)) >>> 0;
    if (address === 0) throw new RangeError(`cannot allocate ${bytes} bytes of linear memory`);
    return address;
  }

  floats(address, count) {
    return new Float32Array(this.c.memory.buffer, address, count);
  }

  /** Calls `body` with the address of a temporary block. */
  withBlock(bytes, body) {
    const address = this.alloc(bytes);
    try {
      return body(address);
    } finally {
      this.c.malphas_free(address);
    }
  }

  /** Columns of the slabs that hold every component in `mask`; a missing column is null. */
  slabs(world, mask) {
    const total = this.c.mecs_iter_slabs(world, mask, 0, 0) >>> 0;
    if (total === 0) return [];
    return this.withBlock(total * SLAB_VIEW_BYTES, (views) => {
      this.c.mecs_iter_slabs(world, mask, views, total);
      const { buffer } = this.c.memory;
      const data = new DataView(buffer);
      return Array.from({ length: total }, (_, i) => {
        const at = views + i * SLAB_VIEW_BYTES;
        const count = data.getUint32(at + 56, true);
        const column = (field, Type) => {
          const address = Number(data.getBigUint64(at + 8 * field, true));
          return address === 0 ? null : new Type(buffer, address, count);
        };
        const [localX, localY, localZ, velX, velY, velZ] = [1, 2, 3, 4, 5, 6].map((f) => column(f, Float32Array));
        return { count, entityIds: column(0, BigUint64Array), localX, localY, localZ, velX, velY, velZ };
      });
    });
  }

  /** Returns the body handle, or INVALID_HANDLE for a rejected description. */
  spawnBody(world, { motion, shape, pos, halfExtents, mass = 0, restitution = 0, friction = 0.5, tag = 0n }) {
    return this.withBlock(BODY_DESC_BYTES, (desc) => {
      const { buffer } = this.c.memory;
      new Uint8Array(buffer, desc, BODY_DESC_BYTES).fill(0);
      new Uint32Array(buffer, desc, 2).set([motion, shape]);
      const fields = this.floats(desc + 8, 12);
      fields.set(pos, 0);
      fields.set(halfExtents, 6);
      fields.set([mass, restitution, friction], 9);
      new BigUint64Array(buffer, desc + 64, 1)[0] = tag;
      return BigInt.asUintN(64, this.c.mphys_spawn_body(world, desc));
    });
  }

  /** Position and velocity columns of a physics world, indexed by body slot. */
  bodies(world) {
    return this.withBlock(SOA_VIEW_BYTES, (view) => {
      if (this.c.mphys_soa_view(world, view) !== 0) throw new Error("mphys_soa_view failed");
      const { buffer } = this.c.memory;
      const data = new DataView(buffer);
      const slots = data.getUint32(view + 48, true);
      const [posX, posY, posZ, velX, velY, velZ] = [0, 1, 2, 3, 4, 5].map(
        (field) => new Float32Array(buffer, Number(data.getBigUint64(view + 8 * field, true)), slots),
      );
      return { slots, posX, posY, posZ, velX, velY, velZ };
    });
  }
}
