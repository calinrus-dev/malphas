"""Differential fuzzer: public `World` API against a naive list-based model.

No arguments: a seeded pass over every operation class.
Arguments: seed0 seed1 steps check_every codes [s|v]. `s` shrinks a failure, `v` traces each step.
Codes: 0 spawn, 1 batch, 2 despawn, 3 despawn_recursive, 4 set/insert, 5 remove, 6 reparent, 7 relate,
8 unrelate, 9 commands, 10 events, 11 epoch, 12 snapshot, 13 prefab, 14 propagate, 15 Mut queries,
16 Changed queries, 17 deep chain.
"""
from std.sys import argv
from ecs import *
from ecs.archetype import MAX_DEPTH_LEVELS
from ecs.world_mutate import ecs_transition_comp_id
from ecs_fuzz_support import *

struct MEnt(Copyable, Movable):
    var e: Entity
    var alive: Bool
    var has: UInt32
    var st: Array[UInt32, NC]
    var chg: Array[UInt32, NC]
    var parent: Entity
    var wave: Bool
    var prefab: Bool
    var isa: Entity
    def __init__(out self):
        self.e = Entity.INVALID; self.alive = False; self.has = 0
        self.st = Array[UInt32, NC](fill=0); self.chg = Array[UInt32, NC](fill=0)
        self.parent = Entity.INVALID; self.wave = False; self.prefab = False; self.isa = Entity.INVALID
    def h(self, c: Int) -> Bool: return (self.has & (UInt32(1) << UInt32(c))) != 0

@fieldwise_init
struct Rel(Copyable, Movable, TrivialRegisterPassable):
    var k: Int
    var s: Entity
    var d: Entity

comptime CAP: Int = 4096
comptime QA = Query[Read[CA], Changed[CA]]
comptime QB = Query[Read[CB], Changed[CB]]
comptime QC = Query[Read[CC], Changed[CC]]
comptime QD = Query[Read[CD], Changed[CD]]
comptime QE = Query[Read[CE], Changed[CE]]
comptime QF = Query[Read[Cold[CF]], Changed[Cold[CF]]]

def read_changed[*Ts: AccessMarker](mut q: Query[*Ts], mut w: World, mut seen: List[Entity], mut tiles: List[Int]):
    for t in q.read_tiles(w):
        for l in range(t.lanes): seen.append(t.entities()[l])
        tiles.append(len(seen))

