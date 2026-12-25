## ecs: PlanarSchema.emit_field_descs is generic over MutOrigin

`PlanarSchema.emit_field_descs` now accepts `Pointer[FieldDesc, origin]` parameterized on `origin: MutOrigin` instead of `Pointer[FieldDesc, MutUntrackedOrigin]`. Existing calls that pass `MutUntrackedOrigin` pointers still compile unchanged, and callers with stack or array buffers can pass `descs.unsafe_ptr()` directly without casting to `MutUntrackedOrigin`.

Before:

```mojo
var n = PlanarSchema[MyComp].emit_field_descs(
    descs.unsafe_ptr().origin_cast[mut=True, origin=MutUntrackedOrigin](),
    MAX_FIELDS,
    comp_id,
)
```

After:

```mojo
var n = PlanarSchema[MyComp].emit_field_descs(
    descs.unsafe_ptr(),
    MAX_FIELDS,
    comp_id,
)
```
