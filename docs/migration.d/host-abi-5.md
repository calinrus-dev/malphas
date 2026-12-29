## malphas_abi.h: host ABI 5

A core refuses a host with another `MALPHAS_ABI_VERSION`, so rebuild the host, the core and every project library together. C hosts and code that reads the tables directly also have to change:

- `MalphasHostRenderTable.skin_slot_count` is gone, and `skin_set_instances` takes its place. It takes the whole list of skinned instances, up to 64, and poses 16 to 79 of `skin_set_palette` and `skin_set_morph_weights` are its entries. Send the list again when `skin_generation` changes. Count slots by calling `skin_describe` until it returns -1.
- `MalphasSkinDesc` has 56 bytes and no copy of clip 0. Read `clips_ptr[0]`.
- `MalphasHostIoTable` has 48 bytes, with `file_table_ptr` at the end. `MalphasGlbInstance` has 80 and `MalphasGlbImport` 136.
- `MALPHAS_WRITE_EXISTS` is now `MALPHAS_FILE_ERR_EXISTS`, with the same value.
- On Android, `read_file` returns -4 for a short read, as on the other hosts.

Before:

```c
for (uint32_t slot = 0; slot < table->skin_slot_count(table->ctx); ++slot) {
    table->skin_describe(table->ctx, slot, &desc);
    use_clip(desc.clip_channels_ptr, desc.clip_duration);
}
```

After:

```c
for (uint32_t slot = 0; table->skin_describe(table->ctx, slot, &desc) == 0; ++slot) {
    const MalphasAnimClipDesc* clips = (const MalphasAnimClipDesc*)(uintptr_t)desc.clips_ptr;
    if (desc.clip_count) use_clip(clips[0].channels_ptr, clips[0].duration);
}
```

Scenes, snapshots and packs do not change.
