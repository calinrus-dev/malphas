"""Splits the loops of a step over the threads of the host.

The host runs one job per thread for the whole step. The first one to arrive leads: it runs the step
and opens its loops one after another, and the others take blocks of the open loop until the step is
over. A block covers the same items with any number of threads, and no block writes what another one
of its loop reads or writes, so one thread and sixteen give the same bits.
"""

from std.atomic import Atomic, Ordering
from std.sys import CompilationTarget
from std.sys.intrinsics import llvm_intrinsic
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

comptime STEP_OVER: UInt64 = 1 << 63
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


struct StepCrew:
    """The threads of one step and the loop they work on."""
    var world_address: UInt64
    var bank_address: UInt64
    var dt: Float32
    var alone: Bool
    var body: LoopBody
    var args: LoopArgs
    var count: Int
    var grain: Int
    var ticket: _Line[DType.uint64]  # STEP_OVER, blocks of the open loop << 32, next block
    var done: _Line[DType.uint32]    # Blocks that the other threads have finished
    var sum: _Line[DType.int64]      # Of what the blocks return
    var arrived: _Line[DType.uint32]

    def __init__(out self, mut world: PhysicsWorld, mut bank: PhysicsJointBank, dt: Float32, alone: Bool):
        self.world_address = UInt64(Int(Pointer(to=world)))
        self.bank_address = UInt64(Int(Pointer(to=bank)))
        self.dt = dt
        self.alone = alone
        self.body = _no_loop
        self.args = LoopArgs.of()
        self.count = 0
        self.grain = 1
        self.ticket = _Line[DType.uint64]()
        self.done = _Line[DType.uint32]()
        self.sum = _Line[DType.int64]()
        self.arrived = _Line[DType.uint32]()

    @always_inline
    def world(self) -> Pointer[PhysicsWorld, MutAnyOrigin]:
        return Pointer[PhysicsWorld, MutAnyOrigin](unsafe_from_address=Int(self.world_address))

    @always_inline
    def bank(self) -> Pointer[PhysicsJointBank, MutAnyOrigin]:
        return Pointer[PhysicsJointBank, MutAnyOrigin](unsafe_from_address=Int(self.bank_address))


comptime CrewPtr = Pointer[StepCrew, MutAnyOrigin]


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
    var begin = block * crew[].grain
    var n = crew[].body(crew[].world()[], crew[].args, begin, min(begin + crew[].grain, crew[].count))
    if n != 0:
        _ = crew[].sum.value.fetch_add[ordering=Ordering.relaxed](Int64(n))


def run_loop[body: LoopBody](crew: CrewPtr, world: PhysicsWorld, count: Int, grain: Int, args: LoopArgs) -> Int:
    """Calls `body` for blocks of `grain` items and returns the sum of the results.

    The helpers read the world through `crew`, so a body reads no field of the struct that the step
    has changed: the leader may not have stored it yet.
    """
    var blocks = (count + grain - 1) // grain
    if crew[].alone or blocks < 2:
        return body(world, args, 0, count)
    crew[].body = body
    crew[].args = args
    crew[].count = count
    crew[].grain = grain
    crew[].sum.value.store[ordering=Ordering.relaxed](0)
    crew[].done.value.store[ordering=Ordering.relaxed](0)
    crew[].ticket.value.store[ordering=Ordering.release](UInt64(blocks) << 32)
    var own = 0
    while True:
        var block = Int(crew[].ticket.value.fetch_add[ordering=Ordering.acquire_release](1) & NEXT_BLOCK)
        if block >= blocks:
            break
        _run_block(crew, block)
        own += 1
    while Int(crew[].done.value.load[ordering=Ordering.acquire]()) != blocks - own:
        _pause()
    return Int(crew[].sum.value.load[ordering=Ordering.relaxed]())


@always_inline
def block_end(crew: CrewPtr, count: Int) -> Int:
    """Where the blocks after the first one end in a loop over `count` items: a thread on its own takes
    the whole loop as one block."""
    return 0 if crew[].alone else count


def run_crew(crew: CrewPtr, host: DispatchJobsFn, job: JobFn, jobs: Int):
    """Has the host call `job` with the address of the crew for each of `jobs` items. Returns when all are done.

    Takes a pointer because the crew lies on the stack of the caller. Mojo 1.3 marks a call that gets the address
    only as a number `tail call`, and LLVM trusts such a call not to touch that stack: at -O3 the jobs would find a
    crew that its constructor never filled, and the caller would not see what they changed in it.
    """
    var function = job
    host(Pointer(to=function).unsafe_bitcast[UInt64]()[], UInt64(Int(crew)), UInt32(jobs), UInt32(1))


@always_inline
def leads(crew: CrewPtr) -> Bool:
    """True for the first thread that asks."""
    return crew[].arrived.value.fetch_add[ordering=Ordering.acquire_release](1) == 0


def end_step(crew: CrewPtr):
    crew[].ticket.value.store[ordering=Ordering.release](STEP_OVER)


def help_step(crew: CrewPtr):
    """Works on the loops the leader opens until it ends the step."""
    while True:
        var t = crew[].ticket.value.load[ordering=Ordering.acquire]()
        if t >= STEP_OVER:
            return
        if (t & NEXT_BLOCK) >= (t >> 32):
            _pause()
            continue
        # The loop can have changed since the load. What counts is the block that this call takes.
        t = crew[].ticket.value.fetch_add[ordering=Ordering.acquire_release](1)
        if t < STEP_OVER and (t & NEXT_BLOCK) < (t >> 32):
            _run_block(crew, Int(t & NEXT_BLOCK))
            _ = crew[].done.value.fetch_add[ordering=Ordering.release](1)
