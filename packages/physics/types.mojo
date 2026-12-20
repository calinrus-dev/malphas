"""Core data types, handles, and layout invariants for freestanding SoA malphas_physics."""
from std.memory import OpaquePointer

from std.sys import size_of
from math.vec import Vec3f

comptime PhysicsAllocFn = def(UInt64, UInt32) thin abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]
comptime PhysicsFreeFn = def(OpaquePointer[MutUntrackedOrigin], UInt64) thin abi("C") -> None

# Body motion types
comptime BODY_STATIC: UInt32 = 0
comptime BODY_KINEMATIC: UInt32 = 1
comptime BODY_DYNAMIC: UInt32 = 2

# Collision shape kinds
comptime SHAPE_SPHERE: UInt32 = 0
comptime SHAPE_BOX: UInt32 = 1
comptime SHAPE_CAPSULE: UInt32 = 2
comptime SHAPE_PLANE: UInt32 = 3


enum BodyKind(Copyable, Movable, Equatable):
    """Typed Mojo 1.3 rigid-body motion kind mirroring BODY_* SoA tags."""

    case static
    case kinematic
    case dynamic


enum ShapeKind(Copyable, Movable, Equatable):
    """Typed Mojo 1.3 collider shape kind mirroring SHAPE_* SoA tags."""

    case sphere
    case box
    case capsule
    case plane


def body_kind_to_u32(kind: BodyKind) -> UInt32:
    match kind:
        case BodyKind.static: return BODY_STATIC
        case BodyKind.kinematic: return BODY_KINEMATIC
        case BodyKind.dynamic: return BODY_DYNAMIC


def body_kind_from_u32(raw: UInt32) -> BodyKind:
    if raw == BODY_KINEMATIC: return BodyKind.kinematic
    if raw == BODY_DYNAMIC: return BodyKind.dynamic
    return BodyKind.static


def shape_kind_to_u32(kind: ShapeKind) -> UInt32:
    match kind:
        case ShapeKind.sphere: return SHAPE_SPHERE
        case ShapeKind.box: return SHAPE_BOX
        case ShapeKind.capsule: return SHAPE_CAPSULE
        case ShapeKind.plane: return SHAPE_PLANE


def shape_kind_from_u32(raw: UInt32) -> ShapeKind:
    if raw == SHAPE_BOX: return ShapeKind.box
    if raw == SHAPE_CAPSULE: return ShapeKind.capsule
    if raw == SHAPE_PLANE: return ShapeKind.plane
    return ShapeKind.sphere

# Per-body bitmask flags
comptime BODY_FLAG_ALIVE: UInt32 = 1 << 0
comptime BODY_FLAG_DYNAMIC: UInt32 = 1 << 1
comptime BODY_FLAG_KINEMATIC: UInt32 = 1 << 2
comptime BODY_FLAG_SLEEPING: UInt32 = 1 << 3
comptime BODY_FLAG_DIRTY_OUT: UInt32 = 1 << 4
comptime BODY_FLAG_TRIGGER: UInt32 = 1 << 5
comptime BODY_FLAG_CCD: UInt32 = 1 << 6

comptime INVALID_BODY: UInt64 = 0xFFFFFFFFFFFFFFFF
comptime HASH_TABLE_SIZE: Int = 16384  # Power of two for fast spatial hash masking
comptime HASH_TABLE_MASK: Int = HASH_TABLE_SIZE - 1


def body_handle_make(idx: UInt32, gen: UInt32) -> UInt64:
    return UInt64(idx) | (UInt64(gen) << 32)


def body_handle_index(handle: UInt64) -> Int:
    return Int(handle & 0xFFFFFFFF)


def body_handle_gen(handle: UInt64) -> UInt32:
    return UInt32((handle >> 32) & 0xFFFFFFFF)


