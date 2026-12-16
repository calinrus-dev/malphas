use bevy_ecs::hierarchy::{ChildOf, Children};
use bevy_ecs::prelude::*;
use bevy_ecs::world::CommandQueue;
use bevy_tasks::{ComputeTaskPool, TaskPoolBuilder};
use std::collections::HashSet;
use std::time::Instant;

#[derive(Component, Clone, Copy, Default)]
struct Pos {
    x: f32,
    y: f32,
    z: f32,
}

#[derive(Component, Clone, Copy, Default)]
struct Vel {
    x: f32,
    y: f32,
    z: f32,
}

#[derive(Component, Clone, Copy, Default)]
struct WorldPos {
    x: f32,
    y: f32,
    z: f32,
}

#[derive(Component, Clone, Copy, Default)]
struct DataVal(f32);

#[derive(Component, Clone, Copy, Default)]
struct Blob4(f32);
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct Blob12([f32; 3]);
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct Blob32([f32; 8]);
#[derive(Component, Clone, Copy, Default)]
struct Blob64([f32; 16]);

#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
#[component(storage = "SparseSet")]
struct SparseTagData {
    a: u64,
    b: u64,
}

#[derive(Component, Default)]
struct LikesTargets(Vec<Entity>);

#[derive(Component)]
struct HierTag;

#[derive(Component)]
struct SensorTag;

