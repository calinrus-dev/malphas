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
uint sdf_cascade(float3 origin, float base_voxel, float3 p) {
    float3 rel = abs(p - origin);
    float m = max(rel.x, max(rel.y, rel.z));
    float h0 = base_voxel * 61.0f;
    return (m < h0) ? 0u : ((m < h0 * 2.0f) ? 1u : ((m < h0 * 4.0f) ? 2u : 3u));
}

uint sdf_cascade(SdfClipmapHeader64* hdr, float3 p) {
    return sdf_cascade(hdr[0].origin, hdr[0].base_voxel_size, p);
}

// What a march needs from the header, read once per ray.
struct SdfField {
    uint*  distances;
    float3 origin;
    float  base_voxel;
    float  range_voxels;
};

SdfField sdf_field(uint64_t clipmap) {
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)clipmap;
    SdfField f;
    f.distances    = (uint*)(clipmap + 64ULL);
    f.origin       = hdr[0].origin;
    f.base_voxel   = hdr[0].base_voxel_size;
    f.range_voxels = hdr[0].range_voxels;
    return f;
}

uint sdf_voxel_at(SdfClipmapHeader64* hdr, float3 p, uint cascade) {
    return sdf_voxel_slot(int3(round(p / (hdr[0].base_voxel_size * float(1u << cascade)) + 63.5f)), cascade);
}

// Distance at the nearest voxel of the finest cascade.
float sample_sdf(SdfField f, float3 p, out uint out_cas) {
    out_cas = sdf_cascade(f.origin, f.base_voxel, p);
    if (out_cas >= 3u) return 1e6f;
    float vsize = f.base_voxel * float(1u << out_cas);
    uint at = sdf_voxel_slot(int3(round(p / vsize + 63.5f)), out_cas);
    return sdf_decode_snorm8(f.distances[at >> 2u], at & 3u) * (vsize * f.range_voxels);
}

float sample_sdf(uint64_t clipmap, float3 p, out uint out_cas) {
    out_cas = 3u;
    if (clipmap == 0ULL) return 1e6f;
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)clipmap;
    if (hdr[0].flags == 0u) return 1e6f;
    return sample_sdf(sdf_field(clipmap), p, out_cas);
}

static const uint SDF_NONE = 0xFFFFu;

// Slots of the closest instances follow the distances, two to a word. SDF_NONE stands for none.
uint* sdf_instances(uint64_t clipmap) {
    return (uint*)(clipmap + 64ULL + 3ULL * 128ULL * 128ULL * 128ULL);
}

// Slot of the instance closest to p.
uint sdf_instance(uint64_t clipmap, float3 p) {
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)clipmap;
    uint at = sdf_voxel_at(hdr, p, min(sdf_cascade(hdr, p), 2u));
    return (sdf_instances(clipmap)[at >> 1u] >> ((at & 1u) * 16u)) & 0xFFFFu;
}

// Voxel at p. Nearest-voxel sampling reads a surface as a hit from about a voxel away, so the margin at each end of a
// ray counts voxels of the cascade that holds that end.
float sdf_voxel_size(SdfClipmapHeader64* hdr, float3 p) {
    return hdr[0].base_voxel_size * float(1u << min(sdf_cascade(hdr, p), 2u));
}

// Where a ray from a surface starts. Nearest-voxel sampling is at most half a voxel diagonal off, and a thin instance is
// up to half a voxel too thick: from one and a half voxels up, the surface does not end its own rays at any angle, and a
// wall beside it still does.
float3 sdf_origin(uint64_t clipmap, float3 p, float3 n) {
    SdfClipmapHeader64* hdr = (SdfClipmapHeader64*)clipmap;
    return p + n * ((sdf_cascade(hdr, p) < 3u) ? 1.5f * sdf_voxel_size(hdr, p) : 0.02f);
}

// One step of a march at distance d. Half a voxel at least: the field is constant within a voxel, and no surface in it is
// thinner than one.
float sdf_step(float d, float voxel) {
    return max(d * 0.90f, 0.5f * voxel);
}

// Where a ray meets the distance field from t on. One that skims a wall runs out of steps beside it and ends there: past
// the loop it would see the sky. False if it leaves the clipmap or gets to t_end.
bool sdf_trace(uint64_t clipmap, float3 ro, float3 rd, float t_end, inout float t) {
    if (clipmap == 0ULL) return false;
    if (((SdfClipmapHeader64*)clipmap)[0].flags == 0u) return false;
    SdfField f = sdf_field(clipmap);
    bool beside = true;
    for (uint st = 0u; st < 72u && t < t_end; ++st) {
        uint cas;
        float d = sample_sdf(f, ro + rd * t, cas);
        if (cas >= 3u) return false;
        float eps = 0.015f * float(1u << cas), voxel = f.base_voxel * float(1u << cas);
        if (d <= eps) {
            // A ray that starts within a voxel of a wall has not met it if it moves away. Later that proves nothing,
            // because a step can end behind a thin wall, and from inside a wall it would let the ray out.
            if (!beside || d < -0.6f * voxel || dot(sdf_gradient(clipmap, ro + rd * t), rd) <= 0.0f) return true;
            t += 0.5f * voxel;
        } else {
            beside = false;
            t += sdf_step(d, voxel);
        }
    }
    return t < t_end;
}

// Points away from the nearest surface, zero out of its range.
float3 sdf_gradient(uint64_t clipmap, float3 p) {
    float h = max(0.5f * sdf_voxel_size((SdfClipmapHeader64*)clipmap, p), 0.05f);
    uint c;
    float d0 = sample_sdf(clipmap, p + float3( h, -h, -h), c);
    float d1 = sample_sdf(clipmap, p + float3(-h, -h,  h), c);
    float d2 = sample_sdf(clipmap, p + float3(-h,  h, -h), c);
    float d3 = sample_sdf(clipmap, p + float3( h,  h,  h), c);
    return float3(d0 - d1 - d2 + d3, -d0 - d1 + d2 + d3, -d0 + d1 - d2 + d3);
}

float3 sample_sdf_normal(uint64_t clipmap, float3 p) {
    float3 g = sdf_gradient(clipmap, p);
    float l2 = dot(g, g);
    return (l2 > 1e-12f) ? (g * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);
}
