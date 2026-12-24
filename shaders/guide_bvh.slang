// Match GuideNode32. Packed transforms stay fixed until the mesh pool is replaced.
struct GuideNode32 {
    float3 lo;
    uint escape;
    float3 hi;
    uint slot;
};

// Six face probes per anchor. Rotate the budget independently of the ray candidate count.
uint guide_anchor(uint ordinal, uint frame, uint count) {
    if (count <= 4096u) return ordinal;
    return (ordinal + (frame % count) * 4096u) % count;
}

struct GuideRay {
    uint cursor;
    uint end;
    float3 inv;
    bool3 parallel;
};

GuideRay guide_ray(float3 rd, uint count) {
    GuideRay ray;
    ray.cursor = 0u;
    // Compute safe non-null address unconditionally so Lavapipe SIMD lowering cannot fault on 0x0.
    uint64_t raw = uint64_t(spc.guide_nodes);
    uint64_t fallback = (uint64_t(spc.bda_sirius_globals) != 0ULL)
        ? uint64_t(spc.bda_sirius_globals) : spc.bda_pick_readback;
    uint root_escape = ((GuideNode32*)((raw != 0ULL) ? raw : fallback))[0].escape;
    ray.end = (raw != 0ULL) ? root_escape : count;
    ray.parallel = rd == float3(0.0f);
    ray.inv = 1.0f / select(ray.parallel, float3(1.0f), rd);
    return ray;
}

// Walk in preorder. A missed node skips both children. No index means a full scan.
uint guide_candidate(inout GuideRay ray, float3 ro, float far_t) {
    uint64_t raw = uint64_t(spc.guide_nodes);
    uint64_t fallback = (uint64_t(spc.bda_sirius_globals) != 0ULL)
        ? uint64_t(spc.bda_sirius_globals) : spc.bda_pick_readback;
    uint idx = ray.cursor++;
    GuideNode32 node = ((GuideNode32*)((raw != 0ULL) ? raw : fallback))[(raw != 0ULL) ? idx : 0u];
    if (raw == 0ULL) return idx;
    float3 a = (node.lo - ro) * ray.inv;
    float3 b = (node.hi - ro) * ray.inv;
    float3 lo = select(ray.parallel, float3(0.0f), min(a, b));
    float3 hi = select(ray.parallel, float3(far_t), max(a, b));
    float near_t = max(0.0f, max(lo.x, max(lo.y, lo.z)));
    float exit_t = min(far_t, min(hi.x, min(hi.y, hi.z)));
    if (near_t > exit_t || any(ray.parallel & ((ro < node.lo) | (ro > node.hi)))) {
        ray.cursor = node.escape;
        return 0xFFFFFFFFu;
    }
    return node.slot;
}

// The same walk for the boxes within `reach` of a point.
uint guide_candidate_near(inout GuideRay ray, float3 p, float reach) {
    uint64_t raw = uint64_t(spc.guide_nodes);
    uint64_t fallback = (uint64_t(spc.bda_sirius_globals) != 0ULL)
        ? uint64_t(spc.bda_sirius_globals) : spc.bda_pick_readback;
    uint idx = ray.cursor++;
    GuideNode32 node = ((GuideNode32*)((raw != 0ULL) ? raw : fallback))[(raw != 0ULL) ? idx : 0u];
    if (raw == 0ULL) return idx;
    if (any(p < node.lo - reach) || any(p > node.hi + reach)) {
        ray.cursor = node.escape;
        return 0xFFFFFFFFu;
    }
    return node.slot;
}
