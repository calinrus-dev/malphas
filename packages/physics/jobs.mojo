"""Splits the loops of a step over the threads of the host.

The caller of a step runs it and gathers other threads for phases: loops with little for one thread to do
in between. The caller opens the loops one after another, and the others take blocks of the open one. They
go back to the host at the end of the phase, or before it if they would only wait for the caller. The host
lets them sleep.

A block covers the same items with any number of threads, and no block writes what another one of its
loop reads or writes, so one thread and sixteen give the same bits.
"""

from std.atomic import Atomic, Ordering
from std.sys import CompilationTarget
from std.sys.intrinsics import llvm_intrinsic
from .coloring import GroupStarts
from .joint_bank import PhysicsJointBank
from .types import LoopArgs
from .world import PhysicsWorld

comptime DispatchJobsFn = def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None
comptime JobFn = def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None

comptime MAX_JOBS: Int = 16
comptime PATCHES_PER_JOB: Int = 32   # About 50 us of work, what it takes a sleeping thread to join
comptime BODIES_PER_JOB: Int = 512
comptime JOINTS_PER_JOB: Int = 16

# Items of one block, 1 to 10 us of work
comptime BODY_GRAIN: Int = 8   # Tiles of eight bodies
comptime PAIR_GRAIN: Int = 32
comptime PATCH_GRAIN: Int = 32
comptime TILE_GRAIN: Int = 4   # Even, because contact tiles are solved in twos

# Parts of the ticket: the end of the phase, the threads that share it, the blocks of the open loop and the next one
comptime PHASE_OVER: UInt64 = 1 << 63
comptime JOBS_SHIFT: UInt64 = 56
comptime BLOCKS_SHIFT: UInt64 = 32
comptime BLOCKS_MASK: UInt64 = 0xFFFFFF
comptime NEXT_BLOCK: UInt64 = 0xFFFFFFFF


comptime LoopBody = def(PhysicsWorld, LoopArgs, Int, Int) thin -> Int


@align(64)
struct _Line[dtype: DType]:
    """An atomic on a cache line of its own."""
    var value: Atomic[Scalar[Self.dtype]]

    def __init__(out self):
        self.value = Atomic[Scalar[Self.dtype]](Scalar[Self.dtype](0))