struct Sim(Movable):
    var w: World
    var m: List[MEnt]
    var live: List[Entity]
    var dead: List[Entity]
    var rels: List[Rel]
    var ev_prev: List[UInt64]
    var ev_cur: List[UInt64]
    var ev_base: Int
    var rd: List[EventReader[Ev]]
    var rd_next: List[Int]
    var stamp: UInt32
    var qa: QA
    var qb: QB
    var qc: QC
    var qd: QD
    var qe: QE
    var qf: QF
    var last: Array[UInt32, NC]
    var struct_ep: UInt32
    var snap: List[UInt8]

    def __init__(out self) raises:
        try:
            self.w = World.create(f_alloc, f_free, max_entities=CAP)
        except e:
            raise Error("create")
        self.m = List[MEnt](capacity=CAP)
        for _ in range(CAP): self.m.append(MEnt())
        self.live = List[Entity](); self.dead = List[Entity](); self.rels = List[Rel]()
        self.ev_prev = List[UInt64](); self.ev_cur = List[UInt64](); self.ev_base = 0
        self.rd = List[EventReader[Ev]](); self.rd_next = List[Int]()
        self.stamp = 0
        # register in a fixed order that differs from use order
        _ = self.w.register[CD](); _ = self.w.register[CB](); _ = self.w.register[T1](); _ = self.w.register[CE]()
        _ = self.w.register[Cold[CF]](); _ = self.w.register[CA](); _ = self.w.register[Sparse[CG]](); _ = self.w.register[CC]()
        _ = self.w.register[T0](); _ = self.w.register[CW]()
        self.qa = self.w.query[Read[CA], Changed[CA]]()
        self.qb = self.w.query[Read[CB], Changed[CB]]()
        self.qc = self.w.query[Read[CC], Changed[CC]]()
        self.qd = self.w.query[Read[CD], Changed[CD]]()
        self.qe = self.w.query[Read[CE], Changed[CE]]()
        self.qf = self.w.query[Read[Cold[CF]], Changed[Cold[CF]]]()
        self.last = Array[UInt32, NC](fill=0)
        self.struct_ep = 0
        self.snap = List[UInt8](length=1 << 20, fill=0)
        for _ in range(2):
            self.rd.append(self.w.event_reader[Ev]()); self.rd_next.append(0)

    def next_stamp(mut self) -> UInt32:
        self.stamp += 1
        return self.stamp

    def ix(self, e: Entity) -> Int: return Int(e.index())
    def is_live(self, e: Entity) -> Bool:
        return e.is_valid() and self.ix(e) < CAP and self.m[self.ix(e)].alive and self.m[self.ix(e)].e == e

    def add_live(mut self, e: Entity, has: UInt32, s: UInt32) raises:
        var i = self.ix(e)
        if not e.is_valid() or i <= 0 or i >= CAP: raise Error("spawn returned an invalid handle")
        if self.m[i].alive: raise Error("spawn returned a live slot " + String(i))
        for k in range(len(self.dead)):
            if self.dead[k] == e: raise Error("spawn resurrected a dead handle, slot " + String(i))
        var n = MEnt()
        n.e = e; n.alive = True; n.has = has
        for c in range(NC):
            n.st[c] = s
            n.chg[c] = self.w.epoch()
        self.m[i] = n^
        self.live.append(e)
        self.struct_ep = self.w.epoch()

    def pick(self, r: UInt32) -> Entity:
        return Entity.INVALID if len(self.live) == 0 else self.live[Int(r) % len(self.live)]

    def pick_any(self, r: UInt32) -> Entity:
        """Live most of the time, a stale handle otherwise."""
        if (r & 7) == 7 and len(self.dead) > 0: return self.dead[Int(r >> 3) % len(self.dead)]
        return self.pick(r >> 3)

    def m_kill(mut self, root: Entity, rec: Bool) -> Int:
        if not self.is_live(root): return 0
        var q = List[Entity](); q.append(root)
        var h = 0; var n = 0
        while h < len(q):
            var x = q[h]; h += 1
            if not self.is_live(x): continue
            var i = self.ix(x)
            self.m[i].alive = False
            n += 1
            self.dead.append(x)
            var keep = List[Rel]()
            for k in range(len(self.rels)):
                var r = self.rels[k]
                if r.s == x: continue
                if r.d == x:
                    if r.k == 1: q.append(r.s)
                    continue
                keep.append(r)
            self.rels = keep^
            for k in range(len(self.live)):
                var c = self.live[k]
                var ci = self.ix(c)
                if self.m[ci].alive and self.m[ci].parent == x:
                    if rec: q.append(c)
                    else: self.m[ci].parent = Entity.INVALID
                if self.m[ci].alive and self.m[ci].isa == x: self.m[ci].isa = Entity.INVALID
        var nl = List[Entity]()
        for k in range(len(self.live)):
            if self.m[self.ix(self.live[k])].alive: nl.append(self.live[k])
        self.live = nl^
        self.struct_ep = self.w.epoch()
        return n

    def depth(self, e: Entity) -> Int:
        var d = 0
        var x = self.m[self.ix(e)].parent
        while x.is_valid():
            d += 1
            x = self.m[self.ix(x)].parent
        return d

    def height(self, e: Entity) -> Int:
        var h = 0
        for k in range(len(self.live)):
            var x = self.live[k]
            var d = 0
            while x.is_valid():
                if x == e:
                    h = max(h, d); break
                d += 1
                x = self.m[self.ix(x)].parent
        return h

    def m_reparent(mut self, c: Entity, p: Entity) -> Bool:
        if not self.is_live(c) or c == p: return False
        if p.is_valid():
            if not self.is_live(p): return False
            var x = p
            while x.is_valid():
                if x == c: return False
                x = self.m[self.ix(x)].parent
            if self.depth(p) + 1 + self.height(c) >= MAX_DEPTH_LEVELS: return False
            self.m[self.ix(p)].wave = True
        self.m[self.ix(c)].parent = p
        self.m[self.ix(c)].wave = True
        self.struct_ep = self.w.epoch()
        return True

    def m_relate(mut self, k: Int, s: Entity, d: Entity) -> Bool:
        if not self.is_live(s) or not self.is_live(d): return False
        if k == 2:
            var keep = List[Rel]()
            for i in range(len(self.rels)):
                if not (self.rels[i].k == 2 and self.rels[i].s == s): keep.append(self.rels[i])
            self.rels = keep^
        for i in range(len(self.rels)):
            if self.rels[i].k == k and self.rels[i].s == s and self.rels[i].d == d: return True
        self.rels.append(Rel(k, s, d))
        return True

    def m_unrelate(mut self, k: Int, s: Entity, d: Entity) -> Bool:
        for i in range(len(self.rels)):
            if self.rels[i].k == k and self.rels[i].s == s and self.rels[i].d == d:
                _ = self.rels.pop(i)
                return True
        return False

    def m_put(mut self, e: Entity, c: Int, s: UInt32):
        var i = self.ix(e)
        if not self.m[i].h(c): self.struct_ep = self.w.epoch()
        self.m[i].has |= UInt32(1) << UInt32(c)
        self.m[i].st[c] = s
        self.m[i].chg[c] = self.w.epoch()

    def m_rem(mut self, e: Entity, c: Int):
        var i = self.ix(e)
        if self.m[i].h(c): self.struct_ep = self.w.epoch()
        self.m[i].has &= ~(UInt32(1) << UInt32(c))

    # ------------------------------------------------------------ ops
    def spawn_one(mut self, r: UInt32) raises:
        var s = self.next_stamp()
        var k = Int(r % 14)
        var e = Entity.INVALID
        var has: UInt32 = 0
        if k == 0: e = self.w.spawn(); has = 0
        elif k == 1: e = self.w.spawn(mA(s)); has = 1
        elif k == 2: e = self.w.spawn(mA(s), mB(s)); has = 3
        elif k == 3: e = self.w.spawn(mB(s), mC(s), mD(s)); has = 0b1110
        elif k == 4: e = self.w.spawn(mB(s), mW(s)); has = (1 << 1) | (1 << 9)
        elif k == 5: e = self.w.spawn(mA(s), mE(s)); has = 0b10001
        elif k == 6: e = self.w.spawn(mA(s), mF(s), mG(s), T0()); has = 1 | (1 << 5) | (1 << 6) | (1 << 7)
        elif k == 7:
            var sp = self.w.spawner[CA, CB, T1]()
            e = sp.spawn(self.w, mA(s), mB(s), T1()); has = 3 | (1 << 8)
        elif k == 8:
            var sp = self.w.spawner[T0]()
            e = sp.spawn(self.w, T0()); has = 1 << 7
        elif k == 9:
            var sp = self.w.spawner[CD, CE, Cold[CF]]()
            e = sp.spawn(self.w, mD(s), mE(s), mF(s)); has = (1 << 3) | (1 << 4) | (1 << 5)
        elif k == 10: e = self.w.spawn(mC(s)); has = 1 << 2
        elif k == 11: e = self.w.spawn(mD(s), T1()); has = (1 << 3) | (1 << 8)
        elif k == 12: e = self.w.spawn(mB(s), mW(s), mA(s)); has = 1 | (1 << 1) | (1 << 9)
        else: e = self.w.spawn(mG(s)); has = 1 << 6
        if not e.is_valid():
            if len(self.live) + 1 < CAP - 1: raise Error("spawn failed with room left, live " + String(len(self.live)))
            return
        self.add_live(e, has, s)

    def spawn_batch(mut self, r: UInt32, rn: UInt32) raises:
        var ns = [1, 2, 7, 8, 9, 15, 16, 17, 31, 55, 56, 57, 63, 64, 65, 130]
        var n = ns[Int(rn % 16)]
        if len(self.live) + n > CAP - 8: return
        var out = List[Entity](length=n, fill=Entity.INVALID)
        var k = Int(r % 7)
        var ss = List[UInt32]()
        for _ in range(n): ss.append(self.next_stamp())
        var got = 0
        var has: UInt32 = 0
        var zero = False
        if k <= 3:
            var va = List[CA](); var vb = List[CB](); var vc = List[CC](); var vd = List[CD]()
            for i in range(n):
                va.append(mA(ss[i])); vb.append(mB(ss[i])); vc.append(mC(ss[i])); vd.append(mD(ss[i]))
            if k == 0: got = self.w.spawn_batch_into[CA](Span(va), Span(out)); has = 1
            elif k == 1: got = self.w.spawn_batch_into[CA, CB](Span(va), Span(vb), Span(out)); has = 3
            elif k == 2: got = self.w.spawn_batch_into[CB, CC, CD](Span(vb), Span(vc), Span(vd), Span(out)); has = 0b1110
            else: got = self.w.spawn_batch_into[CD](Span(vd), Span(out)); has = 8
        else:
            zero = True
            if k == 4: got = self.w.spawn_empty_batch[CA, CE, Cold[CF], T1](n, Span(out)); has = 1 | (1 << 4) | (1 << 5) | (1 << 8)
            elif k == 5: got = self.w.spawn_empty_batch[CB, CW](n, Span(out)); has = (1 << 1) | (1 << 9)
            else: got = self.w.spawn_empty_batch[CC, T0](n, Span(out)); has = (1 << 2) | (1 << 7)
        if got != n: raise Error("batch spawned " + String(got) + " of " + String(n))
        for i in range(n): self.add_live(out[i], has, 0 if zero else ss[i])

    def do_op(mut self, o: Op) raises:
        var c = o.code
        if c == 0: self.spawn_one(o.a)
        elif c == 1: self.spawn_batch(o.a, o.b)
        elif c == 2 or c == 3:
            var e = self.pick_any(o.a)
            if not e.is_valid(): return
            if c == 2:
                var alive = self.is_live(e)
                if self.w.despawn(e) != alive: raise Error("despawn return value")
                _ = self.m_kill(e, False)
            else:
                var got = self.w.despawn_recursive(e)
                var exp = self.m_kill(e, True)
                if got != exp: raise Error("despawn_recursive killed " + String(got) + " expected " + String(exp))
        elif c == 4:
            var e = self.pick_any(o.a)
            if not e.is_valid(): return
            var k = Int(o.b % UInt32(NC))
            var s = self.next_stamp()
            var ok = w_put(self.w, e, k, s)
            if ok != self.is_live(e): raise Error("put return value comp " + String(k))
            if ok: self.m_put(e, k, s)
        elif c == 5:
            var e = self.pick_any(o.a)
            if not e.is_valid(): return
            var k = Int(o.b % UInt32(NC))
            var ok = Comps.remove(self.w, e, k)
            if not self.is_live(e):
                if ok: raise Error("remove on a dead handle returned True")
                return
            if k == 6 and ok != self.m[self.ix(e)].h(6): raise Error("sparse remove return value")
            self.m_rem(e, k)
        elif c == 6:
            var ch = self.pick_any(o.a)
            var pa = self.pick_any(o.b) if (o.c & 15) != 0 else Entity.INVALID
            if not ch.is_valid(): return
            var got = self.w.reparent(ch, pa)
            var exp = self.m_reparent(ch, pa)
            if got != exp: raise Error("reparent returned " + String(got) + " expected " + String(exp))
        elif c == 7:
            var s = self.pick_any(o.a); var d = self.pick_any(o.b)
            if not s.is_valid() or not d.is_valid(): return
            var k = Int(o.c % 3)
            if Rels.add(self.w, k, s, d) != self.m_relate(k, s, d): raise Error("add_relation return value")
        elif c == 8:
            var s: Entity; var d: Entity; var k: Int
            if len(self.rels) > 0 and (o.c & 3) != 0:
                var r = self.rels[Int(o.a) % len(self.rels)]
                s = r.s; d = r.d; k = r.k
            else:
                s = self.pick_any(o.a); d = self.pick_any(o.b); k = Int(o.c % 3)
                if not s.is_valid() or not d.is_valid(): return
            if Rels.remove(self.w, k, s, d) != self.m_unrelate(k, s, d): raise Error("remove_relation return value")
        elif c == 9: self.commands(o)
        elif c == 10: self.events(o)
        elif c == 11: _ = self.w.advance_epoch()
        elif c == 12: self.snapshot(o)
        elif c == 13: self.prefab(o)
        elif c == 14: self.hier()
        elif c == 15: self.mutate(o)
        elif c == 16: self.changed(Int(o.a % 6))
        elif c == 17: self.chain(o)

    def chain(mut self, o: Op) raises:
        """Extends a chain below an entity to stress the depth limit."""
        var p = self.pick(o.a)
        if not p.is_valid(): return
        for i in range(Int(o.b % 12)):
            var c = self.pick(o.c + UInt32(i) * 7919)
            if self.w.reparent(c, p) != self.m_reparent(c, p): raise Error("chain reparent return value")
            if self.m[self.ix(c)].parent == p: p = c

    def commands(mut self, o: Op) raises:
        var s = UInt64(o.a) | (UInt64(o.b) << 32)
        var n = Int(o.c % 24)
        # recorded model ops per worker, applied in worker order
        var log = List[Op]()
        var wk = List[Int]()
        var es = List[Entity](); var es2 = List[Entity]()
        var pushed = 0
        for _ in range(n):
            var worker = Int(rnd(s) % 4) * 21
            var cm = self.w.commands(worker)
            var k = Int(rnd(s) % 8)
            var e = self.pick_any(rnd(s)); var f = self.pick_any(rnd(s))
            if not e.is_valid() or not f.is_valid(): continue
            var comp = Int(rnd(s) % UInt32(NC))
            var st = self.next_stamp()
            var ok = False
            if k == 0 and (rnd(s) & 3) == 0: ok = cm.despawn(e)
            elif k == 1 and (rnd(s) & 3) == 0: ok = cm.despawn_recursive(e)
            elif k == 2 or k == 0 or k == 1:
                k = 2
                if comp == 0: ok = cm.insert(e, mA(st))
                elif comp == 1: ok = cm.insert(e, mB(st))
                elif comp == 2: ok = cm.insert(e, mC(st))
                elif comp == 3: ok = cm.insert(e, mD(st))
                elif comp == 4: ok = cm.insert(e, mE(st))
                elif comp == 5: ok = cm.insert(e, mF(st))
                elif comp == 6: ok = cm.insert(e, mG(st))
                elif comp == 7: ok = cm.add_tag[T0](e)
                elif comp == 8: ok = cm.insert(e, T1())
                else: ok = cm.insert(e, mW(st))
            elif k == 3 or k == 7:
                k = 3
                ok = Comps.defer_remove(self.w, worker, e, comp)
            elif k == 4: ok = cm.reparent(e, f)
            else:
                comp = Int(rnd(s) % 3)
                ok = Rels.defer(self.w, worker, k == 6, comp, e, f)
                if not ok: continue      # relation type not registered yet
            if not ok: raise Error("command push refused, kind " + String(k) + " comp " + String(comp))
            pushed += 1
            log.append(Op(k, UInt32(comp), st, 0, 0)); wk.append(worker); es.append(e); es2.append(f)
        var total = Int(self.w.flush_commands())
        if total != pushed: raise Error("flush count " + String(total) + " expected " + String(pushed))
        for wi in range(4):
            for i in range(len(log)):
                if wk[i] != wi * 21: continue
                var k = log[i].code; var e = es[i]; var f = es2[i]; var comp = Int(log[i].a)
                if k == 0: _ = self.m_kill(e, False)
                elif k == 1: _ = self.m_kill(e, True)
                elif k == 2:
                    if self.is_live(e): self.m_put(e, comp, log[i].b)
                elif k == 3:
                    if self.is_live(e): self.m_rem(e, comp)
                elif k == 4: _ = self.m_reparent(e, f)
                elif k == 5: _ = self.m_relate(comp, e, f)
                else: _ = self.m_unrelate(comp, e, f)

    def events(mut self, o: Op) raises:
        var k = o.a % 4
        if k == 0:
            var wr = self.w.event_writer[Ev]()
            for i in range(Int(o.b % 40) * (30 if (o.c & 15) == 0 else 1)):
                var ok = wr.send(Ev(UInt64(self.ev_base + len(self.ev_prev) + len(self.ev_cur))))
                if ok != (len(self.ev_cur) < 512): raise Error("event send return value at " + String(len(self.ev_cur)))
                if ok: self.ev_cur.append(UInt64(self.ev_base + len(self.ev_prev) + len(self.ev_cur)))
        elif k == 1:
            self.w.swap_events()
            self.ev_base += len(self.ev_prev)
            self.ev_prev = self.ev_cur.copy()
            self.ev_cur = List[UInt64]()
        else:
            var r = Int(k - 2)
            var exp = max(self.rd_next[r], self.ev_base)
            var end = self.ev_base + len(self.ev_prev) + len(self.ev_cur)
            var rr = self.rd[r]
            for ev in rr.read(self.w):
                if Int(ev.n) != exp: raise Error("event order: got " + String(Int(ev.n)) + " expected " + String(exp))
                exp += 1
            if exp != end: raise Error("event count: stopped at " + String(exp) + " expected " + String(end))
            self.rd[r] = rr
            self.rd_next[r] = end

    def snapshot(mut self, o: Op) raises:
        var n = self.w.save_snapshot(Span(self.snap), exact_handles=True)
        if n <= 0: raise Error("snapshot save failed")
        var got = -1
        try:
            got = self.w.load_snapshot(Span(self.snap)[0:n], replace_existing=True)
        except e:
            got = -2
        if got != len(self.live): raise Error("restored " + String(got) + " of " + String(len(self.live)))
        # A load tracks both ends of every ChildOf edge; a lone former root leaves the waves.
        for k in range(len(self.live)):
            var i = self.ix(self.live[k])
            for c in range(NC): self.m[i].chg[c] = self.w.epoch()
            self.m[i].wave = self.m[i].parent.is_valid()
        for k in range(len(self.live)):
            var p = self.m[self.ix(self.live[k])].parent
            if p.is_valid(): self.m[self.ix(p)].wave = True
        self.struct_ep = self.w.epoch()

    def prefab(mut self, o: Op) raises:
        var p = self.pick(o.a)
        if not p.is_valid(): return
        var pi = self.ix(p)
        if (o.c & 3) == 0 and not self.m[pi].prefab:
            _ = ecs_transition_comp_id(self.w.raw_mut(), f_alloc, f_free, p.raw(), 5, 0)
            self.m[pi].prefab = True
            self.struct_ep = self.w.epoch()
        var ns = [1, 2, 7, 8, 9, 20, 64]
        var n = ns[Int(o.b % 7)]
        if len(self.live) + n > CAP - 8: return
        var out = List[Entity](length=n, fill=Entity.INVALID)
        var got = self.w.instantiate_prefab(p, n, Span(out))
        if got != n: raise Error("instantiate made " + String(got))
        var has = self.m[pi].has & ~((UInt32(1) << 5) | (UInt32(1) << 6))
        for i in range(n):
            self.add_live(out[i], has, 0)
            var j = self.ix(out[i])
            for c in range(NC): self.m[j].st[c] = self.m[pi].st[c]
            self.m[j].isa = p

    def inherit(self, e: Entity, c: Int) -> Int:
        """Slot that provides component c for e, or -1."""
        var x = e
        for _ in range(9):
            if not self.is_live(x): return -1
            if self.m[self.ix(x)].h(c): return self.ix(x)
            x = self.m[self.ix(x)].isa
            if not x.is_valid(): return -1
        return -1

    def hier(mut self) raises:
        _ = self.w.propagate_hierarchy[CB, CW]()
        for k in range(len(self.live)):
            var i = self.ix(self.live[k])
            if not self.m[i].wave or not self.m[i].h(1) or not self.m[i].h(9): continue
            var exp = Float32(0)
            var x = self.live[k]
            # An ancestor without CW cuts the chain; one with CW but no CB contributes the CW it holds.
            while x.is_valid():
                var j = self.ix(x)
                if not self.m[j].h(9): break
                if not self.m[j].h(1):
                    exp += self.w.get[CW](x).value().x
                    break
                exp += Float32(Int(self.m[j].st[1]))
                x = self.m[j].parent
            var g = self.w.get[CW](self.live[k]).value().x
            if g != exp: raise Error("world.x of slot " + String(i) + " is " + String(g) + " expected " + String(exp))
        # propagation rewrites CW values, not presence

    def expect_rows(self, tier: String, seen: Int, need: UInt32, avoid: UInt32) raises:
        var exp = 0
        for j in range(len(self.live)):
            ref x = self.m[self.ix(self.live[j])]
            if (x.has & need) == need and (x.has & avoid) == 0 and not x.prefab: exp += 1
        if seen != exp: raise Error(tier + " saw " + String(seen) + " rows expected " + String(exp))

    def mutate(mut self, o: Op) raises:
        var k = o.a % 5
        var ep = self.w.epoch()
        if k == 0:
            var q = self.w.query[Mut[CA], Opt[CB], Without[T0]]()
            var seen = 0
            var sel = o.b | 1
            var base = self.stamp
            for row in q.iter(self.w):
                var i = Int(row.entity().index())
                if not self.m[i].alive or self.m[i].e != row.entity(): raise Error("Mut row yields a dead entity")
                if not self.m[i].h(0) or self.m[i].h(7) or self.m[i].prefab: raise Error("Mut row filter")
                if not eA(row.get[CA](), self.m[i].st[0]): raise Error("Mut row value")
                var ob = row.opt[CB]()
                if Bool(ob) != self.m[i].h(1): raise Error("Opt presence")
                if ob and not eB(ob.value(), self.m[i].st[1]): raise Error("Opt value")
                seen += 1
                if (UInt32(i) * 2654435761 ^ sel) & 3 == 0:
                    base += 1
                    row.set(mA(base))
                    self.m[i].st[0] = base; self.m[i].chg[0] = ep
            self.stamp = base
            self.expect_rows("Mut iter", seen, 1, 1 << 7)
        elif k == 1:
            var q = self.w.query[Mut[CB], Read[CA]]()
            var seen = 0
            for slab in q.slabs(self.w):
                var xs = slab.mut_col[CB, "x"](); var ys = slab.mut_col[CB, "y"](); var zs = slab.mut_col[CB, "z"]()
                var es = slab.entities()
                for r in range(len(slab)):
                    var i = Int(es[r].index())
                    if not self.m[i].alive or self.m[i].e != es[r] or not self.m[i].h(1) or not self.m[i].h(0): raise Error("slab tier filter")
                    var st = self.stamp + 1; self.stamp = st
                    var v = mB(st)
                    xs[r] = v.x; ys[r] = v.y; zs[r] = v.z
                    self.m[i].st[1] = st; self.m[i].chg[1] = ep
                    seen += 1
            self.expect_rows("slab tier", seen, 1 | 1 << 1, 0)
        elif k == 2:
            var q = self.w.query[Mut[CA], With[T1]]()
            var seen = 0
            for t in q.tiles(self.w):
                var es = t.entities()
                var v = t.load[CA, "x"]()
                for l in range(len(es)):
                    var i = Int(es[l].index())
                    if not self.m[i].alive or self.m[i].e != es[l] or not self.m[i].h(8) or not self.m[i].h(0): raise Error("tile tier filter")
                    if v[l] != mA(self.m[i].st[0]).x: raise Error("tile tier value")
                    var st = self.stamp + 1; self.stamp = st
                    v[l] = mA(st).x
                    self.m[i].st[0] = st; self.m[i].chg[0] = ep
                    seen += 1
                t.store[CA, "x"](v)
            self.expect_rows("tile tier", seen, 1 | 1 << 8, 0)
        elif k == 3:
            var q = self.w.query[Mut[Cold[CF]]]()
            var seen = 0
            for row in q.iter(self.w):
                var i = Int(row.entity().index())
                if not self.m[i].h(5) or self.m[i].prefab: raise Error("cold filter")
                if not eF(row.get[Cold[CF]](), self.m[i].st[5]): raise Error("cold row value slot " + String(i))
                seen += 1
                if (i & 3) == 0:
                    var st = self.stamp + 1; self.stamp = st
                    row.set(mF(st)); self.m[i].st[5] = st; self.m[i].chg[5] = ep
            self.expect_rows("cold tier", seen, 1 << 5, 0)
        else:
            var q = self.w.query[Mut[CE], Opt[Sparse[CG]], Opt[Cold[CF]]]()
            var seen = 0
            for row in q.iter(self.w):
                var i = Int(row.entity().index())
                if not self.m[i].h(4) or self.m[i].prefab: raise Error("blob filter")
                if not eE(row.get[CE](), self.m[i].st[4]): raise Error("blob row value slot " + String(i))
                var os = row.opt[Sparse[CG]]()
                if Bool(os) != self.m[i].h(6): raise Error("Opt[Sparse] presence")
                if os and not eG(os.value(), self.m[i].st[6]): raise Error("Opt[Sparse] value")
                var oc = row.opt[Cold[CF]]()
                if Bool(oc) != self.m[i].h(5): raise Error("Opt[Cold] presence slot " + String(i))
                if oc and not eF(oc.value(), self.m[i].st[5]): raise Error("Opt[Cold] value")
                seen += 1
                if (i & 1) == 0:
                    var st = self.stamp + 1; self.stamp = st
                    row.set(mE(st)); self.m[i].st[4] = st; self.m[i].chg[4] = ep
            self.expect_rows("blob tier", seen, 1 << 4, 0)

    def _chk_changed(mut self, c: Int, read_ep: UInt32, seen: List[Entity], tiles: List[Int]) raises:
        """seen[tiles[t]:tiles[t+1]] are the rows of tile t."""
        var since = self.last[c]
        var mark = List[Bool](length=CAP, fill=False)
        for k in range(len(seen)):
            var i = Int(seen[k].index())
            if not self.m[i].alive or self.m[i].e != seen[k] or not self.m[i].h(c) or self.m[i].prefab:
                raise Error("Changed[" + String(c) + "] yields a row that does not match")
            if mark[i]: raise Error("Changed[" + String(c) + "] yields a row twice")
            mark[i] = True
        for k in range(len(self.live)):
            var i = self.ix(self.live[k])
            if self.m[i].h(c) and not self.m[i].prefab and self.m[i].chg[c] > since and not mark[i]:
                raise Error("Changed[" + String(c) + "] misses slot " + String(i) + " changed at epoch " + String(self.m[i].chg[c]) + " since " + String(since))
        # Cold writes are tracked per slab, so clean tiles of the same slab are allowed for component 5.
        if self.struct_ep <= since and c != 5:
            for t in range(len(tiles) - 1):
                var any = False
                for k in range(tiles[t], tiles[t + 1]):
                    if self.m[Int(seen[k].index())].chg[c] > since: any = True
                if not any: raise Error("Changed[" + String(c) + "] yields a clean tile")
        self.last[c] = read_ep

    def changed(mut self, c: Int) raises:
        var seen = List[Entity](); var tiles = List[Int](); tiles.append(0)
        var read_ep = self.w.epoch()
        if c == 0: read_changed(self.qa, self.w, seen, tiles)
        elif c == 1: read_changed(self.qb, self.w, seen, tiles)
        elif c == 2: read_changed(self.qc, self.w, seen, tiles)
        elif c == 3: read_changed(self.qd, self.w, seen, tiles)
        elif c == 4: read_changed(self.qe, self.w, seen, tiles)
        else: read_changed(self.qf, self.w, seen, tiles)
        self._chk_changed(c, read_ep, seen, tiles)

    # ------------------------------------------------------------ oracles
    def check(mut self) raises:
        if self.w.entity_count() != len(self.live): raise Error("entity_count " + String(self.w.entity_count()) + " expected " + String(len(self.live)))
        for k in range(len(self.live)):
            var e = self.live[k]
            var i = self.ix(e)
            if not self.w.is_alive(e): raise Error("slot " + String(i) + " should be alive")
            for c in range(NC):
                var h = self.m[i].h(c)
                if Comps.has(self.w, e, c) != h: raise Error("has slot " + String(i) + " comp " + String(c) + " expected " + String(h))
                var v = w_val(self.w, e, c, self.m[i].st[c])
                if v != (1 if h else 0): raise Error("value slot " + String(i) + " comp " + String(c) + " code " + String(v))
        for k in range(max(0, len(self.dead) - 40), len(self.dead)):
            var e = self.dead[k]
            if self.w.is_alive(e): raise Error("dead handle reads alive")
            if Comps.has(self.w, e, 0) or w_val(self.w, e, 1, 0) != 0: raise Error("dead handle reads data")
        # relations
        var buf = List[Entity](length=64, fill=Entity.INVALID)
        for k in range(3):
            for j in range(len(self.live)):
                var e = self.live[j]
                var exp = 0; var expd = 0
                for r in range(len(self.rels)):
                    if self.rels[r].k == k and self.rels[r].s == e: exp += 1
                    if self.rels[r].k == k and self.rels[r].d == e: expd += 1
                var gd = Rels.linked(self.w, k, True, e, buf)
                if gd != min(expd, 64): raise Error("relation sources " + String(gd) + " expected " + String(expd))
                var g = Rels.linked(self.w, k, False, e, buf)
                if g != min(exp, 64): raise Error("relation targets " + String(g) + " expected " + String(exp))
                for x in range(g):
                    var ok = False
                    for r in range(len(self.rels)):
                        if self.rels[r].k == k and self.rels[r].s == e and self.rels[r].d == buf[x]: ok = True
                    if not ok: raise Error("relation target not in the model")
        # inheritance
        for j in range(len(self.live)):
            var e = self.live[j]
            if not self.m[self.ix(e)].isa.is_valid(): continue
            var s = self.inherit(e, 5)
            var g = self.w.get_inherited[Cold[CF]](e)
            if Bool(g) != (s >= 0): raise Error("get_inherited cold presence")
            if g and not eF(g.value(), self.m[s].st[5]): raise Error("get_inherited cold value")
            var s6 = self.inherit(e, 6)
            var g6 = self.w.get_inherited[Sparse[CG]](e)
            if Bool(g6) != (s6 >= 0): raise Error("get_inherited sparse presence")
            var s1 = self.inherit(e, 1)
            var g1 = self.w.get_inherited[CB](e)
            if Bool(g1) != (s1 >= 0): raise Error("get_inherited planar presence")
            if g1 and not eB(g1.value(), self.m[s1].st[1]): raise Error("get_inherited planar value")
        audit_storage(self.w.raw())
        var ents = self.w.raw().entities()
        for k in range(len(self.live)):
            var i = self.ix(self.live[k])
            if self.m[i].wave and ents[unsafe_offset=i].depth() != self.depth(self.live[k]):
                raise Error("audit: depth of slot " + String(i) + " is " + String(ents[unsafe_offset=i].depth()) + " expected " + String(self.depth(self.live[k])))

