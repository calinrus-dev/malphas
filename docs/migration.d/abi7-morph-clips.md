## malphas_abi.h: MalphasSkinDesc has the morph weights of the pack, host ABI 7

`MalphasSkinDesc` grows from 56 to 64 bytes and `MALPHAS_ABI_VERSION` is 7. Hosts and cores that implement or call `skin_describe` have to rebuild together, and so does every project library. Offsets 0 to 55 do not move.

Before:

```c
unsigned char desc[56];
table->skin_describe(table->ctx, slot, desc);
```

After:

```c
MalphasSkinDesc desc;
table->skin_describe(table->ctx, slot, &desc);
const float* weights = (const float*)(uintptr_t)desc.morph_weights_ptr; /* morph_target_count values, or NULL without targets */
```

The pointer is valid until `skin_generation` changes. Scenes, saved games and packs still load. To play the `weights` animations of a glTF file, bake its pack again. A host with ABI 6 skips the clips of such a pack that have them.
