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


enum BodyKind(TrivialRegisterPassable, Equatable):
    """Typed Mojo 1.3 rigid-body motion kind mirroring BODY_* SoA tags."""

    case static
    case kinematic
    case dynamic


enum ShapeKind(TrivialRegisterPassable, Equatable):
    """Typed Mojo 1.3 collider shape kind mirroring SHAPE_* SoA tags."""

    case sphere
    case box
    case capsule
    case plane


enum JointKind(TrivialRegisterPassable, Equatable):
    """Typed Mojo 1.3 constraint joint kind mirroring JOINT_* codes."""

    case fixed
    case distance
    case hinge

    @always_inline
    def to_u32(self) -> UInt32:
        match self:
            case JointKind.fixed: return 0
            case JointKind.distance: return 1
            case JointKind.hinge: return 2

    @staticmethod
    @always_inline
    def from_u32(raw: UInt32) -> Self:
        match raw:
            case 1: return JointKind.distance
            case 2: return JointKind.hinge
            case _: return JointKind.fixed


enum PhysicsEventKind(TrivialRegisterPassable, Equatable):
    """Typed Mojo 1.3 physics event kind mirroring PHYS_EVENT_* codes."""

    case collision
    case trigger

    @always_inline
    def to_u32(self) -> UInt32:
        match self:
            case PhysicsEventKind.collision: return 1
            case PhysicsEventKind.trigger: return 2

    @staticmethod
    @always_inline
    def from_u32(raw: UInt32) -> Self:
        match raw:
            case 2: return PhysicsEventKind.trigger
            case _: return PhysicsEventKind.collision


@fieldwise_init
struct SphereShape(TrivialRegisterPassable, Equatable):
    var radius: Float32


@fieldwise_init
struct BoxShape(TrivialRegisterPassable, Equatable):
    var half_extents: Vec3f


@fieldwise_init
struct CapsuleShape(TrivialRegisterPassable, Equatable):
    var radius: Float32
    var half_height: Float32


@fieldwise_init
struct PlaneShape(TrivialRegisterPassable, Equatable):
    var normal: Vec3f


union ColliderShape(Copyable, Movable):
    """Exhaustive Mojo 1.3 sum type for rigid-body collider geometry (foundation for CCD & convex hulls)."""

    case sphere(SphereShape)
    case box(BoxShape)
    case capsule(CapsuleShape)
    case plane(PlaneShape)


def collider_shape_kind(shape: ColliderShape) -> ShapeKind:
    match shape:
        case ColliderShape.sphere(_): return ShapeKind.sphere
        case ColliderShape.box(_): return ShapeKind.box
        case ColliderShape.capsule(_): return ShapeKind.capsule
        case ColliderShape.plane(_): return ShapeKind.plane


def collider_shape_to_raw(shape: ColliderShape) -> Tuple[UInt32, Vec3f]:
    match shape:
        case ColliderShape.sphere(s):
            return (SHAPE_SPHERE, Vec3f(s.radius, s.radius, s.radius))
        case ColliderShape.box(b):
            return (SHAPE_BOX, b.half_extents)
        case ColliderShape.capsule(c):
            return (SHAPE_CAPSULE, Vec3f(c.radius, c.half_height, c.radius))
        case ColliderShape.plane(p):
            return (SHAPE_PLANE, p.normal.normalized())


def collider_shape_from_raw(kind: UInt32, half_extents: Vec3f) -> ColliderShape:
    match kind:
        case 1: return ColliderShape.box(BoxShape(half_extents))
        case 2: return ColliderShape.capsule(CapsuleShape(half_extents.x, half_extents.y))
        case 3: return ColliderShape.plane(PlaneShape(half_extents))
        case _: return ColliderShape.sphere(SphereShape(half_extents.x))


def body_kind_to_u32(kind: BodyKind) -> UInt32:
    match kind:
        case BodyKind.static: return BODY_STATIC
        case BodyKind.kinematic: return BODY_KINEMATIC
        case BodyKind.dynamic: return BODY_DYNAMIC


