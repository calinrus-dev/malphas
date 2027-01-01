## `behavior`: `Blackboard.scalar` is removed

A key keeps the type of its first write, so read it with the getter of that type. `get_f32` does not convert: for a key that `set_i32` or `set_bool` wrote, it returns its default.

Before:

```mojo
_ = board.set_f32(SPEED, 2.5)
var speed = board.scalar(SPEED).or_else(0.0)
var ammo = board.scalar(AMMO).or_else(0.0)  # Written with set_i32
```

After:

```mojo
_ = board.set_f32(SPEED, 2.5)
var speed = board.get_f32(SPEED, 0.0)
var ammo = Float32(board.get_i32(AMMO, 0))
```
