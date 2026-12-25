"""Fixed-capacity typed blackboard, stored inline without heap allocations."""

from std.memory import bitcast
from math import Vec3f

comptime _Slot = SIMD[DType.uint32, 4]  # Payload bits in lanes 0..2, type tag in lane 3
comptime _EMPTY: UInt32 = 0; comptime _VEC3: UInt32 = 4
comptime _FLOAT: UInt32 = 1; comptime _INT: UInt32 = 2; comptime _BOOL: UInt32 = 3


struct Blackboard[capacity: Int = 16](Copyable, Movable):
    """Values of one agent, addressed by integer keys in `[0, capacity)`.

    A key keeps the type of its first write until `reset`. Setters return False for a key out of range or of
    another type, and getters return their default for those and for absent keys. A write that changes the stored
    bits sets the dirty bit of the key and stamps it with the next `generation`.
    """

    var slots: Array[_Slot, Self.capacity]
    var stamps: Array[UInt32, Self.capacity]
    var dirty: UInt64
    var generation: UInt32

    def __init__(out self):
        comptime assert 1 <= Self.capacity and Self.capacity <= 64, "Blackboard holds 1 to 64 keys"
        self.slots = Array[_Slot, Self.capacity](fill=_Slot(0))
        self.stamps = Array[UInt32, Self.capacity](fill=0)
        self.dirty = 0
        self.generation = 0

    def reset(mut self):
        """Remove every key. Keys that held a value become dirty, so observers see the removal."""
        for key in range(Self.capacity):
            if self.slots[key][3] != _EMPTY:
                self._store(key, _Slot(0))

    def set_f32(mut self, key: Int, value: Float32) -> Bool:
        return self._write(key, _Slot(bitcast[DType.uint32, 1](value), 0, 0, _FLOAT))

    def set_i32(mut self, key: Int, value: Int32) -> Bool:
        return self._write(key, _Slot(bitcast[DType.uint32, 1](value), 0, 0, _INT))

    def set_bool(mut self, key: Int, value: Bool) -> Bool:
        return self._write(key, _Slot(UInt32(1 if value else 0), 0, 0, _BOOL))

    def set_vec3(mut self, key: Int, value: Vec3f) -> Bool:
        var bits = bitcast[DType.uint32, 4](SIMD[DType.float32, 4](value.x, value.y, value.z, 0.0))
        bits[3] = _VEC3
        return self._write(key, bits)

    def get_f32(self, key: Int, default: Float32 = 0.0) -> Float32:
        var slot = self._read(key)
        return bitcast[DType.float32, 1](slot[0]) if slot[3] == _FLOAT else default

    def get_i32(self, key: Int, default: Int32 = 0) -> Int32:
        var slot = self._read(key)
        return bitcast[DType.int32, 1](slot[0]) if slot[3] == _INT else default

    def get_bool(self, key: Int, default: Bool = False) -> Bool:
        var slot = self._read(key)
        return slot[0] != 0 if slot[3] == _BOOL else default

    def get_vec3(self, key: Int, default: Vec3f = Vec3f(0.0, 0.0, 0.0)) -> Vec3f:
        var slot = self._read(key)
        var v = bitcast[DType.float32, 4](slot)
        return Vec3f(v[0], v[1], v[2]) if slot[3] == _VEC3 else default

    def scalar(self, key: Int) -> Optional[Float32]:
        """Any scalar type as Float32, with booleans as 0 or 1. None for a vector or an absent key."""
        var slot = self._read(key)
        if slot[3] == _FLOAT:
            return bitcast[DType.float32, 1](slot[0])
        if slot[3] == _INT:
            return Float32(bitcast[DType.int32, 1](slot[0]))
        return Optional(Float32(slot[0])) if slot[3] == _BOOL else None

    def changed_since(self, key: Int, generation: UInt32) -> Bool:
        """Whether `key` changed after `generation` was read. Unlike `take_dirty`, it serves many observers."""
        return self._in_range(key) and self.stamps[key] > generation

    def take_dirty(mut self) -> UInt64:
        """Bit `key` is set for each key that changed since the last call."""
        var mask = self.dirty
        self.dirty = 0
        return mask

    def _in_range(self, key: Int) -> Bool:
        return 0 <= key and key < Self.capacity

    def _read(self, key: Int) -> _Slot:
        return self.slots[key] if self._in_range(key) else _Slot(0)

    def _write(mut self, key: Int, value: _Slot) -> Bool:
        if not self._in_range(key):
            return False
        var old = self.slots[key]
        if old[3] != _EMPTY and old[3] != value[3]:
            return False
        if old != value:
            self._store(key, value)
        return True

    def _store(mut self, key: Int, value: _Slot):
        self.generation += 1
        self.slots[key] = value
        self.stamps[key] = self.generation
        self.dirty |= UInt64(1) << UInt64(key)
