"""Freestanding C11 ABI facade for standalone `malphas_nav`. Objects live in caller buffers and nothing allocates."""
from std.math import isfinite
from std.memory import OpaquePointer
from std.sys import size_of
from math import Vec2f, Vec3f
from nav import (
    NAV_MAX_SIDE, NavAgentShape, NavCrowd, NavGrid, NavNode, NavPath, NavScratch,
    nav_crowd_step, nav_crowd_storage, nav_find_path,
)

comptime MNAV_ABI_VERSION: UInt32 = 1
comptime MNAV_OK: Int32 = 0
comptime MNAV_ERR_INVALID_ARGUMENT: Int32 = -1
comptime MNAV_ERR_CAPACITY: Int32 = -3
comptime MNAV_ERR_NOT_BUILT: Int32 = -30
comptime COORD_LIMIT: Float32 = 1e6

comptime Handle = Optional[OpaquePointer[MutUntrackedOrigin]]
comptime In[T: AnyType] = Optional[Pointer[T, ImmAnyOrigin]]
comptime Out[T: AnyType] = Optional[Pointer[T, MutUntrackedOrigin]]
comptime CrowdHandle = NavCrowd[MutUntrackedOrigin, MutUntrackedOrigin, MutUntrackedOrigin]


@fieldwise_init
struct MnavCrowdViewC(TrivialRegisterPassable):
    var pos_xz: UInt64; var vel_xz: UInt64; var path_count: UInt64; var path_cursor: UInt64
    var count: UInt32; var max_agents: UInt32


@fieldwise_init
struct GridHandle(Movable):
    """The grid and search memory behind one `MnavGrid*`."""
    var grid: NavGrid[MutUntrackedOrigin]; var scratch: NavScratch[MutUntrackedOrigin]; var built: Bool


def align64(n: Int) -> Int:
    return (n + 63) & ~63


comptime GRID_HEAD: Int = align64(size_of[GridHandle]())
comptime CROWD_HEAD: Int = align64(size_of[CrowdHandle]())


def at[T: AnyType](handle: Handle) -> Pointer[T, MutUntrackedOrigin]:
    return Pointer[T, MutUntrackedOrigin](unsafe_from_address=Int(handle.value()))


def items[T: AnyType](address: Int, count: Int) -> Span[T, MutUntrackedOrigin]:
    return Span[T, MutUntrackedOrigin](
        unsafe_ptr=Pointer[T, MutUntrackedOrigin](unsafe_from_address=address), length=count
    )


def finite(p: In[Vec3f]) -> Bool:
    """False for a null pointer too."""
    return Bool(p) and isfinite(p.value()[].x) and isfinite(p.value()[].y) and isfinite(p.value()[].z)


def status_code(path: NavPath) -> Int32:
    match path.status:
        case .found: return 0
        case .truncated: return 1
        case .unreachable: return 2
        case .start_blocked: return 3
        case .goal_blocked: return 4


@export("mnav_abi_version")
def mnav_abi_version() abi("C") -> UInt32:
    comptime assert size_of[Vec3f]() == 12 and size_of[Vec2f]() == 8 and size_of[NavNode]() == 32
    comptime assert size_of[NavAgentShape]() == 12 and size_of[MnavCrowdViewC]() == 40
    return MNAV_ABI_VERSION


@export("mnav_grid_required_bytes")
def mnav_grid_required_bytes(cols: UInt32, rows: UInt32) abi("C") -> UInt64:
    if cols < 1 or rows < 1 or cols > UInt32(NAV_MAX_SIDE) or rows > UInt32(NAV_MAX_SIDE):
        return 0
    var cells = Int(cols) * Int(rows)
    # One extra alignment unit covers a buffer at any address.
    return UInt64(GRID_HEAD + align64(cells * 4) + cells * size_of[NavNode]() + 64)


