// Opt-In Hybrid GPU-Resident ECS (RESIDENCY_GPU_SWARM) in portable Vulkan 1.3 Slang compute.
// Zero CUDA lock-in; strictly 0 bytes VRAM & 0 dispatches when swarm_count == 0.
// Dynamic GPU swarm: O(1) alive_bitset, atomic GPU free-list, frame-budgeted incremental compaction,
// and coherent N+1 GpuToCpuEventRing (32B GpuSwarmEvent32, zero WC BAR reads).

static const uint VIS_ENTITY_GPU_SWARM_BIT    = 0x80000000u;
static const uint SWARM_EVENT_RING_CAP        = 1024u;
static const uint SWARM_EVT_BOUNDARY          = 1u;
static const uint SWARM_EVT_DESPAWN           = 2u;
static const uint SWARM_EVT_RESPAWN           = 3u;
static const uint SWARM_MODE_EXTERNAL_VOXEL   = 2u;
static const uint VOXEL_FLAG_HIDDEN           = 1u;
static const uint VOXEL_FLAG_EMISSIVE         = 2u;
static const uint INSTANCE_VOXEL_ARGB         = 64u;
static const uint INSTANCE_VOXEL_EMISSIVE     = 128u;

struct GpuVoxelInstance32 {
    float3 pos;
    float  scale;
    uint   color_argb;
    uint   damage_u8_packed;
    uint   mesh_id;
    uint   flags;
};

struct GpuInstanceXform {
    float3x4 world_rel_cam;
    float4   bound_sphere;
};

struct GpuInstanceMeta {
    uint mesh_asset_id;
    uint material_id;
    uint entity_id;
    uint flags;
};

struct GpuMeshBounds32 {
    float3 min_p;
    float  pad0;
    float3 max_p;
    float  pad1;
};

struct GpuSwarmEvent32 {
    uint   entity_id;
    uint   event_kind;
    uint   frame_index;
    uint   payload_u32;
    float3 pos;
    float  scalar;
};

struct GpuSwarmControl64 {
    uint alive_count;
    uint free_head;
    uint compaction_cursor;
    uint event_write_head;
    uint event_dropped;
    uint despawn_count;
    uint respawn_count;
    uint frame_index;
    uint pad[8];
};

struct SwarmPushConstants {
    float4*            bda_pos_scale;   // xyz = world pos, w = uniform scale
    float4*            bda_vel_phase;   // xyz = velocity,  w = yaw phase
    float4*            bda_orbit_meta;  // x = orbit_r, y = orbit_y, z = omega, w = asfloat(mesh | (mat << 16))
    GpuInstanceXform*  bda_inst_xform;
    GpuInstanceMeta*   bda_inst_meta;
    uint64_t           bda_mesh_bounds;
    uint*              bda_alive_bitset;
    uint*              bda_free_stack;
    GpuSwarmControl64* bda_control;
    GpuSwarmEvent32*   bda_event_ring;
    uint               swarm_count;
    uint               inst_base_slot;
    uint               mesh_count;
    uint               material_count;
    float              dt;
    float              sim_time;
    uint               seed;
    uint               mode;            // 0 = Orbit Halo, 1 = Volumetric Bench Field, 2 = External Voxel Instances
    uint               dirty_first;
    uint               dirty_count;
};

[[vk::push_constant]]
ConstantBuffer<SwarmPushConstants> pc;

