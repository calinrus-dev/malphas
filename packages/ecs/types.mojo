from std.memory import OpaquePointer
from std.sys import size_of

# Primitive C-ABI callback typedefs (binary identical to host callback table,
# zero external engine imports so malphas_ecs compiles 100% standalone).
comptime PagePtr = OpaquePointer[MutUntrackedOrigin]
comptime AllocPagesFn = def(UInt64, UInt32) thin abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]
comptime FreePagesFn = def(OpaquePointer[MutUntrackedOrigin], UInt64) thin abi("C") -> None
comptime DispatchJobsFn = def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None


@fieldwise_init
struct PlanarSchemaInfo(TrivialRegisterPassable):
    """32-byte C-ABI component schema descriptor (binary identical to MalphasComponentSchema)."""
    var schema_hash: UInt64
    var type_id: UInt32
    var element_size: UInt32
    var alignment: UInt32
    var flags: UInt32
    var reserved: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0)


def verify_types_layouts():
    comptime assert size_of[PlanarSchemaInfo]() == 32, "PlanarSchemaInfo must be 32 bytes"