@export("mnav_grid_create")
def mnav_grid_create(
    cols: UInt32, rows: UInt32, min_corner: In[Vec3f], cell_size: Float32, buf: Handle, buf_bytes: UInt64
) abi("C") -> Handle:
    var need = mnav_grid_required_bytes(cols, rows)
    if not finite(min_corner) or not buf or need == 0 or buf_bytes < need:
        return None
    var c = min_corner.value()[]
    var far = max(abs(c.x), abs(c.z), abs(c.x + Float32(cols) * cell_size), abs(c.z + Float32(rows) * cell_size))
    # Cells under four float steps can round their center into the next cell, where a path would stall.
    if not far <= min(COORD_LIMIT, cell_size * Float32(1 << 21)):
        return None
    var made = OpaquePointer[MutUntrackedOrigin](unsafe_from_address=align64(Int(buf.value())))
    var count = Int(cols) * Int(rows)
    var cells = Int(made) + GRID_HEAD
    var scratch = NavScratch(items[NavNode](cells + align64(count * 4), count))
    try:
        var grid = NavGrid(items[UInt32](cells, count), Int(cols), Int(rows), c, cell_size)
        at[GridHandle](made)[] = GridHandle(grid^, scratch^, False)
    except:
        return None
    return made


@export("mnav_grid_block_aabb")
def mnav_grid_block_aabb(grid: Handle, lo: In[Vec3f], hi: In[Vec3f], agent: In[NavAgentShape]) abi("C") -> Int32:
    if not grid or not agent or not finite(lo) or not finite(hi):
        return MNAV_ERR_INVALID_ARGUMENT
    var a, b = lo.value()[], hi.value()[]
    var shape = agent.value()[]
    var valid = min(shape.radius, shape.step_height) >= 0.0 and shape.height > 0.0
    if not valid or not isfinite(shape.radius + shape.height + shape.step_height) or a.x > b.x or a.y > b.y or a.z > b.z:
        return MNAV_ERR_INVALID_ARGUMENT
    at[GridHandle](grid)[].grid.block_aabb(a, b, shape)
    at[GridHandle](grid)[].built = False
    return MNAV_OK


@export("mnav_grid_build")
def mnav_grid_build(grid: Handle) abi("C") -> Int32:
    if not grid:
        return MNAV_ERR_INVALID_ARGUMENT
    at[GridHandle](grid)[].grid.build()
    at[GridHandle](grid)[].built = True
    return MNAV_OK


@export("mnav_grid_cells")
def mnav_grid_cells(grid: Handle) abi("C") -> Out[UInt32]:
    return at[GridHandle](grid)[].grid.cells.unsafe_ptr() if grid else None


@export("mnav_find_path")
def mnav_find_path(
    grid: Handle, start: In[Vec3f], goal: In[Vec3f], out_points: Out[Vec3f], max_points: UInt32, out_count: Out[UInt32]
) abi("C") -> Int32:
    if not grid or not finite(start) or not finite(goal) or not out_points or not out_count:
        return MNAV_ERR_INVALID_ARGUMENT
    ref h = at[GridHandle](grid)[]
    if not h.built:
        return MNAV_ERR_NOT_BUILT
    try:
        var points = items[Vec3f](Int(out_points.value()), Int(max_points))
        var path = nav_find_path(h.grid, h.scratch, start.value()[], goal.value()[], points)
        out_count.value()[] = UInt32(path.count)
        return status_code(path)
    except:
        return MNAV_ERR_CAPACITY


@export("mnav_crowd_required_bytes")
def mnav_crowd_required_bytes(max_agents: UInt32, path_points: UInt32) abi("C") -> UInt64:
    if max_agents < 1 or path_points < 1 or max_agents > 1 << 20 or path_points > 1 << 16:
        return 0
    var pairs, ints = nav_crowd_storage(Int(max_agents))
    return UInt64(CROWD_HEAD + align64(pairs * 8) + align64(ints * 4) + Int(max_agents) * Int(path_points) * 12 + 64)