def gen(seed: Int, n: Int, codes: List[Int]) -> List[Op]:
    var s = (UInt64(seed) + 1) * 0xD1342543DE82EF95
    s ^= s >> 29
    var ops = List[Op](capacity=n)
    for _ in range(n):
        ops.append(Op(codes[Int(rnd(s)) % len(codes)], rnd(s), rnd(s), rnd(s), rnd(s)))
    return ops^

def _drop(var s: Sim): pass

def run(ops: List[Op], keep: List[Bool], every: Int, verbose: Bool) raises -> Int:
    var sim = Sim()
    var done = 0
    for i in range(len(ops)):
        if not keep[i]: continue
        if verbose:
            var o = ops[i]
            print("  op", i, "code", o.code, o.a, o.b, o.c, "live", len(sim.live), flush=True)
        try:
            sim.do_op(ops[i])
            done += 1
            if every > 0 and done % every == 0: sim.check()
        except e:
            raise Error("op " + String(i) + " code " + String(ops[i].code) + ": " + String(e))
    sim.check()
    var peak = len(sim.live)
    _drop(sim^)
    if stat()[unsafe_offset=0] != 0: raise Error("leak: " + String(stat()[unsafe_offset=0]) + " blocks")
    return peak

def shrink(ops: List[Op], fail_at: Int) raises -> List[Bool]:
    var keep = List[Bool](length=len(ops), fill=True)
    for i in range(fail_at + 1, len(ops)): keep[i] = False
    var size = max(1, (fail_at + 1) // 2)
    while size >= 1:
        var i = 0
        while i < len(ops):
            var trial = keep.copy()
            var any = False
            for j in range(i, min(i + size, len(ops))):
                if trial[j]: any = True
                trial[j] = False
            if any:
                stat()[unsafe_offset=0] = 0; stat()[unsafe_offset=2] = 0; stat()[unsafe_offset=3] = 0
                try:
                    _ = run(ops, trial, 1, False)
                except e:
                    keep = trial^
            i += size
        size //= 2
    return keep^

def main() raises:
    stat_init()
    var a = argv()
    var s0 = 0; var s1 = 24; var n = 300; var every = 10
    var spec = String("0,0,1,2,2,3,4,4,5,5,6,6,7,7,8,9,10,11,12,13,14,15,16,16,17")
    if len(a) > 5:
        s0 = Int(String(a[1])); s1 = Int(String(a[2])); n = Int(String(a[3])); every = Int(String(a[4]))
        spec = String(a[5])
    var codes = List[Int]()
    for p in spec.split(","): codes.append(Int(String(p)))
    var verbose = len(a) > 6 and String(a[6]) == "v"
    var fails = 0
    for seed in range(s0, s1):
        var ops = gen(seed, n, codes)
        var keep = List[Bool](length=n, fill=True)
        stat()[unsafe_offset=0] = 0; stat()[unsafe_offset=2] = 0; stat()[unsafe_offset=3] = 0
        if verbose: print("seed", seed, flush=True)
        try:
            _ = run(ops, keep, every, verbose)
        except e:
            fails += 1
            var msg = String(e)
            print("SEED", seed, "FAIL", msg, flush=True)
            if len(a) > 6 and String(a[6]) == "s":
                var at = n - 1
                var ks = shrink(ops, at)
                var cnt = 0
                for i in range(n):
                    if ks[i]: cnt += 1
                print(" shrunk to", cnt, "ops:")
                try:
                    _ = run(ops, ks, 1, True)
                except e2:
                    print("  ->", String(e2))
            if fails >= 6: break
    print("seeds", s0, "to", s1, "fails", fails)
    if fails > 0: raise Error("the ECS diverged from the model")
