## ecs: unused typed methods are gone

Only code that calls one of these has to act. Snapshots and component layouts do not change.

| Removed | Use instead |
| --- | --- |
| `Query.each_slab`, `each_slab_ctx` | `for slab in query.slabs(world)`, or `par_each_slab` |
| `Query.each_tiles`, `each_tiles_ctx` | `for tile in query.tiles(world)` |
| `load_tile_idx`, `unsafe_load_tile_idx` of `ReadPlanar` and `MutPlanar` | `load_tile` and `unsafe_load_tile` with the field name |
| `store_tile_idx`, `unsafe_store_tile_idx` of `MutPlanar` | `store_tile` and `unsafe_store_tile` with the field name |
| `fma_field` of `MutPlanar` and `MutSlab` | `tile.load` and `tile.store` in `query.tiles(world)`, or `fma_all` for every field |
| `copy_field` of `MutPlanar` and `MutSlab` | `tile.load` and `tile.store` in `query.tiles(world)` |
| `full_tiles` of `ReadPlanar`, `MutPlanar`, `ReadSlab` and `MutSlab` | `len(view) // TILE_WIDTH` |
| `opt_planar` of `ReadSlab` and `MutSlab` | `row.opt[T]()` in `iter` or `read_iter` |
| `CompMask256.bit(id)`, `from_128(lo, hi)` | `CompMask256.zero().with_bit(id)`, `CompMask256(lo, hi, 0, 0)` |
| `CompMask256.is_zero()` | `mask.equals(CompMask256.zero())` |
| `ColumnDirtyMasks.mark_tile_written`, `mark_row_written`, `mark_all_tiles`, `clear_editor` | Write `changed_sim_mask` and `changed_editor_mask` |
| `StorageClass.from_u8` | Compare with `StorageClass.to_u8()` |
| `PlanarSchema.abi_schema(id)` | Fill a `PlanarSchemaInfo` from `SCHEMA_HASH`, `SIZE_BYTES`, `ALIGN_BYTES`, `IS_COLD` and `IS_GPU_POD` |
| `World.into_raw` | `World.raw_mut()`, while the `World` keeps its pages |

Before:

```mojo
def integrate[o: MutOrigin](slab: MutSlab[o, Mut[Pos], Read[Vel]]):
    slab.fma_field[Pos, "x", Vel, "vx"](0.016)

query.each_slab[integrate](world)
```

After:

```mojo
for tile in query.tiles(world):
    tile.store[Pos, "x"](tile.load[Pos, "x"]() + tile.load[Vel, "vx"]() * 0.016)
```