def body_kind_from_u32(raw: UInt32) -> BodyKind:
    match raw:
        case 1: return BodyKind.kinematic
        case 2: return BodyKind.dynamic
        case _: return BodyKind.static


def shape_kind_to_u32(kind: ShapeKind) -> UInt32:
    match kind:
        case ShapeKind.sphere: return SHAPE_SPHERE
        case ShapeKind.box: return SHAPE_BOX
        case ShapeKind.capsule: return SHAPE_CAPSULE
        case ShapeKind.plane: return SHAPE_PLANE


def shape_kind_from_u32(raw: UInt32) -> ShapeKind:
    match raw:
        case 1: return ShapeKind.box
        case 2: return ShapeKind.capsule
        case 3: return ShapeKind.plane
        case _: return ShapeKind.sphere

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


    @staticmethod
    def from_shape(
        kind: BodyKind,
        shape: ColliderShape,
        pos: Vec3f,
        mass: Float32 = 1.0,
        restitution: Float32 = 0.25,
        friction: Float32 = 0.55,
        user_entity_id: UInt64 = 0,
    ) -> Self:
        var raw = collider_shape_to_raw(shape)
        var is_dyn = kind == BodyKind.dynamic and raw[0] != SHAPE_PLANE
        return Self(
            body_kind_to_u32(kind),
            raw[0],
            pos,
            Vec3f(0.0, 0.0, 0.0),
            raw[1],
            mass if is_dyn else Float32(0.0),
            restitution,
            friction,
            Float32(0.05) if is_dyn else Float32(0.0),
            Float32(0.08) if is_dyn else Float32(0.0),
            user_entity_id,
        )

    def collider(self) -> ColliderShape:
        return collider_shape_from_raw(self.shape_kind, self.half_extents)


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


@always_inline
def _f32_finite(x: Float32) -> Bool:
    return x == x and (x - x) == Float32(0.0)


@always_inline
def _vec3_finite(v: Vec3f) -> Bool:
    return _f32_finite(v.x) and _f32_finite(v.y) and _f32_finite(v.z)


@always_inline
def _quat_valid(x: Float32, y: Float32, z: Float32, w: Float32) -> Bool:
    if not (_f32_finite(x) and _f32_finite(y) and _f32_finite(z) and _f32_finite(w)):
        return False
    var n2 = x * x + y * y + z * z + w * w
    return _f32_finite(n2) and n2 > Float32(1e-12)


def physics_body_desc_valid(desc: BodyDesc) -> Bool:
    """Validates BodyDesc enum tags, finite scalars/vectors, and shape geometry."""
    if desc.motion_type > BODY_DYNAMIC or desc.shape_kind > SHAPE_PLANE:
        return False
    if not (_vec3_finite(desc.pos) and _vec3_finite(desc.vel) and _vec3_finite(desc.half_extents)):
        return False
    if not (
        _f32_finite(desc.mass)
        and _f32_finite(desc.restitution)
        and _f32_finite(desc.friction)
        and _f32_finite(desc.linear_damping)
        and _f32_finite(desc.angular_damping)
    ):
        return False
    if desc.mass < Float32(0.0):
        return False
    if desc.motion_type == BODY_DYNAMIC and desc.shape_kind != SHAPE_PLANE and desc.mass <= Float32(0.0):
        return False
    if desc.shape_kind == SHAPE_PLANE:
        var n2 = desc.half_extents.length_sq()
        return _f32_finite(n2) and n2 > Float32(1e-12)
    if desc.shape_kind == SHAPE_SPHERE:
        return desc.half_extents.x > Float32(0.0)
    if desc.shape_kind == SHAPE_CAPSULE:
        return desc.half_extents.x > Float32(0.0) and desc.half_extents.y >= Float32(0.0)
    return (
        desc.half_extents.x > Float32(0.0)
        and desc.half_extents.y > Float32(0.0)
        and desc.half_extents.z > Float32(0.0)
    )


def verify_physics_layouts():
    comptime assert size_of[ContactManifold]() == 48, "ContactManifold must be 48 bytes"
    comptime assert size_of[RaycastHit]() == 48, "RaycastHit must be 48 bytes"
