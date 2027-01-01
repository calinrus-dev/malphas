#include "voxel_grid.slang"

struct Hit {
    uint   slot;
    uint   occluded;
    float  t;
    float3 normal;
};

struct ProbePush {
    VoxelGridPush40   build;
    SiriusGlobalsGPU* globals;
    float4*           rays; // origin and length, then direction
    Hit*              hits;
    uint              trace;
    uint              pad;
};

[[vk::push_constant]]
ConstantBuffer<ProbePush> probe;

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_probe(uint3 tid : SV_DispatchThreadID) {
    if (probe.trace == 0u) {
        voxel_grid_insert(probe.build, tid.x);
        return;
    }
    float4 from = probe.rays[tid.x * 2u];
    float3 dir = probe.rays[tid.x * 2u + 1u].xyz;
    Hit hit;
    hit.t = from.w;
    hit.slot = voxel_grid_trace(voxel_grid_address(probe.globals), from.xyz, dir, false, hit.t, hit.normal);
    hit.occluded = voxels_occlude(probe.globals, from.xyz, dir, from.w) ? 1u : 0u;
    probe.hits[tid.x] = hit;
}
