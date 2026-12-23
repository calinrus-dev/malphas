"""Support for `test_ecs_differential.mojo`: canary allocator, components, typed dispatch and storage invariants."""
from std.ffi import external_call
from ecs import *
from ecs.archetype import MAX_DEPTH_LEVELS, entity_index, entity_generation
from ecs.slab import slab_header, slab_col_entity_ids, slab_bytes_for_exact_blobs, cold_slab_bytes_for_layout
from ecs.world_core import EcsWorld

# ---------------------------------------------------------------- allocator with canaries
comptime STAT: Int = 0x6A0000000000
comptime PAD: Int = 64

def stat() -> Pointer[Int64, MutUntrackedOrigin]:
    return Pointer[Int64, MutUntrackedOrigin](unsafe_from_address=STAT)

def stat_init():
    # PROT_READ|WRITE, MAP_PRIVATE|ANON|FIXED
    _ = external_call["mmap", Int](STAT, 4096, Int32(3), Int32(0x32), Int32(-1), Int(0))

def f_alloc(size: UInt64, align: UInt32) abi("C") -> Optional[PagePtr]:
    var s = (Int(size) + 63) & ~63
    var p = external_call["aligned_alloc", Int](64, s + 2 * PAD)
    if p == 0: return None
    _ = external_call["memset", Int](p, Int32(0xC5), s + 2 * PAD)
    Pointer[Int64, MutUntrackedOrigin](unsafe_from_address=p)[] = Int64(size)
    stat()[unsafe_offset=0] += 1
    stat()[unsafe_offset=1] += Int64(size)
    return PagePtr(unsafe_from_address=p + PAD)

def f_free(ptr: PagePtr, size: UInt64) abi("C"):
    var p = Int(ptr) - PAD
    var s = (Int(size) + 63) & ~63
    if Pointer[Int64, MutUntrackedOrigin](unsafe_from_address=p)[] != Int64(size):
        stat()[unsafe_offset=2] += 1      # size mismatch
    var b = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=p)
    for i in range(8, PAD):
        if b[unsafe_offset=i] != 0xC5: stat()[unsafe_offset=3] += 1
    for i in range(PAD):
        if b[unsafe_offset=PAD + s + i] != 0xC5: stat()[unsafe_offset=3] += 1
    stat()[unsafe_offset=0] -= 1
    stat()[unsafe_offset=1] -= Int64(size)
    _ = external_call["memset", Int](p, Int32(0xDD), s + 2 * PAD)
    external_call["free", NoneType](p)

# ---------------------------------------------------------------- components
@fieldwise_init
struct CA(TrivialRegisterPassable):
    var x: Float32
