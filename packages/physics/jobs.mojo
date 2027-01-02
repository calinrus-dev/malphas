"""Splits the loops of a step over the threads of the host.

The caller of a step runs it and gathers other threads for phases: loops with little for one thread to do
in between. The caller opens the loops one after another. Each thread has a run of neighboring blocks, the same
share in every loop, so that what it works on stays in its cache, and then takes what the others have left. They
go back to the host at the end of the phase, or before it if they would only wait for the caller. The host
lets them sleep.

A block covers the same items with any number of threads, and no block writes what another one of its
loop reads or writes, so one thread and sixteen give the same bits.
"""

from std.atomic import Atomic, Ordering
from std.sys import CompilationTarget
from std.sys.intrinsics import llvm_intrinsic
from .coloring import GroupStarts, TreeStarts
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

# Parts of the ticket: the end of the phase, the threads that share it and the number of the open loop
comptime PHASE_OVER: UInt64 = 1 << 63
comptime JOBS_SHIFT: UInt64 = 56

# A run of blocks is one word: the next block, and above it the end of the run. So a thread that comes late from the
# last loop takes a valid block of the open one, or none.
comptime RUN_END_SHIFT: UInt64 = 32
comptime RUN_NEXT: UInt64 = 0xFFFFFFFF
comptime RUN_WORDS: Int = 8  # Each run has a cache line of its own


comptime LoopBody = def(PhysicsWorld, LoopArgs, Int, Int) thin -> Int


@align(64)
struct _Line[dtype: DType]:
    """An atomic on a cache line of its own."""
    var value: Atomic[Scalar[Self.dtype]]

    def __init__(out self):
        self.value = Atomic[Scalar[Self.dtype]](Scalar[Self.dtype](0))


@align(64)
struct _Runs:
    """The blocks of the open loop that each thread starts with."""
    var words: Array[UInt64, MAX_JOBS * RUN_WORDS]

    def __init__(out self):
        self.words = Array[UInt64, MAX_JOBS * RUN_WORDS](fill=0)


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
    var tree_starts: TreeStarts
    var tree_jobs: Int  # Threads for which the trees that take part in every substep have work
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
        self.tree_starts = TreeStarts(fill=0)
        self.tree_jobs = 0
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
    var runs: _Runs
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
        self.runs = _Runs()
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
def _run_of(crew: CrewPtr, job: Int) -> Pointer[Atomic[UInt64], MutAnyOrigin]:
    return Pointer(to=crew[].runs.words[job * RUN_WORDS]).unsafe_bitcast[Atomic[UInt64]]()


@always_inline
def _take_block(crew: CrewPtr, job: Int) -> Int:
    """The next block of a run, or -1. The load leaves the line of an empty run in the caches of the others."""
    var word = _run_of(crew, job)[].load[ordering=Ordering.relaxed]()
    if (word & RUN_NEXT) >= (word >> RUN_END_SHIFT):
        return -1
    # The loop can have changed since the load. What counts is the block that this call takes.
    word = _run_of(crew, job)[].fetch_add[ordering=Ordering.acquire_release](1)
    return Int(word & RUN_NEXT) if (word & RUN_NEXT) < (word >> RUN_END_SHIFT) else -1


@always_inline
def _finish_run(crew: CrewPtr, job: Int) -> Int:
    """Works on a run until it is empty. Returns how many blocks this thread took."""
    var count = 0
    while True:
        var block = _take_block(crew, job)
        if block < 0:
            return count
        _run_block(crew, block)
        count += 1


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
    """Opens the loop, takes blocks like the others and waits for the last one. Every run is empty before, because all
    blocks of the last loop are done. The one of this thread gets a block at least, and it can finish the loop alone."""
    var blocks = (crew[].loop.count + crew[].loop.grain - 1) // crew[].loop.grain
    var jobs = crew[].jobs
    crew[].done.value.store[ordering=Ordering.relaxed](0)
    for job in range(jobs):
        var first = (job * blocks + jobs - 1) // jobs
        var end = ((job + 1) * blocks + jobs - 1) // jobs
        _run_of(crew, job)[].store[ordering=Ordering.release](UInt64(end) << RUN_END_SHIFT | UInt64(first))
    _ = crew[].ticket.value.fetch_add[ordering=Ordering.release](1)
    var own = _finish_run(crew, 0)
    for job in range(1, jobs):
        if Int(crew[].done.value.load[ordering=Ordering.acquire]()) == blocks - own:
            return
        own += _finish_run(crew, job)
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
    crew[].host.value()(Pointer(to=job).unsafe_bitcast[UInt64]()[], UInt64(Int(crew)), UInt32(crew[].jobs), UInt32(0))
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


def _help(crew: CrewPtr, worker: UInt64):
    """Works on the loops that the leader opens until the phase is over or goes on without this worker. It reports its
    blocks once it finds no more, and until then the loop stays open. Workers with the same number share a run."""
    var seen = UInt64(0)
    while True:
        var t = crew[].ticket.value.load[ordering=Ordering.acquire]()
        if worker >= t >> JOBS_SHIFT or t >= PHASE_OVER:
            return
        if t == seen:
            _pause()
            continue
        seen = t
        var jobs = Int(t >> JOBS_SHIFT)
        var count = 0
        for k in range(jobs):
            count += _finish_run(crew, (Int(worker) + k) % jobs)
        if count > 0:
            _ = crew[].done.value.fetch_add[ordering=Ordering.release](UInt32(count))


@always_inline
def jobs_worth(shared: Int, alone: Int) -> Int:
    """Threads for `shared` work with `alone` work in between, for which all but one of them spin. That may cost up to
    three times as much as what they share."""
    return 1 + 3 * shared // max(alone, 1)


def dismiss(crew: CrewPtr, jobs: Int):
    """Between two loops of a phase, sends all but `jobs` threads back to the host."""
    if crew[].gathered and jobs < crew[].jobs:
        _ = crew[].ticket.value.fetch_sub[ordering=Ordering.release](UInt64(crew[].jobs - jobs) << JOBS_SHIFT)
        crew[].jobs = jobs
