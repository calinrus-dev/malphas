//! Calls every declared export of the SDK libraries. `scripts/build_sdk.py` generates the
//! `extern` block from the headers; the `repr(C)` mirrors below are checked against them by size.
#![allow(non_camel_case_types, dead_code)]

use std::ffi::c_void;
use std::mem::{size_of, zeroed};
use std::ptr::{null, null_mut};

#[repr(C)]
struct MecsFieldDesc { offset: u32, size_bytes: u32 }
#[repr(C)]
struct MecsComponentDesc { name: *const u8, fields: *const MecsFieldDesc, field_count: u32, size_bytes: u32, align_bytes: u32, storage: u32 }
#[repr(C)]
struct MecsComponentInfo { size_bytes: u32, align_bytes: u32, storage: u32, field_count: u32, name: [u8; 32] }
#[repr(C)]
#[derive(Clone, Copy)]
struct MecsSlabView { entity_ids: *mut u64, columns: [*mut f32; 6], count: u32, arch_index: u32, slab_index: u32, reserved: u32 }
#[repr(C)]
struct MecsQuery { all: [u64; 4], any: [u64; 4], none: [u64; 4], changed_component: u32, changed_since: u32 }
#[repr(C)]
struct MecsSparseView { entity_ids: *const u64, data: *mut c_void, epochs: *const u32, count: u32, stride_bytes: u32 }
#[repr(C)]
struct MecsCommand { op: u32, component: u32, entity: u64, target: u64, data: *const c_void }
#[repr(C)]
struct MecsRelationQuery { source: u64, target: u64, relation: u32, reserved: u32 }
#[repr(C)]
#[derive(Clone, Copy)]
struct MphysBodyDesc { motion_type: u32, shape_kind: u32, pos: [f32; 3], vel: [f32; 3], half_extents: [f32; 3], mass: f32, restitution: f32, friction: f32, pad0: u32, user_entity_id: u64 }
#[repr(C)]
struct MphysHit { body_handle: u64, distance_or_toi: f32, pos: [f32; 3], normal: [f32; 3], hit: u32 }
#[repr(C)]
struct MphysCharMoveDesc { pos: [f32; 3], desired_move: [f32; 3], radius: f32, half_height: f32, step_height: f32, max_slope_cos: f32, skin_width: f32, grounded_in: u32 }
#[repr(C)]
struct MphysCharMoveResult { pos: [f32; 3], ground_normal: [f32; 3], ground_body: u64, grounded: u32, pad0: u32 }
#[repr(C)]
struct MphysSoaView { columns: [*mut f32; 6], high_water: u32, body_count: u32 }
#[repr(C)]
struct MphysBodyInfo { user_entity_id: u64, motion_type: u32, shape_kind: u32, flags: u32, half_extents: [f32; 3], mass: f32, restitution: f32, friction: f32, linear_damping: f32, angular_damping: f32, reserved: u32 }
#[repr(C)]
struct MphysStats { body_count: u32, awake_count: u32, sleeping_count: u32, pair_count: u32, contact_count: u32, reserved: [u32; 3] }
#[repr(C)]
struct MphysCapsuleSweep { start: [f32; 3], end: [f32; 3], radius: f32, half_height: f32, ignore_body: u64 }
#[repr(C)]
#[derive(Clone, Copy)]
struct MphysEvent { kind: u32, began: u32, user_entity_a: u64, user_entity_b: u64, pos: [f32; 3], normal: [f32; 3], impulse: f32, penetration: f32, row_a: u32, row_b: u32 }
#[repr(C)]
struct MphysBodyColumns { columns: [*mut c_void; 16], high_water: u32, body_count: u32 }
#[repr(C)]
struct MnavAgentShape { radius: f32, height: f32, step_height: f32 }
#[repr(C)]
struct MnavCrowdView { pos_xz: *const f32, vel_xz: *const f32, path_count: *const i32, path_cursor: *const i32, count: u32, max_agents: u32 }

include!(env!("SDK_FFI_RS"));

const INVALID: u64 = u64::MAX;

fn name(s: &'static [u8]) -> *const u8 {
    assert_eq!(s.last(), Some(&0));
    s.as_ptr()
}