/* Benchmark 21: 24-component complex entity (~416 B/entity, Hot/Medium/Cold) */
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct RotQuat {
    x: f32,
    y: f32,
    z: f32,
    w: f32,
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct Scale {
    x: f32,
    y: f32,
    z: f32,
}
#[derive(Component, Clone, Copy, Default)]
struct AabbExt {
    x: f32,
    y: f32,
    z: f32,
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct Health {
    cur: f32,
    max: f32,
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct Stamina {
    cur: f32,
    max: f32,
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct Cooldown {
    cur: f32,
    dur: f32,
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct AiState {
    state: u32,
    target: u32,
}
#[derive(Component, Clone, Copy, Default)]
struct Inventory {
    slots: [f32; 16],
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct QuestFlags {
    bits: [u64; 4],
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct LootTable {
    weights: [f32; 8],
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct DialogueRef {
    a: u64,
    b: u64,
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct AudioMeta {
    v: [f32; 4],
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct NetSync {
    a: u64,
    b: u64,
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct DebugTag {
    a: u64,
    b: u64,
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct Faction {
    v: [u32; 4],
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct Crafting {
    v: [u32; 4],
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct Equipment {
    v: [u32; 4],
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct StatusFx {
    v: [f32; 4],
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct PathCache {
    v: [f32; 4],
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct AnimMeta {
    v: [f32; 4],
}
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct SaveMeta {
    a: u64,
    b: u64,
}

#[derive(Bundle)]
struct ComplexEntity24Bundle {
    pos: Pos,
    vel: Vel,
    world_pos: WorldPos,
    rot_quat: RotQuat,
    scale: Scale,
    aabb_ext: AabbExt,
    health: Health,
    stamina: Stamina,
    cooldown: Cooldown,
    ai_state: AiState,
    inventory: Inventory,
    quest_flags: QuestFlags,
    loot_table: LootTable,
    dialogue_ref: DialogueRef,
    audio_meta: AudioMeta,
    net_sync: NetSync,
    debug_tag: DebugTag,
    faction: Faction,
    crafting: Crafting,
    equipment: Equipment,
    status_fx: StatusFx,
    path_cache: PathCache,
    anim_meta: AnimMeta,
    save_meta: SaveMeta,
}

const _: () = {
    assert!(std::mem::size_of::<Pos>() == 12);
    assert!(std::mem::size_of::<Vel>() == 12);
    assert!(std::mem::size_of::<WorldPos>() == 12);
    assert!(std::mem::size_of::<RotQuat>() == 16);
    assert!(std::mem::size_of::<Scale>() == 12);
    assert!(std::mem::size_of::<AabbExt>() == 12);
    assert!(std::mem::size_of::<Health>() == 8);
    assert!(std::mem::size_of::<Stamina>() == 8);
    assert!(std::mem::size_of::<Cooldown>() == 8);
    assert!(std::mem::size_of::<AiState>() == 8);
    assert!(std::mem::size_of::<Inventory>() == 64);
    assert!(std::mem::size_of::<QuestFlags>() == 32);
    assert!(std::mem::size_of::<LootTable>() == 32);
    assert!(std::mem::size_of::<DialogueRef>() == 16);
    assert!(std::mem::size_of::<AudioMeta>() == 16);
    assert!(std::mem::size_of::<NetSync>() == 16);
    assert!(std::mem::size_of::<DebugTag>() == 16);
    assert!(std::mem::size_of::<Faction>() == 16);
    assert!(std::mem::size_of::<Crafting>() == 16);
    assert!(std::mem::size_of::<Equipment>() == 16);
    assert!(std::mem::size_of::<StatusFx>() == 16);
    assert!(std::mem::size_of::<PathCache>() == 16);
    assert!(std::mem::size_of::<AnimMeta>() == 16);
    assert!(std::mem::size_of::<SaveMeta>() == 16);
};

macro_rules! def_tags {
    ($($name:ident),*) => { $(#[derive(Component)] struct $name;)* };
}
def_tags!(
    T0, T1, T2, T3, T4, T5, T6, T7, T8, T9, T10, T11, T12, T13, T14, T15, T16, T17, T18, T19, T20,
    T21, T22, T23, T24, T25
);

#[inline(always)]
fn xorshift32(s: &mut u32) -> u32 {
    let mut x = *s;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *s = x;
    x
}

fn median_us(samples: &mut [f64]) -> f64 {
    samples.sort_by(|a, b| a.partial_cmp(b).unwrap());
    samples[samples.len() / 2]
}

fn emit_bench(name: &str, us: f64, chk: f64) {
    println!("BENCH {} {:.4} {:.6}", name, us, chk);
}

fn emit_bench_packets(name: &str, us: f64, chk: f64, packets: u64, bytes: u64) {
    let kib = bytes as f64 / 1024.0;
    println!(
        "BENCH {} {:.4} {:.6} packets={} bytes={} kib_frame={:.2}",
        name, us, chk, packets, bytes, kib
    );
}

/* Identical Cody-Waite + minimax sincos polynomial used across all 3 engines (bench 05) */
#[inline(always)]
fn fast_sincos(x: f32) -> (f32, f32) {
    let k = (x * 0.63661977236758134308f32).round_ties_even();
    let r = k.mul_add(
        -7.549789948768648e-8f32,
        k.mul_add(-4.837512969970703125e-4f32, k.mul_add(-1.5703125f32, x)),
    );
    let r2 = r * r;
    let s_poly = (r * r2).mul_add(
        r2.mul_add(
            r2.mul_add(-1.9515295891e-4f32, 8.3321608736e-3f32),
            -1.6666654611e-1f32,
        ),
        r,
    );
    let c_poly = r2.mul_add(
        r2.mul_add(
            r2.mul_add(
                r2.mul_add(2.443315711809948e-5f32, -1.388731625493765e-3f32),
                4.166664568298827e-2f32,
            ),
            -0.5f32,
        ),
        1.0f32,
    );
    let q = k as i32;
    let swap = (q & 1) != 0;
    let sr = if swap { c_poly } else { s_poly };
    let cr = if swap { s_poly } else { c_poly };
    let s = if (q & 2) != 0 { -sr } else { sr };
    let c = if ((q + 1) & 2) != 0 { -cr } else { cr };
    (s, c)
}

fn bench_01_simple_insert_10k() {
    let mut samples = Vec::with_capacity(15);
    let mut sink: u64 = 0;
    let mut chk = 0.0f64;
    for r in 0..15 {
        let mut world = World::new();
        let t0 = Instant::now();
        for i in 0..10000usize {
            let e = world
                .spawn((
                    Pos {
                        x: i as f32 * 0.01,
                        y: i as f32 * 0.02,
                        z: i as f32 * 0.03,
                    },
                    Vel {
                        x: 1.0,
                        y: -0.5,
                        z: 0.25,
                    },
                ))
                .id();
            sink = sink.wrapping_add(e.to_bits());
        }
        samples.push(t0.elapsed().as_nanos() as f64 / 1e3);
        if r == 14 {
            let mut q = world.query::<&Pos>();
            chk = q.iter(&world).map(|p| p.x as f64).sum();
            if sink == 0 {
                chk = -1.0;
            }
        }
    }
    emit_bench("01_simple_insert_10k", median_us(&mut samples), chk);
}

fn bench_02_batch_insert_10k() {
    let pos_in: Vec<Pos> = (0..10000)
        .map(|i| Pos {
            x: i as f32 * 0.01,
            y: i as f32 * 0.02,
            z: i as f32 * 0.03,
        })
        .collect();
    let vel_in: Vec<Vel> = vec![
        Vel {
            x: 1.0,
            y: -0.5,
            z: 0.25,
        };
        10000
    ];
    let mut samples = Vec::with_capacity(21);
    let mut chk = 0.0f64;
    for r in 0..21 {
        let mut world = World::new();
        let t0 = Instant::now();
        let mut ents = Vec::with_capacity(10000);
        ents.extend(world.spawn_batch(pos_in.iter().copied().zip(vel_in.iter().copied())));
        samples.push(t0.elapsed().as_nanos() as f64 / 1e3);
        if r == 20 {
            chk = ents
                .iter()
                .map(|&e| world.get::<Pos>(e).unwrap().x as f64)
                .sum();
        }
    }
    emit_bench("02_batch_insert_10k", median_us(&mut samples), chk);
}

fn bench_03_simple_iter_10k() {
    let mut world = World::new();
    world.spawn_batch((0..10000).map(|i| {
        (
            Pos {
                x: i as f32 * 0.01,
                y: i as f32 * 0.02,
                z: i as f32 * 0.03,
            },
            Vel {
                x: 1.0,
                y: -0.5,
                z: 0.25,
            },
        )
    }));
    let mut q = world.query::<(&mut Pos, &Vel)>();
    for _ in 0..50 {
        for (mut ps, vs) in q.contiguous_iter_mut(&mut world).unwrap() {
            let ps_s: &mut [Pos] = &mut *ps;
            for (p, v) in ps_s.iter_mut().zip(vs.iter()) {
                p.x += v.x * 0.016;
                p.y += v.y * 0.016;
                p.z += v.z * 0.016;
            }
        }
    }
    let iters = 2000;
    let t0 = Instant::now();
    for _ in 0..iters {
        for (mut ps, vs) in q.contiguous_iter_mut(&mut world).unwrap() {
            let ps_s: &mut [Pos] = &mut *ps;
            for (p, v) in ps_s.iter_mut().zip(vs.iter()) {
                p.x += v.x * 0.016;
                p.y += v.y * 0.016;
                p.z += v.z * 0.016;
            }
        }
    }
    let avg = t0.elapsed().as_nanos() as f64 / iters as f64 / 1e3;
    let chk: f64 = q.iter(&world).map(|(p, _)| p.x as f64).sum();
    emit_bench("03_simple_iter_10k", avg, chk);
}

fn bench_04_frag_iter_26x64() {
    let mut world = World::new();
    macro_rules! spawn_tag {
        ($t:ident) => {
            for i in 0..64 {
                world.spawn((DataVal(1.0 + i as f32 * 0.01), $t));
            }
        };
    }
    spawn_tag!(T0);
    spawn_tag!(T1);
    spawn_tag!(T2);
    spawn_tag!(T3);
    spawn_tag!(T4);
    spawn_tag!(T5);
    spawn_tag!(T6);
    spawn_tag!(T7);
    spawn_tag!(T8);
    spawn_tag!(T9);
    spawn_tag!(T10);
    spawn_tag!(T11);
    spawn_tag!(T12);
    spawn_tag!(T13);
    spawn_tag!(T14);
    spawn_tag!(T15);
    spawn_tag!(T16);
    spawn_tag!(T17);
    spawn_tag!(T18);
    spawn_tag!(T19);
    spawn_tag!(T20);
    spawn_tag!(T21);
    spawn_tag!(T22);
    spawn_tag!(T23);
    spawn_tag!(T24);
    spawn_tag!(T25);

    let mut q = world.query::<&mut DataVal>();
    for _ in 0..50 {
        for mut ds in q.contiguous_iter_mut(&mut world).unwrap() {
            for d in (&mut *ds).iter_mut() {
                d.0 *= 1.0001;
            }
        }
    }
    let iters = 5000;
    let t0 = Instant::now();
    for _ in 0..iters {
        for mut ds in q.contiguous_iter_mut(&mut world).unwrap() {
            for d in (&mut *ds).iter_mut() {
                d.0 *= 1.0001;
            }
        }
    }
    let avg = t0.elapsed().as_nanos() as f64 / iters as f64 / 1e3;
    let chk: f64 = q.iter(&world).map(|d| d.0 as f64).sum();
    emit_bench("04_frag_iter_26x64", avg, chk);
}

fn bench_05_heavy_math_10k() {
    let mut world = World::new();
    world.spawn_batch((0..10000).map(|i| {
        (
            Pos {
                x: i as f32 * 0.01,
                y: i as f32 * 0.02,
                z: i as f32 * 0.03,
            },
            Vel {
                x: 1.0,
                y: -0.5,
                z: 0.25,
            },
            WorldPos::default(),
        )
    }));
    let mut q = world.query::<(&mut Pos, &Vel, &mut WorldPos)>();
    for _ in 0..20 {
        for (mut ps, vs, mut wps) in q.contiguous_iter_mut(&mut world).unwrap() {
            let ps_s: &mut [Pos] = &mut *ps;
            let wps_s: &mut [WorldPos] = &mut *wps;
            for ((p, v), wp) in ps_s.iter_mut().zip(vs.iter()).zip(wps_s.iter_mut()) {
                p.x = v.x.mul_add(0.016, p.x);
                p.y = v.y.mul_add(0.016, p.y);
                p.z = v.z.mul_add(0.016, p.z);
                let (s, c) = fast_sincos(p.x.mul_add(0.1, p.y * 0.05));
                wp.x = p.x.mul_add(c, -(p.z * s));
                wp.y = p.y;
                wp.z = p.x.mul_add(s, p.z * c);
            }
        }
    }
    let iters = 500;
    let t0 = Instant::now();
    for _ in 0..iters {
        for (mut ps, vs, mut wps) in q.contiguous_iter_mut(&mut world).unwrap() {
            let ps_s: &mut [Pos] = &mut *ps;
            let wps_s: &mut [WorldPos] = &mut *wps;
            for ((p, v), wp) in ps_s.iter_mut().zip(vs.iter()).zip(wps_s.iter_mut()) {
                p.x = v.x.mul_add(0.016, p.x);
                p.y = v.y.mul_add(0.016, p.y);
                p.z = v.z.mul_add(0.016, p.z);
                let (s, c) = fast_sincos(p.x.mul_add(0.1, p.y * 0.05));
                wp.x = p.x.mul_add(c, -(p.z * s));
                wp.y = p.y;
                wp.z = p.x.mul_add(s, p.z * c);
            }
        }
    }
    let avg = t0.elapsed().as_nanos() as f64 / iters as f64 / 1e3;
    let chk: f64 = q.iter(&world).map(|(_, _, wp)| wp.x as f64).sum();
    emit_bench("05_heavy_math_10k", avg, chk);
}

fn sys_sync_changed(mut q: Query<(&Pos, &mut WorldPos), Changed<Pos>>) -> f64 {
    let mut acc = 0.0f64;
    for (p, mut wp) in &mut q {
        wp.x = p.x;
        wp.y = p.y;
        wp.z = p.z;
        acc += wp.x as f64;
    }
    acc
}

fn sys_sync_changed_sensor(
    mut q: Query<(&Pos, &mut WorldPos), (Changed<Pos>, With<SensorTag>)>,
) -> f64 {
    let mut acc = 0.0f64;
    for (p, mut wp) in &mut q {
        wp.x = p.x;
        wp.y = p.y;
        wp.z = p.z;
        acc += wp.x as f64;
    }
    acc
}

fn run_sparse_changed_bench(name: &str, uniform_scatter: bool) {
    let mut world = World::new();
    let ents: Vec<Entity> = world
        .spawn_batch((0..10000).map(|i| {
            (
                Pos {
                    x: i as f32 * 0.01,
                    y: i as f32 * 0.02,
                    z: i as f32 * 0.03,
                },
                WorldPos::default(),
            )
        }))
        .collect();
    let mut sys1 = IntoSystem::into_system(sys_sync_changed);
    let mut sys2 = IntoSystem::into_system(sys_sync_changed);
    sys1.initialize(&mut world);
    sys2.initialize(&mut world);
    /* Initial full sync so all 10,000 entities have WorldPos == Pos */
    let _ = sys1.run((), &mut world);
    let _ = sys2.run((), &mut world);
    let mut qp = world.query::<&mut Pos>();

    let iters = 1000;
    let mut r1_acc = 0.0f64;
    let mut r2_acc = 0.0f64;
    let mut total_ns = 0.0f64;
    for k in 0..iters {
        let val = (k + 1) as f32 * 0.01;
        if !uniform_scatter {
            for &e in &ents[0..100] {
                if let Ok(mut p) = qp.get_mut(&mut world, e) {
                    p.x = val;
                    p.y = 1.0;
                    p.z = 2.0;
                }
            }
        } else {
            for idx in (0..10000).step_by(100) {
                if let Ok(mut p) = qp.get_mut(&mut world, ents[idx]) {
                    p.x = val;
                    p.y = 1.0;
                    p.z = 2.0;
                }
            }
        }
        let t0 = Instant::now();
        r1_acc += sys1.run((), &mut world).unwrap_or(0.0);
        r2_acc += sys2.run((), &mut world).unwrap_or(0.0);
        total_ns += t0.elapsed().as_nanos() as f64;
    }
    assert!(
        r1_acc > 0.0 && (r1_acc - r2_acc).abs() <= 1e-3 + 1e-5 * r1_acc.abs(),
        "ERROR {}: non-destructive reader mismatch r1={} r2={}",
        name,
        r1_acc,
        r2_acc
    );
    let chk: f64 = ents
        .iter()
        .map(|&e| world.get::<WorldPos>(e).unwrap().x as f64)
        .sum();
    emit_bench(name, (total_ns / iters as f64) / 1e3, chk);
}

fn bench_06_sparse_changed_2rdrs() {
    run_sparse_changed_bench("06_sparse_changed_2rdrs", false);
}

fn propagate_hierarchy_idiomatic<F: bevy_ecs::query::QueryFilter>(
    world: &mut World,
    q_roots: &mut QueryState<(Entity, &Pos, Option<&Children>), F>,
    q_nodes: &mut QueryState<(&Pos, &mut WorldPos, Option<&Children>)>,
    root_buf: &mut Vec<(Entity, Pos)>,
    stack: &mut Vec<(Entity, Pos)>,
) {
    root_buf.clear();
    stack.clear();
    for (e, p, _) in q_roots.iter(world) {
        root_buf.push((e, *p));
    }
    for &(re, rp) in root_buf.iter() {
        if let Ok((_, mut wp, kids)) = q_nodes.get_mut(world, re) {
            wp.x = rp.x;
            wp.y = rp.y;
            wp.z = rp.z;
            if let Some(ch) = kids {
                for c in ch.iter() {
                    stack.push((c, rp));
                }
            }
        }
    }
    while let Some((e, parent_wp)) = stack.pop() {
        if let Ok((p, mut wp, kids)) = q_nodes.get_mut(world, e) {
            let cur = Pos {
                x: parent_wp.x + p.x,
                y: parent_wp.y + p.y,
                z: parent_wp.z + p.z,
            };
            wp.x = cur.x;
            wp.y = cur.y;
            wp.z = cur.z;
            if let Some(ch) = kids {
                for c in ch.iter() {
                    stack.push((c, cur));
                }
            }
        }
    }
}

fn bench_07_hierarchy_4lvl_10k() {
    let mut world = World::new();
    let mut d0 = Vec::with_capacity(125);
    for _ in 0..125 {
        d0.push(
            world
                .spawn((
                    Pos {
                        x: 1.0,
                        y: 0.5,
                        z: -0.25,
                    },
                    WorldPos::default(),
                ))
                .id(),
        );
    }
    let mut d1 = Vec::with_capacity(625);
    for &p in &d0 {
        for c in 0..5 {
            d1.push(
                world
                    .spawn((
                        Pos {
                            x: 0.2 * c as f32,
                            y: 0.1,
                            z: 0.3,
                        },
                        WorldPos::default(),
                        ChildOf(p),
                    ))
                    .id(),
            );
        }
    }
    let mut d2 = Vec::with_capacity(3125);
    for &p in &d1 {
        for c in 0..5 {
            d2.push(
                world
                    .spawn((
                        Pos {
                            x: 0.1 * c as f32,
                            y: 0.2,
                            z: -0.1,
                        },
                        WorldPos::default(),
                        ChildOf(p),
                    ))
                    .id(),
            );
        }
    }
    let mut c3 = 0;
    for &p in &d2 {
        for _ in 0..2 {
            if c3 >= 6125 {
                break;
            }
            world.spawn((
                Pos {
                    x: 0.05,
                    y: 0.05,
                    z: 0.05,
                },
                WorldPos::default(),
                ChildOf(p),
            ));
            c3 += 1;
        }
    }
    let mut q_roots = world.query_filtered::<(Entity, &Pos, Option<&Children>), Without<ChildOf>>();
    let mut q_nodes = world.query::<(&Pos, &mut WorldPos, Option<&Children>)>();
    let mut root_buf = Vec::with_capacity(128);
    let mut stack = Vec::with_capacity(10000);
    for _ in 0..10 {
        propagate_hierarchy_idiomatic(&mut world, &mut q_roots, &mut q_nodes, &mut root_buf, &mut stack);
    }
    let iters = 200;
    let t0 = Instant::now();
    for _ in 0..iters {
        propagate_hierarchy_idiomatic(&mut world, &mut q_roots, &mut q_nodes, &mut root_buf, &mut stack);
    }
    let avg = t0.elapsed().as_nanos() as f64 / iters as f64 / 1e3;
    let mut q_sum = world.query::<&WorldPos>();
    let chk: f64 = q_sum.iter(&world).map(|wp| wp.x as f64).sum();
    emit_bench("07_hierarchy_4lvl_10k", avg, chk);
}

fn bench_08_add_remove_10k() {
    let mut world = World::new();
    let ents: Vec<Entity> = world
        .spawn_batch((0..10000).map(|i| Pos {
            x: i as f32 * 0.01,
            y: 0.0,
            z: 0.0,
        }))
        .collect();
    for _ in 0..5 {
        for &e in &ents {
            world.entity_mut(e).insert(Vel::default());
        }
        for &e in &ents {
            world.entity_mut(e).remove::<Vel>();
        }
    }
    let mut samples = Vec::with_capacity(21);
    for _ in 0..21 {
        let t0 = Instant::now();
        for &e in &ents {
            world.entity_mut(e).insert(Vel::default());
        }
        for &e in &ents {
            world.entity_mut(e).remove::<Vel>();
        }
        samples.push(t0.elapsed().as_nanos() as f64 / 1e3);
    }
    let mut qp = world.query::<&Pos>();
    let chk: f64 = qp.iter(&world).map(|p| p.x as f64).sum();
    emit_bench("08_add_remove_10k", median_us(&mut samples), chk);
}

fn bench_09_random_lookup_10k() {
    let mut world = World::new();
    let ents: Vec<Entity> = world
        .spawn_batch((0..10000).map(|i| Pos {
            x: i as f32 * 0.01,
            y: 1.0,
            z: 2.0,
        }))
        .collect();
    let mut rng = 0x12345678u32;
    let order: Vec<usize> = (0..10000)
        .map(|_| (xorshift32(&mut rng) % 10000) as usize)
        .collect();
    let mut q = world.query::<&Pos>();
    for _ in 0..20 {
        for &idx in &order {
            let _ = q.get(&world, ents[idx]).unwrap().x;
        }
    }
    let iters = 500;
    let mut acc = 0.0f64;
    let t0 = Instant::now();
    for _ in 0..iters {
        for &idx in &order {
            let p = q.get(&world, ents[idx]).unwrap();
            acc += (p.x + p.y + p.z) as f64;
        }
    }
    let avg = t0.elapsed().as_nanos() as f64 / iters as f64 / 1e3;
    emit_bench("09_random_lookup_10k", avg, acc);
}

fn run_parallel_bench(name: &str, n_entities: usize, warmup: usize, iters: usize) {
    ComputeTaskPool::get_or_init(|| TaskPoolBuilder::new().num_threads(6).build());
    let mut world = World::new();
    world.spawn_batch((0..n_entities).map(|i| {
        (
            Pos {
                x: i as f32 * 0.01,
                y: i as f32 * 0.02,
                z: i as f32 * 0.03,
            },
            Vel {
                x: 1.0,
                y: -0.5,
                z: 0.25,
            },
        )
    }));
    let mut q = world.query::<(&mut Pos, &Vel)>();
    for _ in 0..warmup {
        q.contiguous_par_iter_mut(&mut world)
            .unwrap()
            .for_each(|(mut ps, vs)| {
                let ps_s: &mut [Pos] = &mut *ps;
                for (p, v) in ps_s.iter_mut().zip(vs.iter()) {
                    p.x += v.x * 0.016;
                    p.y += v.y * 0.016;
                    p.z += v.z * 0.016;
                }
            });
    }
    let t0 = Instant::now();
    for _ in 0..iters {
        q.contiguous_par_iter_mut(&mut world)
            .unwrap()
            .for_each(|(mut ps, vs)| {
                let ps_s: &mut [Pos] = &mut *ps;
                for (p, v) in ps_s.iter_mut().zip(vs.iter()) {
                    p.x += v.x * 0.016;
                    p.y += v.y * 0.016;
                    p.z += v.z * 0.016;
                }
            });
    }
    let avg = t0.elapsed().as_nanos() as f64 / iters as f64 / 1e3;
    let chk: f64 = q.iter(&world).map(|(p, _)| p.x as f64).sum();
    emit_bench(name, avg, chk);
}

fn bench_10_parallel_iter_64k() {
    run_parallel_bench("10_parallel_iter_64k", 65536, 20, 400);
}

fn bench_11_dynamic_blobs_10k() {
    let mut world = World::new();
    for i in 0..10000usize {
        let mut b64 = Blob64([0.0; 16]);
        b64.0[0] = 0.5;
        let mut e = world.spawn((Blob4(1.0 + i as f32 * 0.001), b64));
        if (i & 1) == 0 {
            e.insert(Blob12([1.0, 2.0, 3.0]));
        }
        if (i & 2) == 0 {
            e.insert(Blob32([4.0; 8]));
        }
    }
    let mut q = world.query::<(&mut Blob4, &Blob64)>();
    for _ in 0..20 {
        for (mut a, b) in q.contiguous_iter_mut(&mut world).unwrap() {
            for (x, y) in (&mut *a).iter_mut().zip(b.iter()) {
                x.0 += y.0[0];
            }
        }
    }
    let iters = 500;
    let t0 = Instant::now();
    for _ in 0..iters {
        for (mut a, b) in q.contiguous_iter_mut(&mut world).unwrap() {
            for (x, y) in (&mut *a).iter_mut().zip(b.iter()) {
                x.0 += y.0[0];
            }
        }
    }
    let avg = t0.elapsed().as_nanos() as f64 / iters as f64 / 1e3;
    let chk: f64 = q.iter(&world).map(|(a, _)| a.0 as f64).sum();
    emit_bench("11_dynamic_blobs_10k", avg, chk);
}

fn bench_12_sparse_dontfrag_10k() {
    let mut world = World::new();
    let ents: Vec<Entity> = world
        .spawn_batch((0..10000).map(|i| {
            (
                Pos {
                    x: i as f32 * 0.01,
                    y: 0.0,
                    z: 0.0,
                },
                Vel {
                    x: 1.0,
                    y: 2.0,
                    z: 3.0,
                },
                WorldPos::default(),
            )
        }))
        .collect();
    for _ in 0..5 {
        for (i, &e) in ents.iter().enumerate() {
            world.entity_mut(e).insert(SparseTagData {
                a: i as u64,
                b: 7,
            });
        }
        for &e in &ents {
            world.entity_mut(e).remove::<SparseTagData>();
        }
    }
    let mut samples = Vec::with_capacity(21);
    let mut chk = 0u64;
    for k in 0..21u64 {
        let t0 = Instant::now();
        for (i, &e) in ents.iter().enumerate() {
            world.entity_mut(e).insert(SparseTagData {
                a: i as u64,
                b: k,
            });
        }
        for &e in &ents {
            chk = chk.wrapping_add(world.get::<SparseTagData>(e).unwrap().a);
        }
        for &e in &ents {
            world.entity_mut(e).remove::<SparseTagData>();
        }
        samples.push(t0.elapsed().as_nanos() as f64 / 1e3);
    }
    emit_bench(
        "12_sparse_dontfrag_10k",
        median_us(&mut samples),
        (chk & 0xFFFF) as f64,
    );
}

#[inline(always)]
fn add_likes(world: &mut World, srcs: &[Entity], tgts: &[Entity]) {
    for (i, &s) in srcs.iter().enumerate() {
        let mut lt = world.get_mut::<LikesTargets>(s).unwrap();
        lt.0.push(tgts[i % 2000]);
        lt.0.push(tgts[(i * 7 + 3) % 2000]);
    }
}

fn check_likes(world: &World, srcs: &[Entity], tgts: &[Entity], removed: usize) -> usize {
    let mut edges = 0;
    let mut sources = 0;
    for (j, &t) in tgts.iter().enumerate() {
        assert_eq!(world.get_entity(t).is_ok(), j >= removed, "13_mn target {j}");
    }
    for (i, &s) in srcs.iter().enumerate() {
        let targets = &world.get::<LikesTargets>(s).unwrap().0;
        let mut expected = 0;
        for j in [i % 2000, (i * 7 + 3) % 2000] {
            if j >= removed {
                assert!(targets.contains(&tgts[j]), "13_mn missing edge {i} -> {j}");
                expected += 1;
            }
        }
        assert_eq!(targets.len(), expected, "13_mn source {i}");
        edges += targets.len();
        if !targets.is_empty() {
            sources += 1;
        }
    }
    assert_eq!(edges, if removed == 0 { 20000 } else { 15000 });
    sources
}

fn bench_13_mn_relations_10k() {
    /* Bevy lacks native M:N pairs; idiomatic pattern is LikesTargets(Vec<Entity>) + manual retain */
    const ROUNDS: usize = 11;
    let mut samples = Vec::with_capacity(ROUNDS);
    let mut pre_cnt = 0;
    let mut post_cnt = 0;
    // Replay insertion alone after all 11 timed rounds to verify the original graph.
    for r in 0..=ROUNDS {
        let mut world = World::new();
        let tgts: Vec<Entity> = (0..2000).map(|_| world.spawn_empty().id()).collect();
        let srcs: Vec<Entity> = (0..10000)
            .map(|_| world.spawn(LikesTargets::default()).id())
            .collect();
        if r == ROUNDS {
            add_likes(&mut world, &srcs, &tgts);
            pre_cnt = check_likes(&world, &srcs, &tgts, 0);
            assert_eq!(pre_cnt, 10000);
            break;
        }
        let mut r_pre = 0u64;
        let t0 = Instant::now();
        add_likes(&mut world, &srcs, &tgts);
        let mut q = world.query::<&LikesTargets>();
        for lt in q.iter(&world) {
            if !lt.0.is_empty() {
                r_pre += 1;
            }
        }
        let dead: HashSet<Entity> = tgts[0..500].iter().copied().collect();
        for &t in &tgts[0..500] {
            world.despawn(t);
        }
        let mut qm = world.query::<&mut LikesTargets>();
        for mut lt in qm.iter_mut(&mut world) {
            lt.0.retain(|t| !dead.contains(t));
        }
        samples.push(t0.elapsed().as_nanos() as f64 / 1e3);
        assert_eq!(r_pre, 10000);
        post_cnt = check_likes(&world, &srcs, &tgts, 500);
        assert_eq!(post_cnt, 9290);
    }
    emit_bench(
        "13_mn_relations_10k",
        median_us(&mut samples),
        (pre_cnt + post_cnt) as f64,
    );
}

fn bench_14_deep_12lvl_dfs_10k() {
    let mut world = World::new();
    let mut all = Vec::with_capacity(10000);
    for _ in 0..833 {
        let mut par: Option<Entity> = None;
        for _ in 0..12 {
            let e = match par {
                Some(p) => world
                    .spawn((
                        Pos {
                            x: 1.0,
                            y: 0.25,
                            z: -0.1,
                        },
                        WorldPos::default(),
                        ChildOf(p),
                    ))
                    .id(),
                None => world
                    .spawn((
                        Pos {
                            x: 1.0,
                            y: 0.25,
                            z: -0.1,
                        },
                        WorldPos::default(),
                    ))
                    .id(),
            };
            all.push(e);
            par = Some(e);
        }
    }
    while all.len() < 10000 {
        all.push(
            world
                .spawn((
                    Pos {
                        x: 1.0,
                        y: 0.25,
                        z: -0.1,
                    },
                    WorldPos::default(),
                ))
                .id(),
        );
    }
    for k in 0..100 {
        let new_par = all[((k + 1) % 833) * 12 + 1];
        world.entity_mut(all[k * 12 + 6]).insert(ChildOf(new_par));
    }
    let mut q_roots = world.query_filtered::<(Entity, &Pos, Option<&Children>), Without<ChildOf>>();
    let mut q_nodes = world.query::<(&Pos, &mut WorldPos, Option<&Children>)>();
    let mut root_buf = Vec::with_capacity(1024);
    let mut stack = Vec::with_capacity(10000);
    for _ in 0..5 {
        propagate_hierarchy_idiomatic(&mut world, &mut q_roots, &mut q_nodes, &mut root_buf, &mut stack);
    }
    let iters = 100;
    let t0 = Instant::now();
    for _ in 0..iters {
        propagate_hierarchy_idiomatic(&mut world, &mut q_roots, &mut q_nodes, &mut root_buf, &mut stack);
    }
    let avg = t0.elapsed().as_nanos() as f64 / iters as f64 / 1e3;
    let mut q_sum = world.query::<&WorldPos>();
    let chk: f64 = q_sum.iter(&world).map(|wp| wp.x as f64).sum();
    emit_bench("14_deep_12lvl_dfs_10k", avg, chk);
}

fn bench_15_scale_iter_100k() {
    let mut world = World::new();
    world.spawn_batch((0..100000).map(|i| {
        (
            Pos {
                x: i as f32 * 0.01,
                y: i as f32 * 0.02,
                z: i as f32 * 0.03,
            },
            Vel {
                x: 1.0,
                y: -0.5,
                z: 0.25,
            },
        )
    }));
    let mut q = world.query::<(&mut Pos, &Vel)>();
    for _ in 0..20 {
        for (mut ps, vs) in q.contiguous_iter_mut(&mut world).unwrap() {
            let ps_s: &mut [Pos] = &mut *ps;
            for (p, v) in ps_s.iter_mut().zip(vs.iter()) {
                p.x += v.x * 0.016;
                p.y += v.y * 0.016;
                p.z += v.z * 0.016;
            }
        }
    }
    let iters = 300;
    let t0 = Instant::now();
    for _ in 0..iters {
        for (mut ps, vs) in q.contiguous_iter_mut(&mut world).unwrap() {
            let ps_s: &mut [Pos] = &mut *ps;
            for (p, v) in ps_s.iter_mut().zip(vs.iter()) {
                p.x += v.x * 0.016;
                p.y += v.y * 0.016;
                p.z += v.z * 0.016;
            }
        }
    }
    let avg = t0.elapsed().as_nanos() as f64 / iters as f64 / 1e3;
    let chk: f64 = q.iter(&world).map(|(p, _)| p.x as f64).sum();
    emit_bench("15_scale_iter_100k", avg, chk);
}

fn bench_16_scale_parallel_250k() {
    run_parallel_bench("16_scale_parallel_250k", 250000, 10, 150);
}

fn bench_17_sparse_changed_uniform_1pct() {
    run_sparse_changed_bench("17_sparse_changed_uniform_1pct", true);
}

fn bench_18_churn_spawn_despawn_50k() {
    const N: usize = 50000;
    const ROUNDS: usize = 11;
    let mut samples = Vec::with_capacity(ROUNDS);
    let mut ents = vec![Entity::PLACEHOLDER; N];
    let mut chk = 0.0f64;
    for _ in 0..ROUNDS {
        let mut world = World::new();
        let mut q = world.query::<(&Pos, &Vel)>();
        let t0 = Instant::now();
        for i in 0..N {
            ents[i] = world
                .spawn((
                    Pos {
                        x: i as f32 * 0.01,
                        y: 0.0,
                        z: 0.0,
                    },
                    Vel {
                        x: 1.0,
                        y: -0.5,
                        z: 0.25,
                    },
                ))
                .id();
        }
        for i in (0..N).step_by(2) {
            world.despawn(ents[i]);
        }
        for j in 0..(N / 2) {
            ents[j * 2] = world
                .spawn((
                    Pos {
                        x: (N + j) as f32 * 0.01,
                        y: 0.0,
                        z: 0.0,
                    },
                    Vel {
                        x: 1.0,
                        y: -0.5,
                        z: 0.25,
                    },
                ))
                .id();
        }
        let mut round_chk = 0.0f64;
        let mut alive = 0usize;
        for (p, _) in q.iter(&world) {
            round_chk += p.x as f64;
            alive += 1;
        }
        samples.push(t0.elapsed().as_nanos() as f64 / 1e3);
        assert_eq!(alive, N, "ERROR 18_churn: alive count mismatch");
        chk = round_chk;
    }
    emit_bench("18_churn_spawn_despawn_50k", median_us(&mut samples), chk);
}

fn bench_19_mixed_frame_sim_50k() {
    const N_MOVE: usize = 30000;
    const N_SENS: usize = 10000;
    const WARMUP: usize = 4;
    const FRAMES: usize = 100;

    let mut world = World::new();

    /* Group A: 30,000 moving entities (first 1,000 start with DataVal) */
    let mut moving = Vec::with_capacity(N_MOVE);
    for i in 0..N_MOVE {
        let p = Pos {
            x: i as f32 * 0.01,
            y: i as f32 * 0.02,
            z: i as f32 * 0.03,
        };
        let v = Vel {
            x: 1.0,
            y: -0.5,
            z: 0.25,
        };
        let e = if i < 1000 {
            world.spawn((p, v, DataVal(1.0))).id()
        } else {
            world.spawn((p, v)).id()
        };
        moving.push(e);
    }

    /* Group B: 10,000 4-level hierarchical entities */
    let mut d0 = Vec::with_capacity(125);
    for _ in 0..125 {
        d0.push(
            world
                .spawn((
                    Pos {
                        x: 1.0,
                        y: 0.5,
                        z: -0.25,
                    },
                    WorldPos::default(),
                    HierTag,
                ))
                .id(),
        );
    }
    let mut d1 = Vec::with_capacity(625);
    for &p in &d0 {
        for c in 0..5 {
            d1.push(
                world
                    .spawn((
                        Pos {
                            x: 0.2 * c as f32,
                            y: 0.1,
                            z: 0.3,
                        },
                        WorldPos::default(),
                        HierTag,
                        ChildOf(p),
                    ))
                    .id(),
            );
        }
    }
    let mut d2 = Vec::with_capacity(3125);
    for &p in &d1 {
        for c in 0..5 {
            d2.push(
                world
                    .spawn((
                        Pos {
                            x: 0.1 * c as f32,
                            y: 0.2,
                            z: -0.1,
                        },
                        WorldPos::default(),
                        HierTag,
                        ChildOf(p),
                    ))
                    .id(),
            );
        }
    }
    let mut c3 = 0;
    for &p in &d2 {
        for _ in 0..2 {
            if c3 >= 6125 {
                break;
            }
            world.spawn((
                Pos {
                    x: 0.05,
                    y: 0.05,
                    z: 0.05,
                },
                WorldPos::default(),
                HierTag,
                ChildOf(p),
            ));
            c3 += 1;
        }
    }

    /* Group C: 10,000 sparse-monitored sensor entities */
    let sensors: Vec<Entity> = world
        .spawn_batch((0..N_SENS).map(|i| {
            (
                Pos {
                    x: i as f32 * 0.01,
                    y: i as f32 * 0.02,
                    z: i as f32 * 0.03,
                },
                WorldPos::default(),
                SensorTag,
            )
        }))
        .collect();

    let mut q_move = world.query::<(&mut Pos, &Vel)>();
    let mut q_roots =
        world.query_filtered::<(Entity, &Pos, Option<&Children>), (With<HierTag>, Without<ChildOf>)>();
    let mut q_nodes = world.query::<(&Pos, &mut WorldPos, Option<&Children>)>();
    let mut q_pos_mut = world.query::<&mut Pos>();
    let mut sys_sens = IntoSystem::into_system(sys_sync_changed_sensor);
    sys_sens.initialize(&mut world);
    let _ = sys_sens.run((), &mut world);

    let mut root_buf = Vec::with_capacity(128);
    let mut stack = Vec::with_capacity(10000);
    let mut cmd_queue = CommandQueue::default();

    let mut sensor_sink = 0.0f64;
    let mut t0 = Instant::now();
    for f in 0..(WARMUP + FRAMES) {
        if f == WARMUP {
            t0 = Instant::now();
        }

        /* Phase 1: Integrate 30k moving entities */
        for (mut ps, vs) in q_move.contiguous_iter_mut(&mut world).unwrap() {
            let ps_s: &mut [Pos] = &mut *ps;
            for (p, v) in ps_s.iter_mut().zip(vs.iter()) {
                p.x += v.x * 0.016;
                p.y += v.y * 0.016;
                p.z += v.z * 0.016;
            }
        }

        /* Phase 2: Propagate 4-level hierarchy (10k) */
        propagate_hierarchy_idiomatic(
            &mut world,
            &mut q_roots,
            &mut q_nodes,
            &mut root_buf,
            &mut stack,
        );

        /* Phase 3: Mutate 1% rotating sensors (100 of 10k) + sparse changed read */
        let base = (f % 100) * 100;
        let val = (f + 1) as f32 * 0.01;
        for &e in &sensors[base..base + 100] {
            if let Ok(mut p) = q_pos_mut.get_mut(&mut world, e) {
                p.x = val;
                p.y = 1.0;
                p.z = 2.0;
            }
        }
        sensor_sink += sys_sens.run((), &mut world).unwrap_or(0.0);

        /* Phase 4: Push & flush 2,000 deferred structural commands on 2,000 distinct entities */
        {
            let mut commands = Commands::new(&mut cmd_queue, &world);
            if (f & 1) == 0 {
                for &e in &moving[0..1000] {
                    commands.entity(e).remove::<DataVal>();
                }
                for &e in &moving[1000..2000] {
                    commands.entity(e).insert(DataVal(1.0));
                }
            } else {
                for &e in &moving[0..1000] {
                    commands.entity(e).insert(DataVal(1.0));
                }
                for &e in &moving[1000..2000] {
                    commands.entity(e).remove::<DataVal>();
                }
            }
        }
        cmd_queue.apply(&mut world);
    }
    let avg = t0.elapsed().as_nanos() as f64 / FRAMES as f64 / 1e3;
    assert!(sensor_sink > 0.0, "ERROR 19_mixed: sensor_sink <= 0");

    let mut chk = 0.0f64;
    chk += q_move.iter(&world).map(|(p, _)| p.x as f64).sum::<f64>();
    let mut q_hier_sum = world.query_filtered::<&WorldPos, With<HierTag>>();
    chk += q_hier_sum.iter(&world).map(|wp| wp.x as f64).sum::<f64>();
    for &e in &sensors {
        chk += world.get::<WorldPos>(e).unwrap().x as f64;
    }
    let mut q_dv = world.query::<&DataVal>();
    chk += q_dv.iter(&world).count() as f64;

    emit_bench("19_mixed_frame_sim_50k", avg, chk);
}

fn bench_21_complex_entity_24comp_hot_cold_50k() {
    const N: usize = 50000;
    const WARMUP: usize = 10;
    const FRAMES: usize = 100;

    let mut world = World::new();
    world.spawn_batch((0..N).map(|i| {
        let mut inv = Inventory::default();
        inv.slots[0] = (i & 63) as f32 * 0.5;
        let mut qf = QuestFlags::default();
        qf.bits[0] = (i + 1) as u64;
        let mut lt = LootTable::default();
        lt.weights[0] = 1.0;
        let mut am = AudioMeta::default();
        am.v[0] = 1.0;
        let mut fac = Faction::default();
        fac.v[0] = (i & 7) as u32 + 1;
        let mut cr = Crafting::default();
        cr.v[0] = (i & 15) as u32 + 1;
        let mut eq = Equipment::default();
        eq.v[0] = (i & 31) as u32 + 1;
        let mut sfx = StatusFx::default();
        sfx.v[0] = 1.0;
        let mut pc = PathCache::default();
        pc.v[0] = 1.0;
        let mut anm = AnimMeta::default();
        anm.v[0] = 1.0;

        ComplexEntity24Bundle {
            pos: Pos {
                x: i as f32 * 0.01,
                y: i as f32 * 0.02,
                z: i as f32 * 0.03,
            },
            vel: Vel {
                x: 1.0,
                y: -0.5,
                z: 0.25,
            },
            world_pos: WorldPos::default(),
            rot_quat: RotQuat {
                x: 0.0,
                y: 0.0,
                z: 0.0,
                w: 1.0,
            },
            scale: Scale {
                x: 1.0,
                y: 1.0,
                z: 1.0,
            },
            aabb_ext: AabbExt {
                x: 0.5 + (i & 7) as f32 * 0.25,
                y: 1.0,
                z: 0.5,
            },
            health: Health {
                cur: 100.0 + (i & 31) as f32 * 0.5,
                max: 200.0,
            },
            stamina: Stamina {
                cur: 50.0 + (i & 15) as f32 * 0.25,
                max: 100.0,
            },
            cooldown: Cooldown { cur: 0.0, dur: 2.0 },
            ai_state: AiState {
                state: (i & 3) as u32,
                target: i as u32,
            },
            inventory: inv,
            quest_flags: qf,
            loot_table: lt,
            dialogue_ref: DialogueRef {
                a: (i + 1) as u64,
                b: 0,
            },
            audio_meta: am,
            net_sync: NetSync {
                a: (i + 1) as u64,
                b: 0,
            },
            debug_tag: DebugTag {
                a: (i + 1) as u64,
                b: 0,
            },
            faction: fac,
            crafting: cr,
            equipment: eq,
            status_fx: sfx,
            path_cache: pc,
            anim_meta: anm,
            save_meta: SaveMeta {
                a: (i + 1) as u64,
                b: 0,
            },
        }
    }));

    let mut q_hot = world.query::<(&mut Pos, &Vel, &mut WorldPos, &AabbExt)>();
    let mut q_med = world.query::<(&mut Health, &Stamina)>();
    let mut q_cold = world.query::<&mut Inventory>();

    let mut t0 = Instant::now();
    for f in 0..(WARMUP + FRAMES) {
        if f == WARMUP {
            t0 = Instant::now();
        }

        /* (a) 100% hot spatial/kinematic update across all 50,000 entities */
        for (mut ps, vs, mut wps, exts) in q_hot.contiguous_iter_mut(&mut world).unwrap() {
            let ps_s: &mut [Pos] = &mut *ps;
            let wps_s: &mut [WorldPos] = &mut *wps;
            for (((p, v), wp), ext) in ps_s
                .iter_mut()
                .zip(vs.iter())
                .zip(wps_s.iter_mut())
                .zip(exts.iter())
            {
                p.x += v.x * 0.016;
                p.y += v.y * 0.016;
                p.z += v.z * 0.016;
                wp.x = p.x + ext.x * 0.5;
                wp.y = p.y + ext.y * 0.5;
                wp.z = p.z + ext.z * 0.5;
            }
        }

        /* (b) 10% medium gameplay update (every 10th entity) */
        {
            let mut base = 0usize;
            for (mut hs, ss) in q_med.contiguous_iter_mut(&mut world).unwrap() {
                let hs_s: &mut [Health] = &mut *hs;
                let len = hs_s.len();
                let rem = base % 10;
                let mut i = if rem == 0 { 0 } else { 10 - rem };
                while i < len {
                    hs_s[i].cur += ss[i].cur * 0.001;
                    i += 10;
                }
                base += len;
            }
        }

        /* (c) 0.5% cold update (every 200th entity) */
        {
            let mut base = 0usize;
            for mut invs in q_cold.contiguous_iter_mut(&mut world).unwrap() {
                let inv_s: &mut [Inventory] = &mut *invs;
                let len = inv_s.len();
                let rem = base % 200;
                let mut i = if rem == 0 { 0 } else { 200 - rem };
                while i < len {
                    inv_s[i].slots[0] += 1.0;
                    i += 200;
                }
                base += len;
            }
        }
    }
    let avg = t0.elapsed().as_nanos() as f64 / FRAMES as f64 / 1e3;

    let mut chk = 0.0f64;
    let mut cnt_hot = 0usize;
    for (_, _, wp, _) in q_hot.iter(&world) {
        chk += wp.x as f64;
        cnt_hot += 1;
    }
    let mut cnt_med = 0usize;
    for (h, _) in q_med.iter(&world) {
        chk += h.cur as f64;
        cnt_med += 1;
    }
    let mut cnt_cold = 0usize;
    for inv in q_cold.iter(&world) {
        chk += inv.slots[0] as f64;
        cnt_cold += 1;
    }
    assert!(
        cnt_hot == N && cnt_med == N && cnt_cold == N,
        "ERROR 21_complex: counts {}/{}/{} != {}",
        cnt_hot,
        cnt_med,
        cnt_cold,
        N
    );

    emit_bench("21_complex_entity_24comp_hot_cold_50k", avg, chk);
}

/* =========================================================================
 * Benchmark 22: Incremental Spatial Broadphase + 2,000 Overlap Queries (50k)
 * ========================================================================= */
#[derive(Component, Clone, Copy, Default)]
struct HalfExtent {
    x: f32,
    y: f32,
    z: f32,
}

#[derive(Component, Clone, Copy, Default)]
struct SpatialSlot(u32);

const SP_N_ENTS: usize = 50000;
const SP_N_QUERIES: usize = 2000;
const SP_HASH_SIZE: usize = 1 << 17;
const SP_HASH_MASK: usize = SP_HASH_SIZE - 1;
const SP_CELL_SIZE: f32 = 4.0;
const SP_INV_CELL: f32 = 0.25;
const SP_FAT_MARGIN: f32 = 0.15;
const SP_MAX_NODES: usize = SP_N_ENTS * 8;

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct SpTightEntry {
    min_x: f32,
    min_y: f32,
    min_z: f32,
    max_x: f32,
    max_y: f32,
    max_z: f32,
    user_id: u32,
    stamp: u32,
}

const _: () = {
    assert!(std::mem::size_of::<SpTightEntry>() == 32);
};

#[derive(Clone, Copy, Default)]
struct SpFatEntry {
    fat_min_x: f32,
    fat_min_y: f32,
    fat_min_z: f32,
    fat_max_x: f32,
    fat_max_y: f32,
    fat_max_z: f32,
    cmin_x: i32,
    cmin_y: i32,
    cmin_z: i32,
    cmax_x: i32,
    cmax_y: i32,
    cmax_z: i32,
}

#[derive(Resource)]
struct BevySpatialGrid {
    tight: Vec<SpTightEntry>,
    fat: Vec<SpFatEntry>,
    cur_stamp: u32,
    bucket_head: Vec<i32>,
    node_slot: Vec<u32>,
    node_next: Vec<i32>,
    node_count: i32,
    free_head: i32,
}

impl BevySpatialGrid {
    fn new(n: usize) -> Self {
        Self {
            tight: vec![SpTightEntry::default(); n],
            fat: vec![SpFatEntry::default(); n],
            cur_stamp: 0,
            bucket_head: vec![-1; SP_HASH_SIZE],
            node_slot: vec![0; SP_MAX_NODES],
            node_next: vec![-1; SP_MAX_NODES],
            node_count: 0,
            free_head: -1,
        }
    }

    #[inline(always)]
    fn cell_coord(v: f32) -> i32 {
        (v * SP_INV_CELL).floor() as i32
    }

    #[inline(always)]
    fn cell_hash(cx: i32, cy: i32, cz: i32) -> usize {
        let h = (cx as u32).wrapping_mul(73856093)
            ^ (cy as u32).wrapping_mul(19349663)
            ^ (cz as u32).wrapping_mul(83492791);
        ((h ^ (h >> 16)) as usize) & SP_HASH_MASK
    }

    #[inline(always)]
    fn alloc_node(&mut self) -> i32 {
        if self.free_head >= 0 {
            let idx = self.free_head;
            self.free_head = self.node_next[idx as usize];
            return idx;
        }
        let idx = self.node_count;
        self.node_count += 1;
        idx
    }

    #[inline(always)]
    fn insert_cells(&mut self, s: usize, x0: i32, y0: i32, z0: i32, x1: i32, y1: i32, z1: i32) {
        let f = &mut self.fat[s];
        f.cmin_x = x0;
        f.cmin_y = y0;
        f.cmin_z = z0;
        f.cmax_x = x1;
        f.cmax_y = y1;
        f.cmax_z = z1;
        for cz in z0..=z1 {
            for cy in y0..=y1 {
                for cx in x0..=x1 {
                    let b = Self::cell_hash(cx, cy, cz);
                    let nidx = self.alloc_node();
                    self.node_slot[nidx as usize] = s as u32;
                    self.node_next[nidx as usize] = self.bucket_head[b];
                    self.bucket_head[b] = nidx;
                }
            }
        }
    }

    #[inline(always)]
    fn remove_cells(&mut self, s: usize) {
        let f = self.fat[s];
        let target = s as u32;
        for cz in f.cmin_z..=f.cmax_z {
            for cy in f.cmin_y..=f.cmax_y {
                for cx in f.cmin_x..=f.cmax_x {
                    let b = Self::cell_hash(cx, cy, cz);
                    let mut prev = -1i32;
                    let mut cur = self.bucket_head[b];
                    while cur >= 0 {
                        let cu = cur as usize;
                        if self.node_slot[cu] == target {
                            let nxt = self.node_next[cu];
                            if prev < 0 {
                                self.bucket_head[b] = nxt;
                            } else {
                                self.node_next[prev as usize] = nxt;
                            }
                            self.node_next[cu] = self.free_head;
                            self.free_head = cur;
                            break;
                        }
                        prev = cur;
                        cur = self.node_next[cu];
                    }
                }
            }
        }
    }

    fn insert(&mut self, s: usize, uid: u32, p: Pos, he: HalfExtent) {
        let (minx, maxx) = (p.x - he.x, p.x + he.x);
        let (miny, maxy) = (p.y - he.y, p.y + he.y);
        let (minz, maxz) = (p.z - he.z, p.z + he.z);
        let px = (maxx - minx) * SP_FAT_MARGIN + 1e-4;
        let py = (maxy - miny) * SP_FAT_MARGIN + 1e-4;
        let pz = (maxz - minz) * SP_FAT_MARGIN + 1e-4;
        self.tight[s] = SpTightEntry {
            min_x: minx,
            min_y: miny,
            min_z: minz,
            max_x: maxx,
            max_y: maxy,
            max_z: maxz,
            user_id: uid,
            stamp: 0,
        };
        let f = &mut self.fat[s];
        f.fat_min_x = minx - px;
        f.fat_min_y = miny - py;
        f.fat_min_z = minz - pz;
        f.fat_max_x = maxx + px;
        f.fat_max_y = maxy + py;
        f.fat_max_z = maxz + pz;
        let x0 = Self::cell_coord(f.fat_min_x);
        let y0 = Self::cell_coord(f.fat_min_y);
        let z0 = Self::cell_coord(f.fat_min_z);
        let x1 = Self::cell_coord(f.fat_max_x);
        let y1 = Self::cell_coord(f.fat_max_y);
        let z1 = Self::cell_coord(f.fat_max_z);
        self.insert_cells(s, x0, y0, z0, x1, y1, z1);
    }

    #[inline(always)]
    fn update(&mut self, s: usize, p: Pos, he: HalfExtent) {
        let (minx, maxx) = (p.x - he.x, p.x + he.x);
        let (miny, maxy) = (p.y - he.y, p.y + he.y);
        let (minz, maxz) = (p.z - he.z, p.z + he.z);
        let f = self.fat[s];
        if minx >= f.fat_min_x
            && maxx <= f.fat_max_x
            && miny >= f.fat_min_y
            && maxy <= f.fat_max_y
            && minz >= f.fat_min_z
            && maxz <= f.fat_max_z
        {
            let t = &mut self.tight[s];
            t.min_x = minx;
            t.min_y = miny;
            t.min_z = minz;
            t.max_x = maxx;
            t.max_y = maxy;
            t.max_z = maxz;
            return;
        }
        let t = &mut self.tight[s];
        let dx = ((minx + maxx) - (t.min_x + t.max_x)) * 0.5;
        let dy = ((miny + maxy) - (t.min_y + t.max_y)) * 0.5;
        let dz = ((minz + maxz) - (t.min_z + t.max_z)) * 0.5;
        t.min_x = minx;
        t.min_y = miny;
        t.min_z = minz;
        t.max_x = maxx;
        t.max_y = maxy;
        t.max_z = maxz;
        self.remove_cells(s);
        let px = (maxx - minx) * SP_FAT_MARGIN + 1e-4;
        let py = (maxy - miny) * SP_FAT_MARGIN + 1e-4;
        let pz = (maxz - minz) * SP_FAT_MARGIN + 1e-4;
        let vx = (dx.abs() * 2.0).min(SP_CELL_SIZE);
        let vy = (dy.abs() * 2.0).min(SP_CELL_SIZE);
        let vz = (dz.abs() * 2.0).min(SP_CELL_SIZE);
        let fm = &mut self.fat[s];
        fm.fat_min_x = minx - px - if dx < 0.0 { vx } else { 0.0 };
        fm.fat_max_x = maxx + px + if dx > 0.0 { vx } else { 0.0 };
        fm.fat_min_y = miny - py - if dy < 0.0 { vy } else { 0.0 };
        fm.fat_max_y = maxy + py + if dy > 0.0 { vy } else { 0.0 };
        fm.fat_min_z = minz - pz - if dz < 0.0 { vz } else { 0.0 };
        fm.fat_max_z = maxz + pz + if dz > 0.0 { vz } else { 0.0 };
        let x0 = Self::cell_coord(fm.fat_min_x);
        let y0 = Self::cell_coord(fm.fat_min_y);
        let z0 = Self::cell_coord(fm.fat_min_z);
        let x1 = Self::cell_coord(fm.fat_max_x);
        let y1 = Self::cell_coord(fm.fat_max_y);
        let z1 = Self::cell_coord(fm.fat_max_z);
        self.insert_cells(s, x0, y0, z0, x1, y1, z1);
    }

    #[inline(always)]
    fn query_aabb(
        &mut self,
        minx: f32,
        miny: f32,
        minz: f32,
        maxx: f32,
        maxy: f32,
        maxz: f32,
        out_ids: &mut [u32],
    ) -> usize {
        self.cur_stamp = self.cur_stamp.wrapping_add(1);
        let st = self.cur_stamp;
        let x0 = Self::cell_coord(minx);
        let y0 = Self::cell_coord(miny);
        let z0 = Self::cell_coord(minz);
        let x1 = Self::cell_coord(maxx);
        let y1 = Self::cell_coord(maxy);
        let z1 = Self::cell_coord(maxz);
        let mut cnt = 0usize;
        let max_out = out_ids.len();
        let tight = self.tight.as_mut_slice();
        for cz in z0..=z1 {
            for cy in y0..=y1 {
                for cx in x0..=x1 {
                    let b = Self::cell_hash(cx, cy, cz);
                    let mut cur = self.bucket_head[b];
                    while cur >= 0 {
                        let cu = cur as usize;
                        let s = self.node_slot[cu] as usize;
                        cur = self.node_next[cu];
                        let t = &mut tight[s];
                        if t.stamp == st {
                            continue;
                        }
                        t.stamp = st;
                        if t.min_x <= maxx
                            && t.max_x >= minx
                            && t.min_y <= maxy
                            && t.max_y >= miny
                            && t.min_z <= maxz
                            && t.max_z >= minz
                        {
                            if cnt < max_out {
                                out_ids[cnt] = t.user_id;
                                cnt += 1;
                            }
                        }
                    }
                }
            }
        }
        cnt
    }
}

fn sys_sync_spatial(
    q: Query<(&Pos, &HalfExtent, &SpatialSlot), Changed<Pos>>,
    mut grid: ResMut<BevySpatialGrid>,
) -> usize {
    let mut updated = 0usize;
    for (p, he, sp) in &q {
        grid.update(sp.0 as usize, *p, *he);
        updated += 1;
    }
    updated
}

fn bench_22_dirty_tile_broadphase_spatial_50k() {
    const N: usize = SP_N_ENTS;
    const BATCH: usize = 2500;
    const WARMUP: usize = 5;
    const FRAMES: usize = 30;

    let mut world = World::new();
    let mut grid = BevySpatialGrid::new(N);
    let mut rng = 0x5A17B221u32;
    let mut init_data = Vec::with_capacity(N);
    for i in 0..N {
        let p = Pos {
            x: (xorshift32(&mut rng) & 0xFFFFFF) as f32 * (200.0 / 16777216.0),
            y: (xorshift32(&mut rng) & 0xFFFFFF) as f32 * (200.0 / 16777216.0),
            z: (xorshift32(&mut rng) & 0xFFFFFF) as f32 * (200.0 / 16777216.0),
        };
        let he = HalfExtent {
            x: 0.5 + (xorshift32(&mut rng) & 0xFFFF) as f32 * (1.0 / 65536.0),
            y: 0.5 + (xorshift32(&mut rng) & 0xFFFF) as f32 * (1.0 / 65536.0),
            z: 0.5 + (xorshift32(&mut rng) & 0xFFFF) as f32 * (1.0 / 65536.0),
        };
        grid.insert(i, (i + 1) as u32, p, he);
        init_data.push((p, he, SpatialSlot(i as u32)));
    }
    let ents: Vec<Entity> = world.spawn_batch(init_data).collect();
    world.insert_resource(grid);

    let mut q_min = Vec::with_capacity(SP_N_QUERIES);
    let mut qrng = 0x9E3779B9u32;
    for _ in 0..SP_N_QUERIES {
        let qx = (xorshift32(&mut qrng) & 0xFFFFFF) as f32 * (196.0 / 16777216.0);
        let qy = (xorshift32(&mut qrng) & 0xFFFFFF) as f32 * (196.0 / 16777216.0);
        let qz = (xorshift32(&mut qrng) & 0xFFFFFF) as f32 * (196.0 / 16777216.0);
        q_min.push((qx, qy, qz));
    }

    let mut q_pos_mut = world.query::<&mut Pos>();
    let mut sys_sync = IntoSystem::into_system(sys_sync_spatial);
    sys_sync.initialize(&mut world);
    /* Consume initial Added/Changed ticks */
    let _ = sys_sync.run((), &mut world);

    let mut out_ids = [0u32; 512];
    let mut total_overlaps = 0u64;
    let mut id_sum = 0u64;
    let mut xor_sum = 0u64;
    let mut warmup_sink = 0u64;
    let mut t0 = Instant::now();

    for f in 0..(WARMUP + FRAMES) {
        if f == WARMUP {
            t0 = Instant::now();
        }
        let base = (f % 20) * BATCH;
        for &e in &ents[base..base + BATCH] {
            if let Ok(mut p) = q_pos_mut.get_mut(&mut world, e) {
                p.x += 0.05;
                p.y -= 0.03;
                p.z += 0.04;
            }
        }
        let updated = sys_sync.run((), &mut world).unwrap();
        assert_eq!(
            updated, BATCH,
            "ERROR 22_spatial: frame {} updated {} != {}",
            f, updated, BATCH
        );

        let mut g = world.resource_mut::<BevySpatialGrid>();
        for &(x0, y0, z0) in &q_min {
            let cnt = g.query_aabb(x0, y0, z0, x0 + 4.0, y0 + 4.0, z0 + 4.0, &mut out_ids);
            if f >= WARMUP {
                total_overlaps += cnt as u64;
                let mut qx = 0u64;
                for &uid in &out_ids[..cnt] {
                    let u = uid as u64;
                    id_sum += u;
                    qx ^= u;
                }
                xor_sum += qx;
            } else {
                warmup_sink += cnt as u64;
            }
        }
    }
    let avg = t0.elapsed().as_nanos() as f64 / FRAMES as f64 / 1e3;
    assert!(
        warmup_sink > 0 && total_overlaps > 0,
        "ERROR 22_spatial: zero overlaps"
    );
    let chk = total_overlaps as f64 + id_sum as f64 + xor_sum as f64;
    println!(
        "BENCH 22_dirty_tile_broadphase_spatial_50k {avg:.4} {chk:.6} overlaps={total_overlaps} id_sum={id_sum} xor_sum={xor_sum}"
    );
}

/* =========================================================================
 * Benchmark 23: Skeletal Hierarchy Skinning (2,000 Rigs x 64 Bones + Frustum)
 * ========================================================================= */
#[allow(dead_code)]
#[derive(Component, Clone, Copy, Default)]
struct AnimRigComp {
    time: f32,
    clip_id: u32,
    visible: u8,
}

#[derive(Component, Clone, Copy, Default)]
struct RigBoundsComp {
    min_x: f32,
    min_y: f32,
    min_z: f32,
    max_x: f32,
    max_y: f32,
    max_z: f32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct Mat3x4 {
    c0x: f32,
    c0y: f32,
    c0z: f32,
    c1x: f32,
    c1y: f32,
    c1z: f32,
    c2x: f32,
    c2y: f32,
    c2z: f32,
    c3x: f32,
    c3y: f32,
    c3z: f32,
}

const _: () = {
    assert!(std::mem::size_of::<Mat3x4>() == 48);
};

#[derive(Clone, Copy)]
struct FrustumPlane {
    nx: f32,
    ny: f32,
    nz: f32,
    d: f32,
}

#[inline(always)]
fn quat_trs_to_mat3x4(
    qx: f32,
    qy: f32,
    qz: f32,
    qw: f32,
    px: f32,
    py: f32,
    pz: f32,
    sx: f32,
    sy: f32,
    sz: f32,
) -> Mat3x4 {
    let (xx, yy, zz) = (qx * qx, qy * qy, qz * qz);
    let (xy, xz, yz) = (qx * qy, qx * qz, qy * qz);
    let (wx, wy, wz) = (qw * qx, qw * qy, qw * qz);
    Mat3x4 {
        c0x: (1.0 - 2.0 * (yy + zz)) * sx,
        c0y: (2.0 * (xy + wz)) * sx,
        c0z: (2.0 * (xz - wy)) * sx,
        c1x: (2.0 * (xy - wz)) * sy,
        c1y: (1.0 - 2.0 * (xx + zz)) * sy,
        c1z: (2.0 * (yz + wx)) * sy,
        c2x: (2.0 * (xz + wy)) * sz,
        c2y: (2.0 * (yz - wx)) * sz,
        c2z: (1.0 - 2.0 * (xx + yy)) * sz,
        c3x: px,
        c3y: py,
        c3z: pz,
    }
}

#[inline(always)]
fn mat3x4_mul(p: Mat3x4, l: Mat3x4) -> Mat3x4 {
    Mat3x4 {
        c0x: p.c0x * l.c0x + p.c1x * l.c0y + p.c2x * l.c0z,
        c0y: p.c0y * l.c0x + p.c1y * l.c0y + p.c2y * l.c0z,
        c0z: p.c0z * l.c0x + p.c1z * l.c0y + p.c2z * l.c0z,
        c1x: p.c0x * l.c1x + p.c1x * l.c1y + p.c2x * l.c1z,
        c1y: p.c0y * l.c1x + p.c1y * l.c1y + p.c2y * l.c1z,
        c1z: p.c0z * l.c1x + p.c1z * l.c1y + p.c2z * l.c1z,
        c2x: p.c0x * l.c2x + p.c1x * l.c2y + p.c2x * l.c2z,
        c2y: p.c0y * l.c2x + p.c1y * l.c2y + p.c2y * l.c2z,
        c2z: p.c0z * l.c2x + p.c1z * l.c2y + p.c2z * l.c2z,
        c3x: p.c0x * l.c3x + p.c1x * l.c3y + p.c2x * l.c3z + p.c3x,
        c3y: p.c0y * l.c3x + p.c1y * l.c3y + p.c2y * l.c3z + p.c3y,
        c3z: p.c0z * l.c3x + p.c1z * l.c3y + p.c2z * l.c3z + p.c3z,
    }
}

fn init_bench23_skeleton() -> ([i16; 64], [bool; 64]) {
    let mut parent = [-1i16; 64];
    for b in 1..=11 {
        parent[b] = (b - 1) as i16;
    }
    parent[12] = 5;
    for b in 13..=15 {
        parent[b] = (b - 1) as i16;
    }
    for fg in 0..5 {
        let base = 16 + fg * 2;
        parent[base] = 15;
        parent[base + 1] = base as i16;
    }
    parent[26] = 5;
    for b in 27..=29 {
        parent[b] = (b - 1) as i16;
    }
    for fg in 0..5 {
        let base = 30 + fg * 2;
        parent[base] = 29;
        parent[base + 1] = base as i16;
    }
    parent[40] = 0;
    for b in 41..=47 {
        parent[b] = (b - 1) as i16;
    }
    parent[48] = 0;
    for b in 49..=55 {
        parent[b] = (b - 1) as i16;
    }
    parent[56] = 2;
    for b in 57..=63 {
        parent[b] = (b - 1) as i16;
    }
    let mut is_leaf = [true; 64];
    for b in 1..64 {
        is_leaf[parent[b] as usize] = false;
    }
    (parent, is_leaf)
}

fn bench_23_skeletal_hierarchy_skinning_2k_rigs() {
    const N_RIGS: usize = 2000;
    const N_BONES: usize = 64;
    const WARMUP: usize = 5;
    const FRAMES: usize = 50;

    let (parent, is_leaf) = init_bench23_skeleton();

    let mut k0_px = [0.0f32; N_BONES];
    let mut k0_py = [0.0f32; N_BONES];
    let mut k0_pz = [0.0f32; N_BONES];
    let mut k1_px = [0.0f32; N_BONES];
    let mut k1_py = [0.0f32; N_BONES];
    let mut k1_pz = [0.0f32; N_BONES];
    let mut k0_qx = [0.0f32; N_BONES];
    let mut k0_qy = [0.0f32; N_BONES];
    let mut k0_qz = [0.0f32; N_BONES];
    let mut k0_qw = [0.0f32; N_BONES];
    let mut k1_qx = [0.0f32; N_BONES];
    let mut k1_qy = [0.0f32; N_BONES];
    let mut k1_qz = [0.0f32; N_BONES];
    let mut k1_qw = [0.0f32; N_BONES];
    let mut k0_sx = [1.0f32; N_BONES];
    let mut k0_sy = [1.0f32; N_BONES];
    let mut k0_sz = [1.0f32; N_BONES];
    let mut k1_sx = [1.0f32; N_BONES];
    let mut k1_sy = [1.0f32; N_BONES];
    let mut k1_sz = [1.0f32; N_BONES];

    for b in 0..N_BONES {
        if b == 0 {
            k1_px[b] = 0.1;
            k1_py[b] = 0.05;
            k1_pz[b] = -0.05;
        } else {
            k0_px[b] = 0.05 + (b & 3) as f32 * 0.02;
            k0_py[b] = 0.15;
            k0_pz[b] = ((b & 7) as i32 - 3) as f32 * 0.01;
            k1_px[b] = 0.06 + (b & 3) as f32 * 0.02;
            k1_py[b] = 0.16;
            k1_pz[b] = ((b & 7) as i32 - 3) as f32 * 0.01 + 0.02;
        }
        let qx0 = 0.05 * ((b % 5) as i32 - 2) as f32;
        let qy0 = 0.07 * ((b % 7) as i32 - 3) as f32;
        let qz0 = 0.03 * ((b % 3) as i32 - 1) as f32;
        let qw0 = 1.0f32;
        let inv0 = 1.0 / (qx0 * qx0 + qy0 * qy0 + qz0 * qz0 + qw0 * qw0).sqrt();
        k0_qx[b] = qx0 * inv0;
        k0_qy[b] = qy0 * inv0;
        k0_qz[b] = qz0 * inv0;
        k0_qw[b] = qw0 * inv0;

        let qx1 = 0.08 * (((b + 1) % 5) as i32 - 2) as f32;
        let qy1 = 0.06 * (((b + 2) % 7) as i32 - 3) as f32;
        let qz1 = -0.04 * (((b + 1) % 3) as i32 - 1) as f32;
        let qw1 = 0.95f32;
        let inv1 = 1.0 / (qx1 * qx1 + qy1 * qy1 + qz1 * qz1 + qw1 * qw1).sqrt();
        let sgn = if (b & 1) != 0 { -1.0f32 } else { 1.0f32 };
        k1_qx[b] = qx1 * inv1 * sgn;
        k1_qy[b] = qy1 * inv1 * sgn;
        k1_qz[b] = qz1 * inv1 * sgn;
        k1_qw[b] = qw1 * inv1 * sgn;

        k0_sx[b] = 1.0;
        k0_sy[b] = 1.0;
        k0_sz[b] = 1.0;
        k1_sx[b] = 1.0 + (b & 3) as f32 * 0.01;
        k1_sy[b] = 1.0;
        k1_sz[b] = 1.0 - (b & 3) as f32 * 0.005;
    }

    const INV_SQRT2: f32 = 0.7071067811865475244;
    let planes: [FrustumPlane; 6] = [
        FrustumPlane { nx: 0.0, ny: 0.0, nz: 1.0, d: -1.0 },
        FrustumPlane { nx: 0.0, ny: 0.0, nz: -1.0, d: 100.0 },
        FrustumPlane { nx: INV_SQRT2, ny: 0.0, nz: INV_SQRT2, d: 0.0 },
        FrustumPlane { nx: -INV_SQRT2, ny: 0.0, nz: INV_SQRT2, d: 0.0 },
        FrustumPlane { nx: 0.0, ny: INV_SQRT2, nz: INV_SQRT2, d: 0.0 },
        FrustumPlane { nx: 0.0, ny: -INV_SQRT2, nz: INV_SQRT2, d: 0.0 },
    ];

    let mut world = World::new();
    world.spawn_batch((0..N_RIGS).map(|i| {
        let (cx, cy, cz) = if (i % 5) < 3 {
            (
                (((i * 17) % 15) as i32 - 7) as f32,
                (((i * 13) % 9) as i32 - 4) as f32,
                10.0 + (i % 80) as f32,
            )
        } else {
            match (i / 5) & 3 {
                0 => (0.0, 0.0, -15.0),
                1 => (0.0, 0.0, 120.0),
                2 => (-120.0, 0.0, 30.0),
                _ => (120.0, 0.0, 30.0),
            }
        };
        (
            AnimRigComp {
                time: (i % 100) as f32 * 0.01,
                clip_id: 0,
                visible: 0,
            },
            RigBoundsComp {
                min_x: cx - 1.0,
                min_y: cy - 1.0,
                min_z: cz - 1.0,
                max_x: cx + 1.0,
                max_y: cy + 1.0,
                max_z: cz + 1.0,
            },
        )
    }));

    let mut q_cull = world.query::<(&mut AnimRigComp, &RigBoundsComp)>();
    let mut q_eval = world.query::<&AnimRigComp>();
    let mut palettes = vec![Mat3x4::default(); N_RIGS * N_BONES];

    let mut last_vis = 0usize;
    let mut t0 = Instant::now();
    for f in 0..(WARMUP + FRAMES) {
        if f == WARMUP {
            t0 = Instant::now();
        }

        /* Phase 1: Advance time + 6-plane frustum cull */
        for (mut rs, bds) in q_cull.contiguous_iter_mut(&mut world).unwrap() {
            let rs_s: &mut [AnimRigComp] = &mut *rs;
            for (r, bd) in rs_s.iter_mut().zip(bds.iter()) {
                let mut t = r.time + 0.016;
                if t >= 1.0 {
                    t -= 1.0;
                }
                r.time = t;
                let mut vis = 1u8;
                for pl in &planes {
                    let px = if pl.nx >= 0.0 { bd.max_x } else { bd.min_x };
                    let py = if pl.ny >= 0.0 { bd.max_y } else { bd.min_y };
                    let pz = if pl.nz >= 0.0 { bd.max_z } else { bd.min_z };
                    if pl.nx * px + pl.ny * py + pl.nz * pz + pl.d < 0.0 {
                        vis = 0;
                        break;
                    }
                }
                r.visible = vis;
            }
        }

        /* Phase 2: Evaluate visible rigs (64-bone topological NLERP + Mat3x4 palette) */
        let mut vis_idx = 0usize;
        for rs in q_eval.contiguous_iter(&world).unwrap() {
            for r in rs.iter() {
                if r.visible == 0 {
                    continue;
                }
                let alpha = r.time;
                let inv_a = 1.0 - alpha;
                let base_off = vis_idx * N_BONES;
                let out = &mut palettes[base_off..base_off + N_BONES];
                for b in 0..N_BONES {
                    let px = k0_px[b] * inv_a + k1_px[b] * alpha;
                    let py = k0_py[b] * inv_a + k1_py[b] * alpha;
                    let pz = k0_pz[b] * inv_a + k1_pz[b] * alpha;
                    let sx = k0_sx[b] * inv_a + k1_sx[b] * alpha;
                    let sy = k0_sy[b] * inv_a + k1_sy[b] * alpha;
                    let sz = k0_sz[b] * inv_a + k1_sz[b] * alpha;

                    let (q0x, q0y, q0z, q0w) = (k0_qx[b], k0_qy[b], k0_qz[b], k0_qw[b]);
                    let (mut q1x, mut q1y, mut q1z, mut q1w) =
                        (k1_qx[b], k1_qy[b], k1_qz[b], k1_qw[b]);
                    let dot = q0x * q1x + q0y * q1y + q0z * q1z + q0w * q1w;
                    if dot < 0.0 {
                        q1x = -q1x;
                        q1y = -q1y;
                        q1z = -q1z;
                        q1w = -q1w;
                    }
                    let mut qx = q0x * inv_a + q1x * alpha;
                    let mut qy = q0y * inv_a + q1y * alpha;
                    let mut qz = q0z * inv_a + q1z * alpha;
                    let mut qw = q0w * inv_a + q1w * alpha;
                    let inv_l = 1.0 / (qx * qx + qy * qy + qz * qz + qw * qw).sqrt();
                    qx *= inv_l;
                    qy *= inv_l;
                    qz *= inv_l;
                    qw *= inv_l;

                    let local = quat_trs_to_mat3x4(qx, qy, qz, qw, px, py, pz, sx, sy, sz);
                    let par = parent[b];
                    out[b] = if par < 0 {
                        local
                    } else {
                        mat3x4_mul(out[par as usize], local)
                    };
                }
                vis_idx += 1;
            }
        }
        last_vis = vis_idx;
        std::hint::black_box((palettes.as_ptr(), vis_idx));
    }
    let avg = t0.elapsed().as_nanos() as f64 / FRAMES as f64 / 1e3;
    assert_eq!(last_vis, 1200, "ERROR 23_anim: visible rig count mismatch");

    let mut chk = 0.0f64;
    for r in 0..last_vis {
        let pal = &palettes[r * N_BONES..(r + 1) * N_BONES];
        for b in 0..N_BONES {
            if is_leaf[b] {
                chk += pal[b].c0x as f64
                    + pal[b].c1y as f64
                    + pal[b].c2z as f64
                    + pal[b].c3x as f64;
            }
        }
    }
    emit_bench("23_skeletal_hierarchy_skinning_2k_rigs", avg, chk);
}

/* =========================================================================
 * Benchmark 24: ECS-to-GPU Scene Mirror (100k Renderables, 2% Move + 200 Churn)
 * ========================================================================= */
#[derive(Component, Clone, Copy, Default)]
struct RenderTransform {
    x: f32,
    y: f32,
    z: f32,
    yaw: f32,
    sx: f32,
    sy: f32,
    sz: f32,
}

#[derive(Component, Clone, Copy, Default)]
struct GpuRenderMeta {
    gpu_slot: u32,
    mesh_id: u32,
    mat_id: u32,
}

#[derive(Component)]
struct TransientTag;

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct DirtyXformPacket {
    c0x: f32,
    c0y: f32,
    c0z: f32,
    c1x: f32,
    c1y: f32,
    c1z: f32,
    c2x: f32,
    c2y: f32,
    c2z: f32,
    c3x: f32,
    c3y: f32,
    c3z: f32,
    bs_x: f32,
    bs_y: f32,
    bs_z: f32,
    bs_r: f32,
    gpu_slot: u32,
    mesh_asset_id: u32,
    material_id: u32,
    entity_id: u32,
}

const _: () = {
    assert!(std::mem::size_of::<DirtyXformPacket>() == 80);
};

#[derive(Resource)]
struct UploadRingRes {
    rings: [Vec<DirtyXformPacket>; 2],
    counts: [usize; 2],
    active_buf: usize,
}

fn sys_pack_dirty_xforms(
    q: Query<
        (Entity, &RenderTransform, &GpuRenderMeta),
        Or<(Changed<RenderTransform>, Added<RenderTransform>)>,
    >,
    mut ring: ResMut<UploadRingRes>,
) -> usize {
    let buf = ring.active_buf;
    let dst = &mut ring.rings[buf];
    let cap = dst.len();
    let mut emitted = 0usize;
    for (e, rt, gm) in &q {
        if emitted < cap {
            let (s, c) = fast_sincos(rt.yaw);
            let (sx, sy, sz) = (rt.sx, rt.sy, rt.sz);
            let rad = (sx * sx + sy * sy + sz * sz).sqrt() * 0.5;
            dst[emitted] = DirtyXformPacket {
                c0x: c * sx,
                c0y: 0.0,
                c0z: -s * sx,
                c1x: 0.0,
                c1y: sy,
                c1z: 0.0,
                c2x: s * sz,
                c2y: 0.0,
                c2z: c * sz,
                c3x: rt.x,
                c3y: rt.y,
                c3z: rt.z,
                bs_x: rt.x,
                bs_y: rt.y,
                bs_z: rt.z,
                bs_r: rad,
                gpu_slot: gm.gpu_slot,
                mesh_asset_id: gm.mesh_id,
                material_id: gm.mat_id,
                entity_id: (e.to_bits() & 0xFFFF_FFFF) as u32,
            };
            emitted += 1;
        }
    }
    ring.counts[buf] = emitted;
    emitted
}

fn bench_24_ecs_to_gpu_scene_mirror_100k() {
    const N_PERSIST: usize = 99900;
    const N_CHURN: usize = 100;
    const MUT_BATCH: usize = 2000;
    const WARMUP: usize = 5;
    const FRAMES: usize = 50;
    const RING_CAP: usize = 4096;

    let mut world = World::new();
    let persist: Vec<Entity> = world
        .spawn_batch((0..N_PERSIST).map(|i| {
            (
                RenderTransform {
                    x: i as f32 * 0.01,
                    y: (i & 255) as f32 * 0.1,
                    z: (i >> 8) as f32 * 0.1,
                    yaw: (i & 1023) as f32 * 0.006,
                    sx: 1.0 + (i & 7) as f32 * 0.05,
                    sy: 1.0,
                    sz: 1.0 + ((i >> 3) & 7) as f32 * 0.05,
                },
                GpuRenderMeta {
                    gpu_slot: i as u32,
                    mesh_id: (i & 15) as u32,
                    mat_id: (i & 63) as u32,
                },
            )
        }))
        .collect();

    let mut transient = Vec::with_capacity(N_CHURN);
    for j in 0..N_CHURN {
        let idx = N_PERSIST + j;
        transient.push(
            world
                .spawn((
                    RenderTransform {
                        x: idx as f32 * 0.01,
                        y: (idx & 255) as f32 * 0.1,
                        z: (idx >> 8) as f32 * 0.1,
                        yaw: (idx & 1023) as f32 * 0.006,
                        sx: 1.0 + (idx & 7) as f32 * 0.05,
                        sy: 1.0,
                        sz: 1.0 + ((idx >> 3) & 7) as f32 * 0.05,
                    },
                    GpuRenderMeta {
                        gpu_slot: idx as u32,
                        mesh_id: (idx & 15) as u32,
                        mat_id: (idx & 63) as u32,
                    },
                    TransientTag,
                ))
                .id(),
        );
    }

    world.insert_resource(UploadRingRes {
        rings: [
            vec![DirtyXformPacket::default(); RING_CAP],
            vec![DirtyXformPacket::default(); RING_CAP],
        ],
        counts: [0, 0],
        active_buf: 0,
    });

    let mut q_mut = world.query::<&mut RenderTransform>();
    let mut sys_pack = IntoSystem::into_system(sys_pack_dirty_xforms);
    sys_pack.initialize(&mut world);
    /* Initial full flush to clear initial Added/Changed ticks */
    let _ = sys_pack.run((), &mut world);

    let mut total_emitted = 0u64;
    let mut t0 = Instant::now();

    for f in 0..(WARMUP + FRAMES) {
        if f == WARMUP {
            t0 = Instant::now();
        }

        /* 1. Mutate 2% persistent entities (2,000 rotating 8-aligned batch) */
        let base = (f % 49) * MUT_BATCH;
        for &e in &persist[base..base + MUT_BATCH] {
            if let Ok(mut rt) = q_mut.get_mut(&mut world, e) {
                rt.x += 0.05;
                rt.y -= 0.02;
                rt.z += 0.03;
                rt.yaw += 0.015;
            }
        }

        /* 2. Despawn 100 & respawn 100 transient renderables */
        for &e in &transient {
            world.despawn(e);
        }
        transient.clear();
        for j in 0..N_CHURN {
            let idx = N_PERSIST + j;
            transient.push(
                world
                    .spawn((
                        RenderTransform {
                            x: idx as f32 * 0.01 + (f + 1) as f32 * 0.1,
                            y: (idx & 255) as f32 * 0.1,
                            z: (idx >> 8) as f32 * 0.1,
                            yaw: ((idx + f) & 1023) as f32 * 0.006,
                            sx: 1.0 + (idx & 7) as f32 * 0.05,
                            sy: 1.0,
                            sz: 1.0 + ((idx >> 3) & 7) as f32 * 0.05,
                        },
                        GpuRenderMeta {
                            gpu_slot: idx as u32,
                            mesh_id: (idx & 15) as u32,
                            mat_id: (idx & 63) as u32,
                        },
                        TransientTag,
                    ))
                    .id(),
            );
        }

        /* 3. Extract/pack all dirty entities sequentially write-only into UploadRing[f & 1] */
        world.resource_mut::<UploadRingRes>().active_buf = f & 1;
        let emitted = sys_pack.run((), &mut world).unwrap();
        if f >= WARMUP {
            total_emitted += emitted as u64;
        }
        let ring = world.resource::<UploadRingRes>();
        std::hint::black_box((ring.rings[f & 1].as_ptr(), emitted));
    }
    let avg = t0.elapsed().as_nanos() as f64 / FRAMES as f64 / 1e3;

    let ring = world.resource::<UploadRingRes>();
    assert!(
        total_emitted == (FRAMES as u64) * 2100
            && ring.counts[0] == 2100
            && ring.counts[1] == 2100,
        "ERROR 24_gpu_mirror: expected {} packets, got {} (r0={} r1={})",
        (FRAMES as u64) * 2100,
        total_emitted,
        ring.counts[0],
        ring.counts[1]
    );

    let mut chk = 0.0f64;
    for buf in 0..2 {
        for p in &ring.rings[buf][..ring.counts[buf]] {
            chk += p.c0x as f64 + p.c2z as f64 + p.c3x as f64;
        }
    }
    let pkts_per_frame = total_emitted / (FRAMES as u64);
    emit_bench_packets(
        "24_ecs_to_gpu_scene_mirror_100k",
        avg,
        chk,
        pkts_per_frame,
        pkts_per_frame * std::mem::size_of::<DirtyXformPacket>() as u64,
    );
}

fn should_run(only: Option<&str>, id: &str) -> bool {
    match only {
        None => true,
        Some(f) => f == id,
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut only_owned: Option<String> = None;
    let mut idx = 1;
    while idx < args.len() {
        if args[idx] == "--only" && idx + 1 < args.len() {
            only_owned = Some(args[idx + 1].clone());
            idx += 2;
        } else {
            idx += 1;
        }
    }
    let only = only_owned.as_deref();

    println!("# ENGINE bevy_ecs 0.20.1");
    if should_run(only, "01_simple_insert_10k") {
        bench_01_simple_insert_10k();
    }
    if should_run(only, "02_batch_insert_10k") {
        bench_02_batch_insert_10k();
    }
    if should_run(only, "03_simple_iter_10k") {
        bench_03_simple_iter_10k();
    }
    if should_run(only, "04_frag_iter_26x64") {
        bench_04_frag_iter_26x64();
    }
    if should_run(only, "05_heavy_math_10k") {
        bench_05_heavy_math_10k();
    }
    if should_run(only, "06_sparse_changed_2rdrs") {
        bench_06_sparse_changed_2rdrs();
    }
    if should_run(only, "07_hierarchy_4lvl_10k") {
        bench_07_hierarchy_4lvl_10k();
    }
    if should_run(only, "08_add_remove_10k") {
        bench_08_add_remove_10k();
    }
    if should_run(only, "09_random_lookup_10k") {
        bench_09_random_lookup_10k();
    }
    if should_run(only, "10_parallel_iter_64k") {
        bench_10_parallel_iter_64k();
    }
    if should_run(only, "11_dynamic_blobs_10k") {
        bench_11_dynamic_blobs_10k();
    }
    if should_run(only, "12_sparse_dontfrag_10k") {
        bench_12_sparse_dontfrag_10k();
    }
    if should_run(only, "13_mn_relations_10k") {
        bench_13_mn_relations_10k();
    }
    if should_run(only, "14_deep_12lvl_dfs_10k") {
        bench_14_deep_12lvl_dfs_10k();
    }
    if should_run(only, "15_scale_iter_100k") {
        bench_15_scale_iter_100k();
    }
    if should_run(only, "16_scale_parallel_250k") {
        bench_16_scale_parallel_250k();
    }
    if should_run(only, "17_sparse_changed_uniform_1pct") {
        bench_17_sparse_changed_uniform_1pct();
    }
    if should_run(only, "18_churn_spawn_despawn_50k") {
        bench_18_churn_spawn_despawn_50k();
    }
    if should_run(only, "19_mixed_frame_sim_50k") {
        bench_19_mixed_frame_sim_50k();
    }
    if should_run(only, "21_complex_entity_24comp_hot_cold_50k") {
        bench_21_complex_entity_24comp_hot_cold_50k();
    }
    if should_run(only, "22_dirty_tile_broadphase_spatial_50k") {
        bench_22_dirty_tile_broadphase_spatial_50k();
    }
    if should_run(only, "23_skeletal_hierarchy_skinning_2k_rigs") {
        bench_23_skeletal_hierarchy_skinning_2k_rigs();
    }
    if should_run(only, "24_ecs_to_gpu_scene_mirror_100k") {
        bench_24_ecs_to_gpu_scene_mirror_100k();
    }
}