def _no_loop(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    return 0


@align(64)
struct _OpenLoop:
    """The loop that threads share, on a cache line of its own."""
    var body: LoopBody
    var args: LoopArgs
    var count: Int
    var grain: Int

    def __init__(out self):
        self.body = _no_loop
        self.args = LoopArgs.of()
        self.count = 0
        self.grain = 1


struct StepPlan:
    """Where a step is, and what its stages leave to the next ones."""
    var stage: Int  # See solver.mojo
    var dt: Float32
    var substeps: Int
    var h: Float32  # Length of a substep
    var jobs: Int  # Threads that have something to do in the next stages
    var moving: Int  # Bodies
    var pairs: Int
    var wake_passes: Int
    var patches: Int
    var starts: GroupStarts
    var joined: Bool  # One thread has joints to solve in every substep
    var contact_end: Int  # `block_end` of `store_patches`

    def __init__(out self):
        self.stage = 0
        self.dt = 0.0
        self.substeps = 0
        self.h = 0.0
        self.jobs = 0
        self.moving = 0
        self.pairs = 0
        self.wake_passes = 0
        self.patches = 0
        self.starts = GroupStarts(fill=0)
        self.joined = False
        self.contact_end = 0


struct StepCrew:
    """A step, the threads it has gathered and the loop they work on."""
    var world_address: UInt64
    var bank_address: UInt64
    var host: Optional[DispatchJobsFn]
    var plan: StepPlan
    var gathered: Bool  # The threads of the host are in a phase
    var jobs: Int  # How many of them share its loops
    var split: Bool  # The last loop ran in blocks
    var loop: _OpenLoop
    var ticket: _Line[DType.uint64]
    var done: _Line[DType.uint32]    # Blocks that the other threads have finished
    var sum: _Line[DType.int64]      # Of what the blocks return

    def __init__(out self, mut world: PhysicsWorld, mut bank: PhysicsJointBank, host: Optional[DispatchJobsFn]):
        self.world_address = UInt64(Int(Pointer(to=world)))
        self.bank_address = UInt64(Int(Pointer(to=bank)))
        self.host = host
        self.plan = StepPlan()
        self.gathered = False
        self.jobs = 0
        self.split = False
        self.loop = _OpenLoop()
        self.ticket = _Line[DType.uint64]()
        self.done = _Line[DType.uint32]()
        self.sum = _Line[DType.int64]()

    @always_inline
    def world(self) -> Pointer[PhysicsWorld, MutAnyOrigin]:
        return Pointer[PhysicsWorld, MutAnyOrigin](unsafe_from_address=Int(self.world_address))

    @always_inline
    def bank(self) -> Pointer[PhysicsJointBank, MutAnyOrigin]:
        return Pointer[PhysicsJointBank, MutAnyOrigin](unsafe_from_address=Int(self.bank_address))


comptime CrewPtr = Pointer[StepCrew, MutAnyOrigin]
comptime Phase = def(CrewPtr) thin -> None


@always_inline
def _pause():
    """Tells the core that this thread waits for another one."""
    comptime if CompilationTarget.is_x86():
        llvm_intrinsic["llvm.x86.sse2.pause", NoneType]()
    elif CompilationTarget.has_neon():
        llvm_intrinsic["llvm.aarch64.hint", NoneType](Int32(1))


@always_inline
def flush_subnormals() -> UInt64:
    """Makes numbers below 1e-38 count as zero in this thread and returns the mode it had. The cores of a PC take over a
    hundred cycles for each operation with one, and the speeds of boxes that land flat fade through them."""
    comptime if CompilationTarget.is_x86():
        var mode = UInt32(0)
        llvm_intrinsic["llvm.x86.sse.stmxcsr", NoneType](Pointer(to=mode))
        set_float_mode(UInt64(mode | 0x8040))
        return UInt64(mode)
    elif CompilationTarget.has_neon():
        var mode = llvm_intrinsic["llvm.aarch64.get.fpcr", UInt64]()
        set_float_mode(mode | (1 << 24))
        return mode
    else:
        return 0


@always_inline
def set_float_mode(mode: UInt64):
    """Restores what `flush_subnormals` returned."""
    comptime if CompilationTarget.is_x86():
        var bits = UInt32(mode)
        llvm_intrinsic["llvm.x86.sse.ldmxcsr", NoneType](Pointer(to=bits))
        _ = bits
    elif CompilationTarget.has_neon():
        llvm_intrinsic["llvm.aarch64.set.fpcr", NoneType](mode)


@always_inline
def _run_block(crew: CrewPtr, block: Int):
    ref loop = crew[].loop
    var begin = block * loop.grain
    var n = loop.body(crew[].world()[], loop.args, begin, min(begin + loop.grain, loop.count))
    if n != 0:
        _ = crew[].sum.value.fetch_add[ordering=Ordering.relaxed](Int64(n))


@always_inline
def can_share(crew: CrewPtr, jobs: Int) -> Bool:
    """Whether a loop with work for `jobs` threads gets more than one."""
    return crew[].jobs > 1 if crew[].gathered else jobs > 1 and Bool(crew[].host)


def run_loop[body: LoopBody](
    crew: CrewPtr, world: PhysicsWorld, count: Int, grain: Int, args: LoopArgs, jobs: Int = 1
) -> Int:
    """Calls `body` for blocks of `grain` items and returns the sum of the results. Outside a phase it gathers up to
    `jobs` threads for this loop.

    The helpers read the world through `crew`, so a body reads no field of the struct that the step
    has changed: the leader may not have stored it yet.
    """
    if count <= grain:
        return body(world, args, 0, count)
    crew[].split = can_share(crew, jobs)
    if not crew[].split:
        return body(world, args, 0, count)
    crew[].loop.body = body
    crew[].loop.args = args
    crew[].loop.count = count
    crew[].loop.grain = grain
    crew[].sum.value.store[ordering=Ordering.relaxed](0)
    gather[_share_loop](crew, jobs)
    return Int(crew[].sum.value.load[ordering=Ordering.relaxed]())


def _share_loop(crew: CrewPtr):
    """Opens the loop, takes blocks like the others and waits for the last one."""
    var blocks = (crew[].loop.count + crew[].loop.grain - 1) // crew[].loop.grain
    crew[].done.value.store[ordering=Ordering.relaxed](0)
    crew[].ticket.value.store[ordering=Ordering.release](UInt64(crew[].jobs) << JOBS_SHIFT | UInt64(blocks) << BLOCKS_SHIFT)
    var own = 0
    while True:
        var block = Int(crew[].ticket.value.fetch_add[ordering=Ordering.acquire_release](1) & NEXT_BLOCK)
        if block >= blocks:
            break
        _run_block(crew, block)
        own += 1
    while Int(crew[].done.value.load[ordering=Ordering.acquire]()) != blocks - own:
        _pause()


@always_inline
def block_end(crew: CrewPtr, count: Int) -> Int:
    """Where the blocks after the first one end in the last loop, which had `count` items: a thread on its own takes
    the whole loop as one block."""
    return count if crew[].split else 0


def gather[phase: Phase](crew: CrewPtr, jobs: Int):
    """Has up to `jobs` threads share the loops that `phase` runs, and returns when they are back at the host. Within
    a phase, or without work for two, it is a plain call.

    Code that gathers takes the world and the bank from `crew`, like `phase`. Mojo keeps a `mut` argument in
    registers, where the other threads do not see what the step has changed in it. The crew comes as a pointer because
    Mojo 1.3 marks a call that gets the address of a local only as a number `tail call`, and LLVM trusts such a call
    not to touch the stack: at -O3 the threads would find a crew that its constructor never filled.
    """
    if crew[].gathered or jobs < 2 or not crew[].host:
        phase(crew)
        return
    crew[].gathered = True
    crew[].jobs = min(jobs, MAX_JOBS)
    crew[].ticket.value.store[ordering=Ordering.relaxed](UInt64(crew[].jobs) << JOBS_SHIFT)
    var job: JobFn = _join[phase]
    crew[].host.value()(Pointer(to=job).unsafe_bitcast[UInt64]()[], UInt64(Int(crew)), UInt32(MAX_JOBS), UInt32(0))
    crew[].gathered = False


def _join[phase: Phase](address: UInt64, begin: UInt32, end: UInt32, worker: UInt32) abi("C"):
    """What the host calls for every share of the items. The call with the first item leads. The job pool gives that one
    to the caller, which has the world in its caches and need not wake up."""
    var crew = CrewPtr(unsafe_from_address=Int(address))
    var mode = flush_subnormals()
    if begin == 0 and end > 0:
        phase(crew)
        crew[].ticket.value.store[ordering=Ordering.release](PHASE_OVER)
    elif end > begin:
        _help(crew, UInt64(worker))
    set_float_mode(mode)


@always_inline
def _has_block(ticket: UInt64) -> Bool:
    return ticket < PHASE_OVER and (ticket & NEXT_BLOCK) < ((ticket >> BLOCKS_SHIFT) & BLOCKS_MASK)


def _help(crew: CrewPtr, worker: UInt64):
    """Works on the loops that the leader opens until the phase is over or goes on without this worker."""
    while True:
        var t = crew[].ticket.value.load[ordering=Ordering.acquire]()
        if worker >= t >> JOBS_SHIFT or t >= PHASE_OVER:
            return
        if not _has_block(t):
            _pause()
            continue
        # The loop can have changed since the load. What counts is the block that this call takes.
        t = crew[].ticket.value.fetch_add[ordering=Ordering.acquire_release](1)
        if _has_block(t):
            _run_block(crew, Int(t & NEXT_BLOCK))
            _ = crew[].done.value.fetch_add[ordering=Ordering.release](1)


@always_inline
def jobs_worth(shared: Int, alone: Int) -> Int:
    """Threads for `shared` work with `alone` work in between, for which all but one of them spin. That may cost up to
    three times as much as what they share."""
    return 1 + 3 * shared // max(alone, 1)


def dismiss(crew: CrewPtr, jobs: Int):
    """Between two loops of a phase, sends all but `jobs` threads back to the host."""
    if crew[].gathered and jobs < crew[].jobs:
        crew[].jobs = jobs
        crew[].ticket.value.store[ordering=Ordering.release](UInt64(jobs) << JOBS_SHIFT)