unsafe fn ecs() {
    assert_eq!(mecs_abi_version(), 1);
    let w = mecs_world_create(256, null(), null());
    assert!(!w.is_null());
    let pos = [1.0f32, 2.0, 3.0];
    let mut out = [0.0f32; 3];
    let a = mecs_spawn(w, 0, pos.as_ptr(), null());
    assert_eq!(mecs_spawn(w, 0, [f32::NAN; 3].as_ptr(), null()), INVALID);
    let mut ids = [0u64; 8];
    assert_eq!(mecs_spawn_batch(w, 2, 8, ids.as_mut_ptr()), 8);
    assert!(mecs_is_alive(w, a) == 1 && mecs_entity_count(w) == 9 && mecs_archetype_count(w) >= 2);
    assert_eq!(mecs_set_pos(w, a, [4.0f32, 5.0, 6.0].as_ptr()), 0);
    assert_eq!(mecs_get_pos(w, a, out.as_mut_ptr()), 0);
    assert_eq!(out, [4.0, 5.0, 6.0]);

    assert_eq!(size_of::<MecsComponentDesc>(), 32);
    let fields = [MecsFieldDesc { offset: 0, size_bytes: 4 }, MecsFieldDesc { offset: 4, size_bytes: 4 }];
    let uv = MecsComponentDesc { name: name(b"uv\0"), fields: fields.as_ptr(), field_count: 2, size_bytes: 8, align_bytes: 4, storage: 1 };
    let note = MecsComponentDesc { name: name(b"note\0"), fields: null(), field_count: 0, size_bytes: 4, align_bytes: 4, storage: 2 };
    let cid = mecs_register_component(w, &uv) as u32;
    let sparse = mecs_register_component(w, &note) as u32;
    assert_eq!(mecs_find_component(w, name(b"uv\0")), cid as i32);
    let mut info: MecsComponentInfo = zeroed();
    assert_eq!(mecs_get_component_info(w, cid, &mut info), 0);
    assert!(info.size_bytes == 8 && info.field_count == 2 && &info.name[..3] == b"uv\0");

    let value = [7.0f32, 8.0];
    let mut got = [0.0f32; 2];
    let got_ptr = got.as_mut_ptr().cast::<c_void>();
    assert_eq!(mecs_add_component(w, a, cid), 0);
    assert_eq!(mecs_has_component(w, a, cid), 1);
    assert_eq!(mecs_set_component(w, a, cid, value.as_ptr().cast()), 0);
    assert_eq!(mecs_get_component(w, a, cid, got_ptr), 0);
    assert_eq!(got, value);
    assert_eq!(mecs_set_component(w, a, sparse, value.as_ptr().cast()), 0);
    let mut sv: MecsSparseView = zeroed();
    assert_eq!(mecs_sparse_view(w, sparse, &mut sv), 0);
    assert_eq!(sv.count, 1);

    let mut mask = [0u64; 4];
    mask[(cid / 64) as usize] = 1 << (cid % 64);
    assert_eq!(mecs_spawn_archetype(w, mask.as_ptr(), 3, ids.as_mut_ptr()), 3);
    assert_eq!(size_of::<MecsSlabView>(), 72);
    let mut views = [zeroed::<MecsSlabView>(); 32];
    let total = mecs_iter_slabs(w, 1, views.as_mut_ptr(), 32);
    let mut query = MecsQuery { all: [1, 0, 0, 0], any: [0; 4], none: [0; 4], changed_component: 0, changed_since: 0 };
    assert_eq!(size_of::<MecsQuery>(), 104);
    assert_eq!(mecs_query_slabs(w, &query, views.as_mut_ptr(), 32), total as i32);
    query.all = mask;
    assert!(mecs_query_slabs(w, &query, views.as_mut_ptr(), 32) >= 1);
    let view = &views[0];
    assert!(!mecs_slab_column(w, view, cid, 1).is_null());
    let seen = mecs_epoch(w);
    assert_eq!(mecs_advance_epoch(w), seen + 1);
    assert_eq!(mecs_slab_changed_tiles(w, view, cid, seen), 0);
    assert_eq!(mecs_slab_mark_changed(w, view, cid), 0);
    assert_ne!(mecs_slab_changed_tiles(w, view, cid, seen), 0);

    assert_eq!(mecs_cmd_reserve(w), 0);
    let next = [9.0f32, 10.0];
    let cmd = MecsCommand { op: 5, component: cid, entity: a, target: 0, data: next.as_ptr().cast() };
    assert_eq!(size_of::<MecsCommand>(), 32);
    assert_eq!(mecs_cmd_push(w, 0, &cmd), 0);
    assert_eq!(mecs_cmd_flush(w), 1);
    assert_eq!(mecs_get_component(w, a, cid, got_ptr), 0);
    assert_eq!(got, next);

    let rel = mecs_register_relation(w, name(b"likes\0"), 0) as u32;
    assert_eq!(mecs_add_relation(w, a, rel, ids[0]), 0);
    assert_eq!(mecs_has_relation(w, a, rel, ids[0]), 1);
    let mut targets = [0u64; 4];
    let rq = MecsRelationQuery { source: a, target: 0, relation: rel, reserved: 0 };
    assert_eq!(mecs_query_relation(w, &rq, targets.as_mut_ptr(), 4), 1);
    assert_eq!(targets[0], ids[0]);
    assert_eq!(mecs_remove_relation(w, a, rel, ids[0]), 0);

    assert_eq!(mecs_set_parent(w, ids[0], a), 0);
    assert_eq!(mecs_set_parent(w, a, ids[0]), -24);
    let mut parent = 0u64;
    assert_eq!(mecs_get_parent(w, ids[0], &mut parent), 0);
    assert_eq!(parent, a);
    assert_eq!(mecs_update_world_positions(w), 0);
    assert_eq!(mecs_get_component(w, ids[0], 2, out.as_mut_ptr().cast()), 0);
    assert_eq!(out, [4.0, 5.0, 6.0]);

    let prefab = mecs_spawn(w, 1 << 5, pos.as_ptr(), null());
    assert_eq!(mecs_instantiate(w, prefab, 2, null_mut()), 2);
    let need = mecs_snapshot_bytes(w);
    let mut buf = vec![0u8; need as usize];
    let buf_ptr = buf.as_mut_ptr().cast::<c_void>();
    assert_eq!(mecs_snapshot_save(w, buf_ptr, need - 1), 0);
    assert_eq!(mecs_snapshot_save(w, buf_ptr, need), need);
    assert_eq!(mecs_remove_component(w, a, cid), 0);
    assert_eq!(mecs_despawn(w, a), 0);
    assert_eq!(mecs_despawn(w, a), -2);
    assert_eq!(mecs_snapshot_load(w, buf_ptr, need), 0);
    assert_eq!(mecs_is_alive(w, a), 1);
    assert_eq!(mecs_despawn_recursive(w, a), 2);
    assert_eq!(mecs_world_clear(w), 0);
    assert_eq!(mecs_entity_count(w), 0);
    mecs_world_destroy(w);
}