@export("mnav_crowd_create")
def mnav_crowd_create(
    max_agents: UInt32, path_points: UInt32, neighbor_range: Float32, horizon: Float32, buf: Handle, buf_bytes: UInt64
) abi("C") -> Handle:
    var need = mnav_crowd_required_bytes(max_agents, path_points)
    if not buf or need == 0 or buf_bytes < need or not max(neighbor_range, horizon) <= 1000.0:
        return None
    var made = OpaquePointer[MutUntrackedOrigin](unsafe_from_address=align64(Int(buf.value())))
    var pairs, ints = nav_crowd_storage(Int(max_agents))
    var ints_at = Int(made) + CROWD_HEAD + align64(pairs * 8)
    var points = items[Vec3f](ints_at + align64(ints * 4), Int(max_agents) * Int(path_points))
    try:
        at[CrowdHandle](made)[] = NavCrowd(
            items[Vec2f](Int(made) + CROWD_HEAD, pairs), items[Int32](ints_at, ints), points, Int(max_agents), neighbor_range, horizon
        )
    except:
        return None
    return made


@export("mnav_crowd_add")
def mnav_crowd_add(crowd: Handle, pos: In[Vec3f], radius: Float32, max_speed: Float32) abi("C") -> Int32:
    if not crowd or not finite(pos) or not max(abs(pos.value()[].x), abs(pos.value()[].z)) <= COORD_LIMIT:
        return MNAV_ERR_INVALID_ARGUMENT
    ref c = at[CrowdHandle](crowd)[]
    if not (radius > 0.0 and 2.0 * radius <= c.neighbor_range and max_speed > 0.0 and max_speed <= 1000.0):
        return MNAV_ERR_INVALID_ARGUMENT
    try:
        return Int32(c.add(pos.value()[], radius, max_speed))
    except:
        return MNAV_ERR_CAPACITY


@export("mnav_crowd_set_goal")
def mnav_crowd_set_goal(crowd: Handle, grid: Handle, agent: UInt32, goal: In[Vec3f]) abi("C") -> Int32:
    if not crowd or not grid or not finite(goal) or Int(agent) >= at[CrowdHandle](crowd)[].count:
        return MNAV_ERR_INVALID_ARGUMENT
    ref c = at[CrowdHandle](crowd)[]
    ref h = at[GridHandle](grid)[]
    if not h.built:
        return MNAV_ERR_NOT_BUILT
    var here = c.pos[Int(agent)]
    try:
        var path = nav_find_path(h.grid, h.scratch, Vec3f(here.x, 0.0, here.y), goal.value()[], c.path_storage(Int(agent)))
        c.follow(Int(agent), path.count)
        return status_code(path)
    except:
        return MNAV_ERR_CAPACITY


@export("mnav_crowd_step")
def mnav_crowd_step(crowd: Handle, grid: Handle, dt_seconds: Float32) abi("C") -> Int32:
    if not crowd or not grid or not (dt_seconds >= 1e-4 and dt_seconds <= 1.0):
        return MNAV_ERR_INVALID_ARGUMENT
    if not at[GridHandle](grid)[].built:
        return MNAV_ERR_NOT_BUILT
    nav_crowd_step(at[CrowdHandle](crowd)[], at[GridHandle](grid)[].grid, dt_seconds)
    return MNAV_OK


@export("mnav_crowd_view")
def mnav_crowd_view(crowd: Handle, out_view: Out[MnavCrowdViewC]) abi("C") -> Int32:
    if not crowd or not out_view:
        return MNAV_ERR_INVALID_ARGUMENT
    ref c = at[CrowdHandle](crowd)[]
    out_view.value()[] = MnavCrowdViewC(
        UInt64(Int(c.pos.unsafe_ptr())), UInt64(Int(c.vel.unsafe_ptr())), UInt64(Int(c.path_count.unsafe_ptr())),
        UInt64(Int(c.path_cursor.unsafe_ptr())), UInt32(c.count), UInt32(len(c.pos)),
    )
    return MNAV_OK