@fieldwise_init
struct BodyDesc(Copyable, Movable, TrivialRegisterPassable):
    """Descriptor for spawning a static, kinematic, or dynamic rigid body."""

    var motion_type: UInt32
    var shape_kind: UInt32
    var pos: Vec3f
    var vel: Vec3f
    var half_extents: Vec3f  # Sphere: (r, r, r); Box: (hx, hy, hz); Capsule: (r, half_h, r); Plane: unit normal
    var mass: Float32
    var restitution: Float32
    var friction: Float32
    var linear_damping: Float32
    var angular_damping: Float32
    var user_entity_id: UInt64

    @staticmethod
    def dynamic_sphere(
        pos: Vec3f,
        radius: Float32,
        mass: Float32 = 1.0,
        restitution: Float32 = 0.35,
        friction: Float32 = 0.5,
        user_entity_id: UInt64 = 0,
    ) -> Self:
        return Self(
            BODY_DYNAMIC,
            SHAPE_SPHERE,
            pos,
            Vec3f(0.0, 0.0, 0.0),
            Vec3f(radius, radius, radius),
            mass,
            restitution,
            friction,
            0.05,
            0.08,
            user_entity_id,
        )

    @staticmethod
    def dynamic_box(
        pos: Vec3f,
        half_extents: Vec3f,
        mass: Float32 = 1.0,
        restitution: Float32 = 0.25,
        friction: Float32 = 0.55,
        user_entity_id: UInt64 = 0,
    ) -> Self:
        return Self(
            BODY_DYNAMIC,
            SHAPE_BOX,
            pos,
            Vec3f(0.0, 0.0, 0.0),
            half_extents,
            mass,
            restitution,
            friction,
            0.05,
            0.08,
            user_entity_id,
        )

    @staticmethod
    def dynamic_capsule(
        pos: Vec3f,
        radius: Float32,
        half_height: Float32,
        mass: Float32 = 1.0,
        restitution: Float32 = 0.2,
        friction: Float32 = 0.5,
        user_entity_id: UInt64 = 0,
    ) -> Self:
        return Self(
            BODY_DYNAMIC,
            SHAPE_CAPSULE,
            pos,
            Vec3f(0.0, 0.0, 0.0),
            Vec3f(radius, half_height, radius),
            mass,
            restitution,
            friction,
            0.05,
            0.08,
            user_entity_id,
        )

    @staticmethod
    def static_box(
        pos: Vec3f,
        half_extents: Vec3f,
        restitution: Float32 = 0.2,
        friction: Float32 = 0.65,
        user_entity_id: UInt64 = 0,
    ) -> Self:
        return Self(
            BODY_STATIC,
            SHAPE_BOX,
            pos,
            Vec3f(0.0, 0.0, 0.0),
            half_extents,
            0.0,
            restitution,
            friction,
            0.0,
            0.0,
            user_entity_id,
        )

    @staticmethod
    def static_sphere(
        pos: Vec3f,
        radius: Float32,
        restitution: Float32 = 0.2,
        friction: Float32 = 0.65,
        user_entity_id: UInt64 = 0,
    ) -> Self:
        return Self(
            BODY_STATIC,
            SHAPE_SPHERE,
            pos,
            Vec3f(0.0, 0.0, 0.0),
            Vec3f(radius, radius, radius),
            0.0,
            restitution,
            friction,
            0.0,
            0.0,
            user_entity_id,
        )

    @staticmethod
    def static_capsule(
        pos: Vec3f,
        radius: Float32,
        half_height: Float32,
        restitution: Float32 = 0.2,
        friction: Float32 = 0.65,
        user_entity_id: UInt64 = 0,
    ) -> Self:
        return Self(
            BODY_STATIC,
            SHAPE_CAPSULE,
            pos,
            Vec3f(0.0, 0.0, 0.0),
            Vec3f(radius, half_height, radius),
            0.0,
            restitution,
            friction,
            0.0,
            0.0,
            user_entity_id,
        )

    @staticmethod
    def kinematic_box(
        pos: Vec3f,
        half_extents: Vec3f,
        restitution: Float32 = 0.2,
        friction: Float32 = 0.6,
        user_entity_id: UInt64 = 0,
    ) -> Self:
        return Self(
            BODY_KINEMATIC,
            SHAPE_BOX,
            pos,
            Vec3f(0.0, 0.0, 0.0),
            half_extents,
            0.0,
            restitution,
            friction,
            0.0,
            0.0,
            user_entity_id,
        )

    @staticmethod
    def static_plane(
        point: Vec3f,
        normal: Vec3f,
        restitution: Float32 = 0.2,
        friction: Float32 = 0.7,
        user_entity_id: UInt64 = 0,
    ) -> Self:
        return Self(
            BODY_STATIC,
            SHAPE_PLANE,
            point,
            Vec3f(0.0, 0.0, 0.0),
            normal.normalized(),
            0.0,
            restitution,
            friction,
            0.0,
            0.0,
            user_entity_id,
        )


@fieldwise_init
struct ContactManifold(Copyable, Movable, TrivialRegisterPassable):
    """48-byte single-point contact manifold between body_a and body_b."""

    var body_a: UInt32
    var body_b: UInt32
    var nx: Float32
    var ny: Float32
    var nz: Float32
    var penetration: Float32
    var px: Float32
    var py: Float32
    var pz: Float32
    var normal_impulse: Float32
    var restitution: Float32
    var friction: Float32


@fieldwise_init
struct RaycastHit(Copyable, Movable, TrivialRegisterPassable):
    """48-byte 3D raycast intersection result."""

    var body_handle: UInt64
    var user_entity_id: UInt64
    var point: Vec3f
    var normal: Vec3f
    var distance: Float32
    var hit: UInt32

    @staticmethod
    def miss() -> Self:
        return Self(INVALID_BODY, 0, Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.0, 0)


@fieldwise_init
struct PhysicsStats(Copyable, Movable, TrivialRegisterPassable):
    var body_count: UInt32
    var active_dynamic: UInt32
    var sleeping_count: UInt32
    var broadphase_pairs: UInt32
    var contact_count: UInt32
    var sync_written: UInt32


def verify_physics_layouts():
    comptime assert size_of[ContactManifold]() == 48, "ContactManifold must be 48 bytes"
    comptime assert size_of[RaycastHit]() == 48, "RaycastHit must be 48 bytes"
