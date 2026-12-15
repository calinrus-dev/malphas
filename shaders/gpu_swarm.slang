// Opt-In Hybrid GPU-Resident ECS (RESIDENCY_GPU_SWARM) in portable Vulkan 1.3 Slang compute.
// Zero CUDA lock-in; strictly 0 bytes VRAM & 0 dispatches when swarm_count == 0.
// Simulates up to 1,048,576 GPU-resident SoA entities directly into GpuInstanceXform/Meta
// with bit-31 entity IDs (0x80000000 | inst_idx) for unified 2-phase Hi-Z + Visibility Buffer picking.

static const uint VIS_ENTITY_GPU_SWARM_BIT = 0x80000000u;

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

struct SwarmPushConstants {
    float4*           bda_pos_scale;   // xyz = world pos, w = uniform scale
    float4*           bda_vel_phase;   // xyz = velocity,  w = yaw phase
    float4*           bda_orbit_meta;  // x = orbit_r, y = orbit_y, z = omega, w = asfloat(mesh | (mat << 16))
    GpuInstanceXform* bda_inst_xform;
    GpuInstanceMeta*  bda_inst_meta;
    uint64_t          bda_mesh_bounds;
    uint              swarm_count;
    uint              inst_base_slot;
    uint              mesh_count;
    uint              material_count;
    float             dt;
    float             sim_time;
    uint              seed;
    uint              mode;            // 0 = Sirius Gallery Orbit Halo, 1 = Dense Volumetric Bench Field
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

void write_swarm_instance(uint id, float4 ps, float yaw, uint packed_mm) {
    uint inst_slot = pc.inst_base_slot + id;
    uint mesh_id   = packed_mm & 0xFFFFu;
    uint mat_id    = (packed_mm >> 16u) & 0xFFFFu;

    float c = cos(yaw);
    float s = sin(yaw);
    float sc = ps.w;

    GpuInstanceXform xf;
    xf.world_rel_cam[0] = float4( c * sc, 0.0f,  s * sc, ps.x);
    xf.world_rel_cam[1] = float4( 0.0f,    sc,   0.0f,    ps.y);
    xf.world_rel_cam[2] = float4(-s * sc, 0.0f,  c * sc, ps.z);

    float local_r = 0.88f;
    if (pc.bda_mesh_bounds != 0ULL && mesh_id < 64u) {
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
    meta.flags         = 1u;

    pc.bda_inst_xform[inst_slot] = xf;
    pc.bda_inst_meta[inst_slot]  = meta;
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_swarm_init(uint3 gid : SV_DispatchThreadID) {
    uint id = gid.x;
    if (id >= pc.swarm_count) return;

    uint rng = pcg_hash(id ^ (pc.seed * 0x9E3779B9u + 1u));
    float u0 = rand01(rng);
    float u1 = rand01(rng);
    float u2 = rand01(rng);
    float u3 = rand01(rng);
    float u4 = rand01(rng);

    float angle = u0 * 6.28318530718f;
    float orbit_r, orbit_y, scale, omega;

    if (pc.mode == 0u) {
        // Architectural Gallery Orbit Halo: crystalline satellites orbiting outside courtyard perimeter
        orbit_r = 6.8f + sqrt(u1) * 11.5f;
        orbit_y = 1.35f + u2 * 5.8f;
        scale   = 0.065f + u3 * 0.115f;
        omega   = (0.18f + u4 * 0.42f) * ((id & 1u) == 0u ? 1.0f : -1.0f);
    } else {
        // Dense Volumetric Benchmark Field (100k..1M): spans front, behind gallery walls & wide frustum
        orbit_r = 2.6f + sqrt(u1) * 38.0f;
        orbit_y = 0.25f + u2 * 14.0f;
        scale   = 0.045f + u3 * 0.095f;
        omega   = (0.12f + u4 * 0.35f) * ((id & 1u) == 0u ? 1.0f : -1.0f);
    }

    float3 pos = float3(cos(angle) * orbit_r, orbit_y, sin(angle) * orbit_r - 0.6f);
    float3 vel = float3(-sin(angle) * orbit_r * omega, 0.0f, cos(angle) * orbit_r * omega);
    float phase = angle;

    // Pick diverse smooth meshes (spheres, polyhedra, torus/cube) & metallic/jewel PBR materials
    uint m_cnt = max(pc.mesh_count, 1u);
    uint mesh_id = (m_cnt >= 3u) ? (id % 3u) : (id % m_cnt);
    uint pal[5] = { 1u, 2u, 3u, 9u, 10u };
    uint mat_id = pal[id % 5u];
    uint packed_mm = (mesh_id & 0xFFFFu) | ((mat_id & 0xFFFFu) << 16u);

    float4 ps = float4(pos, scale);
    pc.bda_pos_scale[id]  = ps;
    pc.bda_vel_phase[id]  = float4(vel, phase);
    pc.bda_orbit_meta[id] = float4(orbit_r, orbit_y, omega, asfloat(packed_mm));

    write_swarm_instance(id, ps, phase, packed_mm);
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_swarm_step(uint3 gid : SV_DispatchThreadID) {
    uint id = gid.x;
    if (id >= pc.swarm_count) return;

    float4 ps = pc.bda_pos_scale[id];
    float4 vp = pc.bda_vel_phase[id];
    float4 om = pc.bda_orbit_meta[id];

    float dt = clamp(pc.dt, 0.0f, 0.05f);
    float orbit_r = om.x;
    float orbit_y = om.y;
    float omega   = om.z;
    uint packed_mm = asuint(om.w);

    float3 center = float3(0.0f, orbit_y, -0.6f);
    float3 rel    = ps.xyz - center;
    float  r_xz   = max(length(rel.xz), 0.1f);
    float2 radial = rel.xz / r_xz;
    float2 tang   = float2(-radial.y, radial.x);

    // Smooth orbital boid acceleration: tangential swirl + soft radial shell spring + harmonic bob
    float2 target_vxz = tang * (orbit_r * omega) + radial * ((orbit_r - r_xz) * 1.8f);
    float  target_vy  = sin(pc.sim_time * 1.7f + vp.w * 2.0f) * 0.45f + (orbit_y - ps.y) * 1.5f;

    float blend = saturate(dt * 4.5f);
    vp.x = lerp(vp.x, target_vxz.x, blend);
    vp.y = lerp(vp.y, target_vy,    blend);
    vp.z = lerp(vp.z, target_vxz.y, blend);
    vp.w += omega * dt * 1.35f;

    ps.xyz += vp.xyz * dt;
    if (ps.y < 0.25f) ps.y = 0.25f;

    pc.bda_pos_scale[id] = ps;
    pc.bda_vel_phase[id] = vp;

    write_swarm_instance(id, ps, vp.w, packed_mm);
}
