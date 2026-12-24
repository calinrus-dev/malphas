#include "sirius_guide.slang"

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_probe(uint3 tid : SV_DispatchThreadID) {
    uint i = tid.x;
    float3 origin = float3(0, 0, -2);
    float3 dir = i == 0 ? float3(0, 0, 1)
        : normalize(float3(float(i % 17) - 8.0f, float(i / 17) - 7.0f, 9.0f));
    uint* result = (uint*)spc.bda_pick_readback + i * 8u;
    uint id, mat, slot;
    float3 p, n;
    float3 uv_lod;
    uint ignore = spc.cursor_packed_xy;
    bool shadow = test_shadow_ray_sirius(origin, dir, ignore, spc.scene_slots);
    bool bounce = trace_scene_ray(origin, dir, ignore, spc.scene_slots, id, p, n, mat, uv_lod);
    result[0] = shadow ? 1u : 0u;
    result[1] = bounce ? id : 0xFFFFFFFFu;
    result[2] = bounce ? mat : 0u;
    result[3] = bounce ? asuint(p.z) : 0u;
    bool resolved = visibility_slot(spc.bda_sirius_globals, spc.bda_inst_meta, spc.fb_width, slot);
    result[4] = resolved && slot < spc.scene_slots ? slot : 0xFFFFFFFFu;
    result[5] = guide_anchor(0u, 1u, spc.scene_slots);
    GuideRay ray = guide_ray(dir, spc.scene_slots);
    uint candidates = 0u;
    while (ray.cursor < ray.end) {
        if (guide_candidate(ray, origin, 1e20f) < spc.scene_slots) ++candidates;
    }
    result[6] = candidates;
    result[7] = bounce ? asuint(n.z) : 0u;
}
