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
comptime SHAPE_HULL: UInt32 = 4      # Only through `physics_spawn_hull`
comptime SHAPE_MESH: UInt32 = 5      # Only through `physics_spawn_mesh`

comptime HULL_VERTICES: Int = 64     # At most. A richer cloud keeps the points that stand out most

# Largest |position| component and half extent accepted at spawn.
comptime BODY_COORD_LIMIT: Float32 = 1e6
# Smallest radius of a sphere or capsule and half extent of a box accepted at spawn: 0.1 mm.
comptime BODY_SIZE_MIN: Float32 = 1e-4
# Largest velocity component a step starts with, in m/s and rad/s.
comptime BODY_SPEED_LIMIT: Float32 = 1e6
# Largest mass accepted at spawn, in kg. At BODY_SPEED_LIMIT the square of its momentum is finite.
comptime BODY_MASS_LIMIT: Float32 = 1e12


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
    """A hull or a mesh gives the box around it."""
    match kind:
        case 4: return ColliderShape.box(BoxShape(half_extents))
        case 5: return ColliderShape.box(BoxShape(half_extents))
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
comptime ALL_LAYERS: UInt32 = 0xFFFFFFFF
comptime BODY_FLAG_JOINED: UInt32 = 1 << 7  # Held by a joint. Set by each step

comptime INVALID_BODY: UInt64 = 0xFFFFFFFFFFFFFFFF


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
struct PhysicsEvent(Copyable, Movable, TrivialRegisterPassable):
    """64-byte (1 cache line) collision or trigger event record ready for ECS consumption."""
    var kind: UInt32
    var began: UInt32  # 1 on a collision whose bodies did not touch in the step before
    var entity_a: UInt64
    var entity_b: UInt64
    var point_x: Float32
    var point_y: Float32
    var point_z: Float32
    var normal_x: Float32
    var normal_y: Float32
    var normal_z: Float32
    var impulse: Float32
    var penetration: Float32
    var body_a_idx: UInt32
    var body_b_idx: UInt32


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
    var ccd_hits: UInt32       # Bodies stopped at a time of impact in the last step
    var dropped_pairs: UInt32  # Pairs lost to a full array; nonzero means the world is too small

    @staticmethod
    @always_inline
    def zero() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0)


@always_inline
def _f32_finite(x: Float32) -> Bool:
    return x == x and (x - x) == Float32(0.0)


@always_inline
def _vec3_finite(v: Vec3f) -> Bool:
    return _f32_finite(v.x) and _f32_finite(v.y) and _f32_finite(v.z)


@always_inline
def _vec3_within(v: Vec3f, limit: Float32) -> Bool:
    return abs(v.x) <= limit and abs(v.y) <= limit and abs(v.z) <= limit


@always_inline
def _quat_valid(x: Float32, y: Float32, z: Float32, w: Float32) -> Bool:
    if not (_f32_finite(x) and _f32_finite(y) and _f32_finite(z) and _f32_finite(w)):
        return False
    var n2 = x * x + y * y + z * z + w * w
    return _f32_finite(n2) and n2 > Float32(1e-12)


def physics_body_desc_valid(desc: BodyDesc) -> Bool:
    """Validates BodyDesc enum tags, finite scalars/vectors, coordinate limits, and shape geometry."""
    if desc.motion_type > BODY_DYNAMIC or desc.shape_kind > SHAPE_PLANE:
        return False
    if not (_vec3_finite(desc.vel) and _vec3_finite(desc.half_extents) and _vec3_within(desc.pos, BODY_COORD_LIMIT)):
        return False
    if not (
        _f32_finite(desc.mass)
        and _f32_finite(desc.restitution)
        and _f32_finite(desc.friction)
        and _f32_finite(desc.linear_damping)
        and _f32_finite(desc.angular_damping)
    ):
        return False
    if desc.mass < Float32(0.0) or desc.mass > BODY_MASS_LIMIT:
        return False
    if desc.motion_type == BODY_DYNAMIC and desc.shape_kind != SHAPE_PLANE and desc.mass <= Float32(0.0):
        return False
    if desc.shape_kind == SHAPE_PLANE:
        var n2 = desc.half_extents.length_sq()
        return _f32_finite(n2) and n2 > Float32(1e-12)
    if not _vec3_within(desc.half_extents, BODY_COORD_LIMIT):
        return False
    if desc.shape_kind == SHAPE_SPHERE:
        return desc.half_extents.x >= BODY_SIZE_MIN
    if desc.shape_kind == SHAPE_CAPSULE:
        return desc.half_extents.x >= BODY_SIZE_MIN and desc.half_extents.y >= Float32(0.0)
    return min(desc.half_extents.x, min(desc.half_extents.y, desc.half_extents.z)) >= BODY_SIZE_MIN


@fieldwise_init
struct LoopArgs(TrivialRegisterPassable):
    """What a loop body needs besides the world."""
    var h: Float32
    var first: Int  # Tile, or pair, of item 0, or the number of substeps
    var at: Int     # Patch slot of item 0, a time of the impacts, or the address of the joints
    var mask: Int   # Of the pair table

    @staticmethod
    @always_inline
    def of(h: Float32 = 0.0, first: Int = 0, at: Int = 0) -> Self:
        return Self(h, first, at, 0)


def verify_physics_layouts():
    comptime assert size_of[ContactManifold]() == 48, "ContactManifold must be 48 bytes"
    comptime assert size_of[RaycastHit]() == 48, "RaycastHit must be 48 bytes"
    comptime assert size_of[PhysicsEvent]() == 64, "PhysicsEvent must be 64 bytes"
