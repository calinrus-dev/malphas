//! Calls every declared export of the ECS library. `scripts/build_sdk.py` generates the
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

fn main() {
    unsafe {
        ecs();
    }
    println!("PASS SDK RUST | every mecs export");
}