@fieldwise_init
struct CB(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32
@fieldwise_init
struct CC(TrivialRegisterPassable):
    var a: UInt8
    var b: Float64
    var c: UInt16
    var d: Int32
@fieldwise_init
struct CD(TrivialRegisterPassable):
    var a: UInt64
    var b: Float64
@fieldwise_init
struct CE(TrivialRegisterPassable):
    var v: SIMD[DType.uint32, 16]
    var a: UInt32
    var b: UInt32
@fieldwise_init
struct CF(TrivialRegisterPassable):
    var id: UInt64
    var s: Float32
@fieldwise_init
struct CG(TrivialRegisterPassable):
    var v: UInt32
    var w: Float32
@fieldwise_init
struct T0(TrivialRegisterPassable):
    pass
@fieldwise_init
struct T1(TrivialRegisterPassable):
    pass
@fieldwise_init
struct CW(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32
struct R0: pass
struct R1: pass
struct R2: pass
@fieldwise_init
struct Ev(TrivialRegisterPassable):
    var n: UInt64

comptime NC: Int = 10
def mA(s: UInt32) -> CA: return CA(Float32(Int(s)))
def mB(s: UInt32) -> CB: return CB(Float32(Int(s)), Float32(Int(s) * 2), Float32(Int(s) * 3))
def mC(s: UInt32) -> CC: return CC(UInt8(s & 0xFF), Float64(Int(s)) * 0.5, UInt16(s & 0xFFFF), Int32(Int(s)) * -3)
def mD(s: UInt32) -> CD: return CD(UInt64(s) * 0x100000001, Float64(Int(s)) * 0.25)
def mE(s: UInt32) -> CE: return CE(SIMD[DType.uint32, 16](s), s * 7, s * 11)
def mF(s: UInt32) -> Cold[CF]: return Cold(CF(UInt64(s) * 3, Float32(Int(s))))
def mG(s: UInt32) -> Sparse[CG]: return Sparse(CG(s * 5, Float32(Int(s))))
def mW(s: UInt32) -> CW: return CW(Float32(Int(s)), 0, 0)
def eA(v: CA, s: UInt32) -> Bool: return v.x == mA(s).x
def eB(v: CB, s: UInt32) -> Bool:
    var m = mB(s)
    return v.x == m.x and v.y == m.y and v.z == m.z
def eC(v: CC, s: UInt32) -> Bool:
    var m = mC(s)
    return v.a == m.a and v.b == m.b and v.c == m.c and v.d == m.d
def eD(v: CD, s: UInt32) -> Bool:
    var m = mD(s)
    return v.a == m.a and v.b == m.b
def eE(v: CE, s: UInt32) -> Bool:
    var m = mE(s)
    return v.v.eq(m.v).reduce_and() and v.a == m.a and v.b == m.b
def eF(v: Cold[CF], s: UInt32) -> Bool:
    var m = mF(s)
    return v.value.id == m.value.id and v.value.s == m.value.s
def eG(v: Sparse[CG], s: UInt32) -> Bool:
    var m = mG(s)
    return v.value.v == m.value.v and v.value.w == m.value.w

def w_put(mut w: World, e: Entity, c: Int, s: UInt32) -> Bool:
    if c == 0: return w.set(e, mA(s))
    if c == 1: return w.insert(e, mB(s))
    if c == 2: return w.set(e, mC(s))
    if c == 3: return w.insert(e, mD(s))
    if c == 4: return w.set(e, mE(s))
    if c == 5: return w.insert(e, mF(s))
    if c == 6: return w.set(e, mG(s))
    if c == 7: return w.add_tag[T0](e)
    if c == 8: return w.insert(e, T1())
    return w.set(e, mW(s))

struct TypeList[*Ts: Copyable & Deinitable]:
    """Runtime component index to static type."""
    @staticmethod
    def has(w: World, e: Entity, c: Int) -> Bool:
        comptime for i in range(len(Self.Ts)):
            if c == i: return w.has[Self.Ts[i]](e)
        return False
    @staticmethod
    def remove(mut w: World, e: Entity, c: Int) -> Bool:
        comptime for i in range(len(Self.Ts)):
            if c == i: return w.remove[Self.Ts[i]](e)
        return False
    @staticmethod
    def defer_remove(mut w: World, worker: Int, e: Entity, c: Int) -> Bool:
        comptime for i in range(len(Self.Ts)):
            if c == i: return w.commands(worker).remove[Self.Ts[i]](e)
        return False

comptime Comps = TypeList[CA, CB, CC, CD, CE, Cold[CF], Sparse[CG], T0, T1, CW]

struct RelList[*Rs: AnyType]:
    """Runtime relation index to static type."""
    @staticmethod
    def add(mut w: World, k: Int, s: Entity, d: Entity) -> Bool:
        var policy = [OnDeletePolicy.remove, OnDeletePolicy.cascade, OnDeletePolicy.exclusive_remove]
        comptime for i in range(len(Self.Rs)):
            if k == i: return w.add_relation[Self.Rs[i]](s, d, policy[i])
        return False
    @staticmethod
    def remove(mut w: World, k: Int, s: Entity, d: Entity) -> Bool:
        comptime for i in range(len(Self.Rs)):
            if k == i: return w.remove_relation[Self.Rs[i]](s, d)
        return False
    @staticmethod
    def defer(mut w: World, worker: Int, unrelate: Bool, k: Int, s: Entity, d: Entity) -> Bool:
        var cm = w.commands(worker)
        comptime for i in range(len(Self.Rs)):
            if k == i: return cm.unrelate[Self.Rs[i]](s, d) if unrelate else cm.relate[Self.Rs[i]](s, d)
        return False
    @staticmethod
    def linked(w: World, k: Int, incoming: Bool, e: Entity, mut out: List[Entity]) -> Int:
        comptime for i in range(len(Self.Rs)):
            if k == i: return w.relation_sources[Self.Rs[i]](e, Span(out)) if incoming else w.relation_targets[Self.Rs[i]](e, Span(out))
        return 0

comptime Rels = RelList[R0, R1, R2]

def _cmp[T: Copyable & Deinitable, //, eq: def(T, UInt32) thin -> Bool](v: Optional[T], s: UInt32) -> Int:
    return 0 if not v else (1 if eq(v.value(), s) else 2)

def w_val(w: World, e: Entity, c: Int, s: UInt32) -> Int:
    """0 absent, 1 equal, 2 different."""
    if c == 0: return _cmp[eA](w.get[CA](e), s)
    if c == 1: return _cmp[eB](w.get[CB](e), s)
    if c == 2: return _cmp[eC](w.get[CC](e), s)
    if c == 3: return _cmp[eD](w.get[CD](e), s)
    if c == 4: return _cmp[eE](w.get[CE](e), s)
    if c == 5: return _cmp[eF](w.get[Cold[CF]](e), s)
    if c == 6: return _cmp[eG](w.get[Sparse[CG]](e), s)
    return 1 if Comps.has(w, e, c) else 0     # tags hold no value; the hierarchy oracle checks CW

# ---------------------------------------------------------------- operations
@fieldwise_init
struct Op(Copyable, Movable, TrivialRegisterPassable):
    var code: Int
    var a: UInt32
    var b: UInt32
    var c: UInt32
    var d: UInt32

def rnd(mut s: UInt64) -> UInt32:
    s += 0x9E3779B97F4A7C15
    var z = s
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9
    z = (z ^ (z >> 27)) * 0x94D049BB133111EB
    return UInt32((z ^ (z >> 31)) >> 32)

# ---------------------------------------------------------------- storage invariants
def audit_storage(w: EcsWorld) raises:
    """Structural invariants of the storage layer."""
    var archs = w.archetypes(); var ents = w.entities()
    var total = 0
    var lo = List[Int](); var hi = List[Int]()
    for a in range(Int(w.archetype_count)):
        var ar = archs[unsafe_offset=a]
        var cur = ar.head_slab_ptr; var n = 0; var ns = 0; var prev: UInt64 = 0
        while cur != 0:
            var h = slab_header(cur)[]
            var cnt = Int(h.entity_count)
            if cnt == 0 or cnt > Int(h.entity_capacity): raise Error("audit: slab count " + String(cnt) + "/" + String(Int(h.entity_capacity)))
            if h.next_slab_ptr != 0 and cnt != Int(h.entity_capacity): raise Error("audit: hole in a non-tail slab")
            if h.prev_slab_ptr != prev: raise Error("audit: prev link")
            if Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ar.slab_ptrs_ptr))[unsafe_offset=ns] != cur: raise Error("audit: slab_ptrs order")
            if Int(h.slab_array_idx) != ns: raise Error("audit: slab_array_idx")
            if slab_bytes_for_exact_blobs(Int(h.entity_capacity) >> 3, Int(ar.col_count), Int(ar.blob_col_count), ar.blob_elem_sizes, ar.blob_planar_mask) > Int(h.capacity_bytes) and ar.blob_col_count > 0:
                raise Error("audit: slab larger than its allocation")
            lo.append(Int(cur)); hi.append(Int(cur) + Int(h.capacity_bytes))
            if h.cold_slab_ptr != 0:
                lo.append(Int(h.cold_slab_ptr)); hi.append(Int(h.cold_slab_ptr) + Int(h.cold_capacity_bytes))
                if cold_slab_bytes_for_layout(Int(h.entity_capacity), Int(ar.cold_blob_col_count), ar.cold_blob_elem_sizes) > Int(h.cold_capacity_bytes): raise Error("audit: cold slab too small")
            var ids = slab_col_entity_ids(cur)
            for r in range(cnt):
                var id = ids[unsafe_offset=r]
                var rec = ents[unsafe_offset=Int(entity_index(id))]
                if not rec.is_alive() or rec.slab_ptr != cur or Int(rec.row_in_slab) != r or Int(rec.archetype_idx) != a: raise Error("audit: entity record")
                if w.generation_of(Int(entity_index(id))) != entity_generation(id): raise Error("audit: generation")
            n += cnt; ns += 1; prev = cur; cur = h.next_slab_ptr
        if n != Int(ar.entity_count): raise Error("audit: archetype count")
        if ns != Int(ar.slab_count): raise Error("audit: slab count")
        if ar.tail_slab_ptr != prev: raise Error("audit: tail")
        total += n
    if total != Int(w.alive_entity_count): raise Error("audit: alive count")
    if Int(w.free_count) + total != Int(w.next_entity_index) - 1: raise Error("audit: free list size " + String(Int(w.free_count)) + " alive " + String(total) + " next " + String(Int(w.next_entity_index)))
    var seen = List[Bool](length=Int(w.max_entities), fill=False)
    for k in range(Int(w.free_count)):
        var i = Int(w.free_list()[unsafe_offset=k])
        if seen[i] or ents[unsafe_offset=i].is_alive(): raise Error("audit: free list entry")
        seen[i] = True
    # arena free lists must not overlap live slabs
    var heads = [w.free_slab_1k, w.free_slab_2k, w.free_slab_4k, w.free_slab_16k]
    var szs = [1024, 2048, 4096, 16384]
    for f in range(4):
        var p = heads[f]
        while p != 0:
            lo.append(Int(p)); hi.append(Int(p) + szs[f])
            p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(p))[]
    for i in range(len(lo)):
        for j in range(i + 1, len(lo)):
            if lo[i] < hi[j] and lo[j] < hi[i]: raise Error("audit: overlapping chunks")
    # wave buckets
    if w.wave_slots_ptr != 0:
        var reg = 0
        for d in range(MAX_DEPTH_LEVELS):
            for s in range(Int(w.depth_counts()[unsafe_offset=d])):
                var nd = w.depth_bucket_at(d)[unsafe_offset=s]
                var i = Int(entity_index(nd.self_entity))
                if not ents[unsafe_offset=i].is_alive(): raise Error("audit: dead wave node")
                if Int(w.wave_slot_of(i)) != s + 1 or ents[unsafe_offset=i].depth() != d: raise Error("audit: wave slot")
                if nd.self_slab != ents[unsafe_offset=i].slab_ptr or nd.self_row != ents[unsafe_offset=i].row_in_slab: raise Error("audit: wave self pointer")
                reg += 1
        var cnt = 0
        for i in range(1, Int(w.next_entity_index)):
            if w.wave_slot_of(i) != 0: cnt += 1
        if cnt != reg: raise Error("audit: wave count")
    if stat()[unsafe_offset=2] != 0 or stat()[unsafe_offset=3] != 0: raise Error("audit: allocator canary")
