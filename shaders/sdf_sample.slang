// Layout of the SDF clipmap that sdf_clipmap.slang builds, and the sampler shared by every pass that reads it.
#include "sdf_distance.slang"

struct SdfClipmapHeader64 {
    float3   origin;
    float    base_voxel_size;
    uint     dim;
    uint     cascade_count;
    float    range_voxels;
    uint     frame_index;
    uint     dirty_slice_idx;
    uint     active_instances;
    uint     flags;
    uint     reserved0;
    uint64_t reserved1;
    uint64_t reserved2;
};

// Byte offset of a voxel. Slots wrap at 128 and the origin is a whole number of voxels from zero, so a voxel keeps
// its slot when the clipmap moves.
uint sdf_voxel_slot(int3 voxel, uint cascade) {
    uint3 w = uint3(voxel & 127);
    return (((cascade * 128u + w.z) * 128u + w.y) * 128u) + w.x;
}

// Finest cascade that holds p, 3 outside the clipmap.
uint sdf_cascade(SdfClipmapHeader64* hdr, float3 p) {
    float3 rel = abs(p - hdr[0].origin);
    float m = max(rel.x, max(rel.y, rel.z));
    float h0 = hdr[0].base_voxel_size * 61.0f;
    return (m < h0) ? 0u : ((m < h0 * 2.0f) ? 1u : ((m < h0 * 4.0f) ? 2u : 3u));
}

// Distance at the nearest voxel of the finest cascade.
float sample_sdf(uint64_t clipmap, float3 p, out uint out_cas) {
    out_cas = 3u;
    if (clipmap == 0ULL) return 1e6f;
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)clipmap;
    if (hdr[0].flags == 0u) return 1e6f;
    out_cas = sdf_cascade(hdr, p);
    if (out_cas >= 3u) return 1e6f;
    float vsize = hdr[0].base_voxel_size * float(1u << out_cas);
    uint slot = sdf_voxel_slot(int3(round(p / vsize + 63.5f)), out_cas);
    return sdf_decode_snorm8(((uint*)(clipmap + 64ULL))[slot >> 2u], slot & 3u) * (vsize * hdr[0].range_voxels);
}

// Voxel at p. Nearest-voxel sampling reads a surface as a hit from about a voxel away, so the margin at each end of a
// ray counts voxels of the cascade that holds that end.
float sdf_voxel_size(SdfClipmapHeader64* hdr, float3 p) {
    return hdr[0].base_voxel_size * float(1u << min(sdf_cascade(hdr, p), 2u));
}

// Where a ray meets the distance field. One that skims a wall runs out of steps beside it and ends there: past the loop it
// would see the sky. False if it leaves the clipmap or gets to t_end.
bool sdf_trace(uint64_t clipmap, float3 ro, float3 rd, float t_end, out float t) {
    t = 1.65f * sdf_voxel_size((SdfClipmapHeader64*)clipmap, ro);
    for (uint st = 0u; st < 72u && t < t_end; ++st) {
        uint cas;
        float d = sample_sdf(clipmap, ro + rd * t, cas);
        if (cas >= 3u) return false;
        float eps = 0.015f * float(1u << cas);
        if (d <= eps) return true;
        t += max(d * 0.90f, eps * 0.75f);
    }
    return t < t_end;
}

bool sdf_visible(uint64_t clipmap, float3 ro, float3 rd, float t_max) {
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)clipmap;
    if (clipmap == 0ULL) return true;
    if (hdr[0].flags == 0u) return true;
    float t_end = t_max - 2.0f * sdf_voxel_size(hdr, ro + rd * t_max); // voxel rounding, proxy thickness and hit epsilon
    float t;
    return !sdf_trace(clipmap, ro, rd, t_end, t);
}

// Direction away from the nearest surface.
float3 sample_sdf_normal(uint64_t clipmap, float3 p) {
    float h = max(0.5f * sdf_voxel_size((SdfClipmapHeader64*)clipmap, p), 0.05f);
    uint c;
    float d0 = sample_sdf(clipmap, p + float3( h, -h, -h), c);
    float d1 = sample_sdf(clipmap, p + float3(-h, -h,  h), c);
    float d2 = sample_sdf(clipmap, p + float3(-h,  h, -h), c);
    float d3 = sample_sdf(clipmap, p + float3( h,  h,  h), c);
    float3 g = float3(d0 - d1 - d2 + d3, -d0 - d1 + d2 + d3, -d0 + d1 - d2 + d3);
    float l2 = dot(g, g);
    return (l2 > 1e-12f) ? (g * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}