unsafe fn physics() {
    assert_eq!(mphys_abi_version(), 1);
    let need = mphys_world_required_bytes(64);
    let mut storage = vec![0xA5u8; need as usize];
    let w = mphys_world_create(64, storage.as_mut_ptr().cast(), need);
    assert!(!w.is_null());
    let (zero, up, down) = ([0.0f32; 3], [0.0f32, 1.0, 0.0], [0.0f32, -1.0, 0.0]);
    let identity = [0.0f32, 0.0, 0.0, 1.0];
    let (mut out, mut three, mut rot) = ([0.0f32; 3], [0.0f32; 3], [0.0f32; 4]);
    assert_eq!(mphys_set_gravity(w, [0.0f32, -10.0, 0.0].as_ptr()), 0);
    assert_eq!(mphys_get_gravity(w, out.as_mut_ptr()), 0);
    assert_eq!(out[1], -10.0);
    assert_eq!(mphys_set_sleep_thresholds(w, 0.5, 0.5, 1.0), 0);
    assert_eq!(mphys_get_sleep_thresholds(w, three.as_mut_ptr()), 0);
    assert_eq!(three, [0.5, 0.5, 1.0]);
    let (mut dt, mut sub, mut alpha) = (0.0f32, 0u32, 0.0f32);
    assert_eq!(mphys_set_fixed_step(w, 0.01, 4), 0);
    assert_eq!(mphys_get_fixed_step(w, &mut dt, &mut sub), 0);
    assert_eq!(sub, 4);

    assert_eq!(size_of::<MphysBodyDesc>(), 72);
    let mut floor: MphysBodyDesc = zeroed();
    floor.shape_kind = 3;
    floor.half_extents = [0.0, 3.0, 0.0];
    let mut ball: MphysBodyDesc = zeroed();
    ball.motion_type = 2;
    ball.pos = [0.0, 3.0, 0.0];
    ball.half_extents = [0.5; 3];
    ball.mass = 1.0;
    ball.user_entity_id = 9;
    let f = mphys_spawn_body(w, &floor);
    let b = mphys_spawn_body(w, &ball);
    assert_eq!(mphys_is_alive(w, b), 1);
    let mut info: MphysBodyInfo = zeroed();
    assert_eq!(size_of::<MphysBodyInfo>(), 56);
    assert_eq!(mphys_get_body_info(w, b, &mut info), 0);
    assert!(info.user_entity_id == 9 && info.mass == 1.0);
    assert_eq!(mphys_step(w, 0.01), 0);
    assert_eq!(mphys_advance(w, 0.025, &mut alpha), 2);
    assert_eq!(mphys_get_pos(w, b, out.as_mut_ptr()), 0);
    assert!(out[1] < 3.0);
    assert_eq!(mphys_get_pose(w, b, out.as_mut_ptr(), rot.as_mut_ptr()), 0);
    assert_eq!(mphys_get_interpolated_pose(w, b, three.as_mut_ptr(), rot.as_mut_ptr()), 0);
    assert_eq!(mphys_set_pos(w, b, ball.pos.as_ptr()), 0);
    assert_eq!(mphys_set_pose(w, b, ball.pos.as_ptr(), identity.as_ptr()), 0);
    assert_eq!(mphys_set_vel(w, b, up.as_ptr()), 0);
    assert_eq!(mphys_get_vel(w, b, out.as_mut_ptr()), 0);
    assert_eq!(out, up);
    assert_eq!(mphys_set_ang_vel(w, b, up.as_ptr()), 0);
    assert_eq!(mphys_get_ang_vel(w, b, out.as_mut_ptr()), 0);
    assert_eq!(out, up);
    assert_eq!(mphys_apply_impulse(w, b, up.as_ptr()), 0);
    assert_eq!(mphys_apply_impulse_at_point(w, b, up.as_ptr(), zero.as_ptr()), 0);
    assert_eq!(mphys_apply_angular_impulse(w, b, up.as_ptr()), 0);
    assert_eq!(mphys_apply_impulse(w, f, up.as_ptr()), -10);
    assert_eq!(mphys_set_damping(w, b, 0.0, 0.0), 0);
    assert_eq!(mphys_set_material(w, b, 0.5, 0.5), 0);
    assert_eq!(mphys_wake_body(w, b), 0);
    assert_eq!(mphys_is_sleeping(w, b), 0);
    assert_eq!(mphys_set_trigger(w, b, 0), 0);
    assert_eq!(mphys_set_vel(w, b, zero.as_ptr()), 0);

    let above = [0.0f32, 10.0, 0.0];
    let below = [0.0f32, -10.0, 0.0];
    let mut hit: MphysHit = zeroed();
    assert_eq!(mphys_raycast(w, above.as_ptr(), down.as_ptr(), 100.0, &mut hit), 1);
    assert_eq!(hit.body_handle, b);
    assert_eq!(mphys_raycast(w, above.as_ptr(), zero.as_ptr(), 100.0, &mut hit), -1);
    assert_eq!(mphys_sweep_sphere(w, above.as_ptr(), below.as_ptr(), 0.5, &mut hit), 1);
    let sweep = MphysCapsuleSweep { start: above, end: below, radius: 0.3, half_height: 0.5, ignore_body: b };
    assert_eq!(mphys_sweep_capsule(w, &sweep, &mut hit), 1);
    assert_eq!(hit.body_handle, f);
    let mut found = [0u64; 4];
    assert_eq!(mphys_overlap_sphere(w, ball.pos.as_ptr(), 1.0, found.as_mut_ptr(), 4), 1);
    let step = MphysCharMoveDesc { pos: [3.0, 3.0, 0.0], desired_move: [-6.0, 0.0, 0.0], radius: 0.3, half_height: 0.5, step_height: 0.3, max_slope_cos: 0.7, skin_width: 0.02, grounded_in: 0 };
    let mut blocked: MphysCharMoveResult = zeroed();
    let mut through: MphysCharMoveResult = zeroed();
    assert_eq!(mphys_move_character(w, &step, &mut blocked), 0);
    assert_eq!(mphys_move_character_ignoring(w, &step, b, &mut through), 0);
    assert!(blocked.pos[0] > 0.0 && through.pos[0] < -2.9);

    let mut soa: MphysSoaView = zeroed();
    let mut columns: MphysBodyColumns = zeroed();
    let mut stats: MphysStats = zeroed();
    assert_eq!(size_of::<MphysBodyColumns>(), 136);
    assert_eq!(mphys_soa_view(w, &mut soa), 0);
    assert_eq!(mphys_body_columns(w, &mut columns), 0);
    assert_eq!(columns.columns[0], soa.columns[0].cast());
    assert_eq!(mphys_get_stats(w, &mut stats), 0);
    assert!(stats.body_count == 2 && stats.awake_count == 1);
    let mut events: [MphysEvent; 4] = zeroed();
    assert_eq!(size_of::<MphysEvent>(), 64);
    assert_eq!(mphys_set_trigger(w, b, 1), 0);
    assert_eq!(mphys_set_pos(w, b, zero.as_ptr()), 0);
    assert_eq!(mphys_events(w, events.as_mut_ptr(), 4), 1);
    assert!(events[0].kind == 2 && events[0].user_entity_a == 9);
    assert_eq!(mphys_despawn_body(w, b), 0);
    assert_eq!(mphys_despawn_body(w, b), -2);
    assert_eq!(mphys_world_clear(w), 0);
    assert_eq!(mphys_is_alive(w, f), 0);
    mphys_world_destroy(w);
}

