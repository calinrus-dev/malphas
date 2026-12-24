// Distance volume of a mesh surface. pal/vk_mesh_volume.h builds it and gives its layout.

struct MeshVolumeHeader32 {
    float3 origin;
    float  cell;
    uint3  dim;
    uint   cuts;
};

static const float MESH_VOLUME_MARGIN = 2.0f; // Empty cells around the surface.

// Two neighbors along a row.
float2 mesh_volume_pair(uint* cells, uint at) {
    uint2 word = uint2(cells[at >> 2u], cells[(at + 1u) >> 2u]);
    return float2((word >> (uint2(at & 3u, (at + 1u) & 3u) * 8u)) & 0xFFu);
}

// Distance from the point f within a cell to the surface, in cells.
float mesh_volume_plain(uint* cells, uint at, uint row, uint slice, float3 f) {
    float2 z0 = lerp(mesh_volume_pair(cells, at), mesh_volume_pair(cells, at + row), f.y);
    float2 z1 = lerp(mesh_volume_pair(cells, at + slice), mesh_volume_pair(cells, at + slice + row), f.y);
    float2 x = lerp(z0, z1, f.z);
    return lerp(x.x, x.y, f.x) * (1.0f / 32.0f);
}

// The same in metres where a cell measures `metres` along each axis, with its size across the surface: the point that is
// closest in mesh space, or a plane through the cuts that is closer once stretched. Past 8 cells the first is unknown, and
// past 32 a cut is.
float mesh_volume_stretched(uint* cells, uint at, uint row, uint slice, float3 f, float3 metres, inout float cell) {
    float4 v = float4(0.0f, 0.0f, 0.0f, 0.0f);
    float3 slope = float3(0.0f, 0.0f, 0.0f);
    for (uint c = 0u; c < 8u; ++c) {
        uint3  o = uint3(c & 1u, (c >> 1u) & 1u, c >> 2u);
        float3 w = select(o == 1u, f, 1.0f - f);
        uint   word = cells[at + o.x + o.y * row + o.z * slice];
        float4 s = float4((uint4(word) >> uint4(0u, 8u, 16u, 24u)) & 0xFFu) / float4(32.0f, 8.0f, 8.0f, 8.0f);
        v += s * (w.x * w.y * w.z);
        slope += s.x * (float3(o) * 2.0f - 1.0f) * float3(w.y * w.z, w.z * w.x, w.x * w.y);
    }
    float3 across = slope / metres, inverse = select(v.yzw < 31.5f, 1.0f / max(v.yzw, 1e-3f), 0.0f);
    float  l = dot(across, across), cut = length(inverse / metres);
    if (l > 1e-12f) cell = sqrt(dot(slope, slope) / l);
    if (cut > 0.0f && (v.x > 7.9f || cut * v.x * cell > 1.0f)) {
        cell = length(inverse) / cut;
        return 1.0f / cut;
    }
    return v.x * cell;
}

// Distance in metres from p, in mesh space, to the surface in an instance whose axes have this scale, or less. Outside the
// volume it is the larger of two bounds: the box of a ring covers its hole, while the border of the volume knows that the
// hole is empty. `cell` is the size of a cell across that surface, in metres.
float mesh_volume_metres(uint64_t volume, float3 p, float3 scale, out float cell) {
    MeshVolumeHeader32 h = ((MeshVolumeHeader32*)volume)[0];
    float3 g = (p - h.origin) / h.cell, last = float3(h.dim - 1u), q = clamp(g, 0.0f, last - 1e-3f), metres = scale * h.cell;
    uint3  i = uint3(q);
    uint   row = h.dim.x, slice = h.dim.x * h.dim.y, at = i.z * slice + i.y * row + i.x;
    float  d;
    cell = min(metres.x, min(metres.y, metres.z));
    if (h.cuts != 0u) d = mesh_volume_stretched((uint*)(volume + 32ULL), at, row, slice, q - float3(i), metres, cell);
    else              d = mesh_volume_plain((uint*)(volume + 32ULL), at, row, slice, q - float3(i)) * cell;
    float3 away = abs(g - q) * metres;
    if (all(away == 0.0f)) return d;
    float  box = length(max(max(MESH_VOLUME_MARGIN - g, g - (last - MESH_VOLUME_MARGIN)), 0.0f) * metres);
    return max(box, d - length(away));
}
