//! Standalone Rust consumer linking directly against libmalphas_ecs & libmalphas_physics.
//! Iterates Mojo's 64B-aligned Planar SoA slabs zero-copy as native Rust `&mut [f32]` slices.

use std::ffi::c_void;
use std::ptr;
use std::slice;

const MECS_COMP_TRANSFORM: u64 = 1 << 0;
const MECS_COMP_VELOCITY: u64 = 1 << 1;

#[repr(C)]
#[derive(Clone, Copy)]
struct MecsSlabView {
    entity_ids: *mut u64,
    local_x: *mut f32,
    local_y: *mut f32,
    local_z: *mut f32,
    vel_x: *mut f32,
    vel_y: *mut f32,
    vel_z: *mut f32,
    count: u32,
    arch_index: u32,
    slab_index: u32,
    reserved: u32,
}

#[repr(C)]
struct MphysBodyDesc {
    motion_type: u32,
    shape_kind: u32,
    pos: [f32; 3],
    vel: [f32; 3],
    half_extents: [f32; 3],
    mass: f32,
    restitution: f32,
    friction: f32,
    pad0: u32,
    user_entity_id: u64,
}

#[repr(C)]
struct MphysHit {
    body_handle: u64,
    distance_or_toi: f32,
    pos: [f32; 3],
    normal: [f32; 3],
    hit: u32,
}

extern "C" {
    fn mecs_abi_version() -> u32;
    fn mecs_world_create(max_entities: u32, alloc_fn: *const c_void, free_fn: *const c_void) -> *mut c_void;
    fn mecs_world_destroy(world: *mut c_void);
    fn mecs_spawn_batch(world: *mut c_void, comp_mask: u64, count: u32, out_ids: *mut u64) -> u32;
    fn mecs_iter_slabs(world: *mut c_void, req_mask: u64, out_views: *mut MecsSlabView, max_views: u32) -> u32;
    fn mecs_get_pos(world: *mut c_void, entity_id: u64, out_pos3: *mut f32) -> i32;

    fn mphys_world_create(max_bodies: u32, ext_buf: *mut c_void, ext_bytes: u64) -> *mut c_void;
    fn mphys_world_destroy(world: *mut c_void);
    fn mphys_spawn_body(world: *mut c_void, desc: *const MphysBodyDesc) -> u64;
    fn mphys_raycast(world: *mut c_void, origin3: *const f32, dir3: *const f32, max_dist: f32, out_hit: *mut MphysHit) -> i32;
}

fn main() {
    unsafe {
        assert_eq!(mecs_abi_version(), 1);
        let w = mecs_world_create(4096, ptr::null(), ptr::null());
        assert!(!w.is_null());

        let n = 2000usize;
        let mut ids = vec![0u64; n];
        assert_eq!(mecs_spawn_batch(w, MECS_COMP_TRANSFORM | MECS_COMP_VELOCITY, n as u32, ids.as_mut_ptr()), n as u32);

        let empty_view = MecsSlabView {
            entity_ids: ptr::null_mut(),
            local_x: ptr::null_mut(), local_y: ptr::null_mut(), local_z: ptr::null_mut(),
            vel_x: ptr::null_mut(), vel_y: ptr::null_mut(), vel_z: ptr::null_mut(),
            count: 0, arch_index: 0, slab_index: 0, reserved: 0,
        };
        let mask = MECS_COMP_TRANSFORM | MECS_COMP_VELOCITY;
        let n_slabs = mecs_iter_slabs(w, mask, ptr::null_mut(), 0);
        assert!(n_slabs >= 1);
        let mut views = vec![empty_view; n_slabs as usize];
        assert_eq!(mecs_iter_slabs(w, mask, views.as_mut_ptr(), n_slabs), n_slabs);

        let mut total = 0usize;
        for v in &views {
            let cnt = v.count as usize;
            let lx = slice::from_raw_parts_mut(v.local_x, cnt);
            let vx = slice::from_raw_parts_mut(v.vel_x, cnt);
            for (x, dx) in lx.iter_mut().zip(vx.iter_mut()) {
                *dx = 3.0;
                *x += *dx * 0.5;
            }
            total += cnt;
        }
        assert_eq!(total, n);

        let mut pos = [0.0f32; 3];
        assert_eq!(mecs_get_pos(w, ids[0], pos.as_mut_ptr()), 0);
        assert!((pos[0] - 1.5).abs() < 1e-4);
        mecs_world_destroy(w);

        let pw = mphys_world_create(64, ptr::null_mut(), 0);
        assert!(!pw.is_null());
        let sphere = MphysBodyDesc {
            motion_type: 0, shape_kind: 0,
            pos: [0.0, 0.0, 5.0], vel: [0.0; 3], half_extents: [1.0; 3],
            mass: 0.0, restitution: 0.2, friction: 0.5, pad0: 0, user_entity_id: 0,
        };
        let h = mphys_spawn_body(pw, &sphere);
        let orig = [0.0f32, 0.0, 0.0];
        let dir = [0.0f32, 0.0, 1.0];
        let mut hit = MphysHit { body_handle: 0, distance_or_toi: 0.0, pos: [0.0; 3], normal: [0.0; 3], hit: 0 };
        assert_eq!(mphys_raycast(pw, orig.as_ptr(), dir.as_ptr(), 20.0, &mut hit), 1);
        assert_eq!(hit.body_handle, h);
        assert!((hit.distance_or_toi - 4.0).abs() < 1e-3);
        mphys_world_destroy(pw);

        println!("PASS SDK RUST | zero-copy &[mut f32] SoA {} ents + physics raycast d={:.2} OK", n, hit.distance_or_toi);
    }
}
