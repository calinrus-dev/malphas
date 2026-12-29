## vfs: a view of a scene file tells the state of a saved game apart

`MsceneView` has two more fields, `state_ptr` and `state_size`, and `MSCENE_UNKNOWN_FLAGS` no longer has bit 2, which marks a saved game. `payload_ptr`, `payload_size` and `header.payload_offset` of the view describe the ECS snapshot, after the state. A program that opens `.mscene` files and writes them again has to refuse one with state, or the state is lost.

Before:

```mojo
if mscene_load(bytes, size, view) == VFS_OK:
    edit(view)
```

After:

```mojo
if mscene_load(bytes, size, view) == VFS_OK and view.state_size == 0:
    edit(view)
```

Scenes do not change. v0.3.0 refuses a saved game with `needs a newer Malphas (flags 0x0004)`.