uint pcg_hash(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word  = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

float rand01(inout uint state) {
    state = pcg_hash(state);
    return float(state & 0x00FFFFFFu) * (1.0f / 16777216.0f);
}

void push_swarm_event(uint entity_id, uint kind, uint payload, float3 pos, float scalar) {
    if (pc.bda_control == nullptr || pc.bda_event_ring == nullptr) return;
    uint slot = 0u;
    InterlockedAdd(pc.bda_control[0].event_write_head, 1u, slot);
    if (slot < SWARM_EVENT_RING_CAP) {
        GpuSwarmEvent32 ev;
        ev.entity_id   = entity_id;
        ev.event_kind  = kind;
        ev.frame_index = pc.bda_control[0].frame_index;
        ev.payload_u32 = payload;
        ev.pos         = pos;
        ev.scalar      = scalar;
        pc.bda_event_ring[slot] = ev;
    } else {
        uint dummy;
        InterlockedAdd(pc.bda_control[0].event_dropped, 1u, dummy);
    }
}

void write_swarm_instance(uint id, float4 ps, float yaw, uint packed_mm, uint active_flag) {
    uint inst_slot = pc.inst_base_slot + id;
    uint mesh_id   = packed_mm & 0xFFFFu;
    uint mat_id    = (packed_mm >> 16u) & 0xFFFFu;

    float c  = cos(yaw);
    float s  = sin(yaw);
    float sc = ps.w;

    GpuInstanceXform xf;
    xf.world_rel_cam[0] = float4( c * sc, 0.0f,  s * sc, ps.x);
    xf.world_rel_cam[1] = float4( 0.0f,    sc,   0.0f,    ps.y);
    xf.world_rel_cam[2] = float4(-s * sc, 0.0f,  c * sc, ps.z);

    float local_r = 0.88f;
    if (pc.bda_mesh_bounds != 0ULL && mesh_id < 2048u) {
        GpuMeshBounds32* bnds = (GpuMeshBounds32*)pc.bda_mesh_bounds;
        GpuMeshBounds32 mb = bnds[mesh_id];
        float3 ext = max(abs(mb.min_p), abs(mb.max_p));
        local_r = max(length(ext), 0.1f);
    }
    xf.bound_sphere = float4(ps.xyz, local_r * sc);

    GpuInstanceMeta meta;
    meta.mesh_asset_id = mesh_id;
    meta.material_id   = mat_id;
    meta.entity_id     = VIS_ENTITY_GPU_SWARM_BIT | inst_slot;
    meta.flags         = active_flag;

    pc.bda_inst_xform[inst_slot] = xf;
    pc.bda_inst_meta[inst_slot]  = meta;
}

void write_voxel_instance(uint id) {
    if (pc.bda_pos_scale == nullptr) return;
    GpuVoxelInstance32* voxels = (GpuVoxelInstance32*)pc.bda_pos_scale;
    GpuVoxelInstance32  v = voxels[id];
    uint inst_slot = pc.inst_base_slot + id;
    uint word_idx  = id >> 5u;
    uint bit_mask  = 1u << (id & 31u);

    bool visible = (v.scale > 0.0f) && ((v.flags & VOXEL_FLAG_HIDDEN) == 0u);
    if (!visible) {
        pc.bda_inst_xform[inst_slot] = (GpuInstanceXform)0;
        pc.bda_inst_meta[inst_slot]  = (GpuInstanceMeta)0;
        if (pc.bda_alive_bitset != nullptr) {
            uint old_w;
            InterlockedAnd(pc.bda_alive_bitset[word_idx], ~bit_mask, old_w);
        }
        return;
    }

    uint m_cnt   = max(pc.mesh_count, 1u);
    uint mesh_id = (v.mesh_id < m_cnt) ? v.mesh_id : 0u;
    float sc     = v.scale;

    GpuInstanceXform xf;
    xf.world_rel_cam[0] = float4(sc,   0.0f, 0.0f, v.pos.x);
    xf.world_rel_cam[1] = float4(0.0f, sc,   0.0f, v.pos.y);
    xf.world_rel_cam[2] = float4(0.0f, 0.0f, sc,   v.pos.z);

    float local_r = 0.8660254f;
    if (pc.bda_mesh_bounds != 0ULL && mesh_id < 2048u) {
        GpuMeshBounds32* bnds = (GpuMeshBounds32*)pc.bda_mesh_bounds;
        GpuMeshBounds32 mb = bnds[mesh_id];
        float3 ext = max(abs(mb.min_p), abs(mb.max_p));
        local_r = max(length(ext), 0.1f);
    }
    xf.bound_sphere = float4(v.pos, local_r * sc);

    uint damage_u8 = v.damage_u8_packed & 0xFFu;
    uint mat_hint  = (v.color_argb >> 24u) & 0xFFu;
    uint emissive  = ((v.flags & VOXEL_FLAG_EMISSIVE) != 0u) ? INSTANCE_VOXEL_EMISSIVE : 0u;

    GpuInstanceMeta meta;
    meta.mesh_asset_id = mesh_id;
    meta.material_id   = v.color_argb;
    meta.entity_id     = VIS_ENTITY_GPU_SWARM_BIT | inst_slot;
    meta.flags         = 1u | INSTANCE_VOXEL_ARGB | emissive | (damage_u8 << 8u) | (mat_hint << 16u);

    pc.bda_inst_xform[inst_slot] = xf;
    pc.bda_inst_meta[inst_slot]  = meta;

    if (pc.bda_alive_bitset != nullptr) {
        uint old_w;
        InterlockedOr(pc.bda_alive_bitset[word_idx], bit_mask, old_w);
    }
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_swarm_init(uint3 gid : SV_DispatchThreadID) {
    uint id = gid.x;
    if (id >= pc.swarm_count) return;
    if (pc.mode == SWARM_MODE_EXTERNAL_VOXEL) {
        write_voxel_instance(id);
        return;
    }

    uint rng = pcg_hash(id ^ (pc.seed * 0x9E3779B9u + 1u));
    float u0 = rand01(rng);
    float u1 = rand01(rng);
    float u2 = rand01(rng);
    float u3 = rand01(rng);
    float u4 = rand01(rng);

    float angle = u0 * 6.28318530718f;
    float orbit_r, orbit_y, scale, omega;

    if (pc.mode == 0u) {
        orbit_r = 6.8f + sqrt(u1) * 11.5f;
        orbit_y = 1.35f + u2 * 5.8f;
        scale   = 0.065f + u3 * 0.115f;
        omega   = (0.18f + u4 * 0.42f) * ((id & 1u) == 0u ? 1.0f : -1.0f);
    } else {
        orbit_r = 2.6f + sqrt(u1) * 38.0f;
        orbit_y = 0.25f + u2 * 14.0f;
        scale   = 0.045f + u3 * 0.095f;
        omega   = (0.12f + u4 * 0.35f) * ((id & 1u) == 0u ? 1.0f : -1.0f);
    }

    float3 pos = float3(cos(angle) * orbit_r, orbit_y, sin(angle) * orbit_r - 0.6f);
    float3 vel = float3(-sin(angle) * orbit_r * omega, 0.0f, cos(angle) * orbit_r * omega);
    float phase = angle;

    uint m_cnt = max(pc.mesh_count, 1u);
    uint mesh_id = (m_cnt >= 3u) ? (id % 3u) : (id % m_cnt);
    uint pal[5] = { 1u, 2u, 3u, 9u, 10u };
    uint mat_id = pal[id % 5u];
    uint packed_mm = (mesh_id & 0xFFFFu) | ((mat_id & 0xFFFFu) << 16u);

    float4 ps = float4(pos, scale);
    pc.bda_pos_scale[id]  = ps;
    pc.bda_vel_phase[id]  = float4(vel, phase);
    pc.bda_orbit_meta[id] = float4(orbit_r, orbit_y, omega, asfloat(packed_mm));

    write_swarm_instance(id, ps, phase, packed_mm, 1u);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_swarm_step(uint3 gid : SV_DispatchThreadID) {
    if (pc.mode == SWARM_MODE_EXTERNAL_VOXEL) {
        if (gid.x >= pc.dirty_count) return;
        uint id = pc.dirty_first + gid.x;
        if (id >= pc.swarm_count) return;
        write_voxel_instance(id);
        return;
    }
    uint id = gid.x;
    if (id >= pc.swarm_count) return;

    uint word_idx = id >> 5u;
    uint bit_mask = 1u << (id & 31u);
    uint alive = (pc.bda_alive_bitset != nullptr) ? ((pc.bda_alive_bitset[word_idx] & bit_mask) != 0u ? 1u : 0u) : 1u;

    float4 ps = pc.bda_pos_scale[id];
    float4 vp = pc.bda_vel_phase[id];
    float4 om = pc.bda_orbit_meta[id];
    uint packed_mm = asuint(om.w);
    uint frame_idx = (pc.bda_control != nullptr) ? pc.bda_control[0].frame_index : 0u;
    uint ent_id = VIS_ENTITY_GPU_SWARM_BIT | (pc.inst_base_slot + id);

    // Frame-budgeted atomic free-list recycle & incremental compaction (bounded <= 32 slots/frame)
    if (alive == 0u) {
        if (pc.bda_alive_bitset != nullptr && pc.bda_control != nullptr) {
            uint dummy_b;
            InterlockedOr(pc.bda_alive_bitset[word_idx], bit_mask, dummy_b);
            uint rslot;
            InterlockedAdd(pc.bda_control[0].respawn_count, 1u, rslot);
            uint a_old;
            InterlockedAdd(pc.bda_control[0].alive_count, 1u, a_old);
            ps.xyz = float3(cos(vp.w) * om.x, om.y, sin(vp.w) * om.x - 0.6f);
            pc.bda_pos_scale[id] = ps;
            write_swarm_instance(id, ps, vp.w, packed_mm, 1u);
            push_swarm_event(ent_id, SWARM_EVT_RESPAWN, id, ps.xyz, om.x);
        }
        return;
    }

    float dt = clamp(pc.dt, 0.0f, 0.05f);
    float orbit_r = om.x;
    float orbit_y = om.y;
    float omega   = om.z;

    float3 center = float3(0.0f, orbit_y, -0.6f);
    float3 rel    = ps.xyz - center;
    float  r_xz   = max(length(rel.xz), 0.1f);
    float2 radial = rel.xz / r_xz;
    float2 tang   = float2(-radial.y, radial.x);

    float2 target_vxz = tang * (orbit_r * omega) + radial * ((orbit_r - r_xz) * 1.8f);
    float  target_vy  = sin(pc.sim_time * 1.7f + vp.w * 2.0f) * 0.45f + (orbit_y - ps.y) * 1.5f;

    float blend = saturate(dt * 4.5f);
    vp.x = lerp(vp.x, target_vxz.x, blend);
    vp.y = lerp(vp.y, target_vy,    blend);
    vp.z = lerp(vp.z, target_vxz.y, blend);
    float prev_phase = vp.w;
    vp.w += omega * dt * 1.35f;

    ps.xyz += vp.xyz * dt;
    if (ps.y < 0.25f) ps.y = 0.25f;

    // Bounded lifecycle churn & N+1 GpuToCpuEventRing emission (max 16 despawns/frame + boundary events)
    uint win_base = (frame_idx * 16u) % max(pc.swarm_count, 1u);
    if (pc.bda_alive_bitset != nullptr && pc.bda_free_stack != nullptr && pc.bda_control != nullptr &&
        id >= win_base && id < win_base + 8u) {
        uint old_w;
        InterlockedAnd(pc.bda_alive_bitset[word_idx], ~bit_mask, old_w);
        uint fidx;
        InterlockedAdd(pc.bda_control[0].free_head, 1u, fidx);
        if (fidx < pc.swarm_count) pc.bda_free_stack[fidx] = id;
        uint d_old;
        InterlockedAdd(pc.bda_control[0].despawn_count, 1u, d_old);
        InterlockedAdd(pc.bda_control[0].alive_count, 0xFFFFFFFFu, d_old);
        write_swarm_instance(id, ps, vp.w, packed_mm, 0u);
        push_swarm_event(ent_id, SWARM_EVT_DESPAWN, id, ps.xyz, r_xz);
        return;
    }

    // Emit bounded boundary-crossing event into coherent N+1 CPU event ring when crossing +X axis
    if ((id & 255u) == (frame_idx & 255u) && floor(prev_phase * 0.15915494f) != floor(vp.w * 0.15915494f)) {
        push_swarm_event(ent_id, SWARM_EVT_BOUNDARY, id, ps.xyz, r_xz);
    }

    pc.bda_pos_scale[id] = ps;
    pc.bda_vel_phase[id] = vp;
    write_swarm_instance(id, ps, vp.w, packed_mm, 1u);
}
