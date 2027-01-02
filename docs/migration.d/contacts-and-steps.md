## `physics`: `physics_collect_events` writes triggers first

The events of a trigger come before those of contacts. A loop that stops at the first event of another kind has to start with triggers now. One that reads `kind` needs no change.

Before:

```mojo
var i = 0
while i < bank.event_count and bank.events()[unsafe_offset=i].kind == PHYS_EVENT_COLLISION: i += 1
```

After:

```mojo
var i = 0
while i < bank.event_count and bank.events()[unsafe_offset=i].kind == PHYS_EVENT_TRIGGER: i += 1
```

Scenes and saved games keep their layout. A `Joint` of kind distance with `rest_length` 0 and a `high_limit` above 0, which did nothing before, now has a cone: set `high_limit` to -1 to take it away. Build the systems of a project again.