unsafe fn nav() {
    assert_eq!(mnav_abi_version(), 1);
    let mut grid_buf = vec![0xA5u8; mnav_grid_required_bytes(32, 32) as usize];
    let g = mnav_grid_create(32, 32, [0.0; 3].as_ptr(), 1.0, grid_buf.as_mut_ptr().cast(), grid_buf.len() as u64);
    let (start, goal) = ([4.5f32, 0.0, 4.5], [28.5f32, 0.0, 4.5]);
    assert_eq!(mnav_grid_block_aabb(g, [15.5, 0.0, 0.0].as_ptr(), [16.5, 2.0, 24.0].as_ptr(), &MnavAgentShape { radius: 0.4, height: 1.8, step_height: 0.3 }), 0);
    assert!(mnav_grid_build(g) == 0 && *mnav_grid_cells(g).add(16) == 0xFFFF_FF00);
    let (mut points, mut count) = ([[0.0f32; 3]; 8], 0);
    assert_eq!(mnav_find_path(g, start.as_ptr(), goal.as_ptr(), points[0].as_mut_ptr(), 8, &mut count), 0);
    assert_eq!(points[count as usize - 1], goal);
    let mut crowd_buf = vec![0xA5u8; mnav_crowd_required_bytes(2, 8) as usize];
    let c = mnav_crowd_create(2, 8, 2.5, 2.0, crowd_buf.as_mut_ptr().cast(), crowd_buf.len() as u64);
    assert!(mnav_crowd_add(c, start.as_ptr(), 0.4, 4.0) == 0 && mnav_crowd_set_goal(c, g, 0, goal.as_ptr()) == 0);
    assert!((0..1200).all(|_| mnav_crowd_step(c, g, 1.0 / 60.0) == 0));
    let mut view: MnavCrowdView = zeroed();
    assert_eq!(mnav_crowd_view(c, &mut view), 0);
    assert!((*view.pos_xz - goal[0]).abs() < 0.1 && *view.path_cursor == *view.path_count);
}

fn main() {
    unsafe {
        ecs();
        physics();
        nav();
    }
    println!("PASS SDK RUST | every export of the three libraries");
}
