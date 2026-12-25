// Instances that get six probes in a frame. The budget rotates over a larger scene.
static const uint GUIDE_ANCHORS = 256u;

uint guide_anchor(uint ordinal, uint frame, uint count) {
    if (count <= GUIDE_ANCHORS) return ordinal;
    return (ordinal + (frame % count) * GUIDE_ANCHORS) % count;
}

struct GuideRay {
    uint cursor;
    uint end;
    float3 inv;
};

uint64_t guide_nodes_or_dummy() {
    // Compute safe non-null address unconditionally so Lavapipe SIMD lowering cannot fault on 0x0.
    uint64_t raw = uint64_t(spc.guide_nodes);
    uint64_t fallback = (uint64_t(spc.bda_sirius_globals) != 0ULL)
        ? uint64_t(spc.bda_sirius_globals) : spc.bda_pick_readback;
    return (raw != 0ULL) ? raw : fallback;
}

GuideRay guide_ray(float3 rd, uint count) {
    GuideRay ray;
    ray.cursor = 0u;
    uint root_escape = ((GuideNode32*)guide_nodes_or_dummy())[0].escape;
    ray.end = (uint64_t(spc.guide_nodes) != 0ULL) ? root_escape : count;
    // A slab parallel to the ray spans every distance from inside it, and none a ray can reach from outside.
    ray.inv = 1.0f / select(rd == 0.0f, float3(1e-30f), rd);
    return ray;
}

// The next leaf on the way, in preorder. A missed node skips both children. No index means a full scan.
uint guide_candidate(inout GuideRay ray, float3 ro, float far_t) {
    if (uint64_t(spc.guide_nodes) == 0ULL) return ray.cursor++;
    GuideNode32* nodes = (GuideNode32*)guide_nodes_or_dummy();
    uint slot = 0xFFFFFFFFu;
    while (slot == 0xFFFFFFFFu && ray.cursor < ray.end) {
        // Two 16-byte loads. Scalar layout alone would promise the driver 4-byte alignment.
        float4* node = (float4*)(nodes + ray.cursor);
        float4 lo_escape = loadAligned<16>(node), hi_slot = loadAligned<16>(node + 1);
        float3 a = (lo_escape.xyz - ro) * ray.inv;
        float3 b = (hi_slot.xyz - ro) * ray.inv;
        float3 lo = min(a, b), hi = max(a, b);
        float near_t = max(0.0f, max(lo.x, max(lo.y, lo.z)));
        float exit_t = min(far_t, min(hi.x, min(hi.y, hi.z)));
        bool met = near_t <= exit_t;
        ray.cursor = met ? ray.cursor + 1u : asuint(lo_escape.w);
        slot = met ? asuint(hi_slot.w) : 0xFFFFFFFFu;
    }
    return slot;
}
