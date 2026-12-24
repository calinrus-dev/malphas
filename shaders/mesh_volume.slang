// Distance volume of a mesh surface. pal/vk_mesh_volume.h builds it and gives its layout.

struct MeshVolumeHeader32 {
    float3 origin;
    float  cell;
    uint3  dim;
    uint   reserved;
};

static const float MESH_VOLUME_MARGIN = 2.0f; // Empty cells around the surface.

// A distance in mesh space means little once an instance stretches it: those keep their box.
bool mesh_volume_fits(float3 scale) {
    return max(scale.x, max(scale.y, scale.z)) < 2.0f * min(scale.x, min(scale.y, scale.z));
}

// Two neighbors along a row.
float2 mesh_volume_pair(uint* cells, uint at) {
    uint2 word = uint2(cells[at >> 2u], cells[(at + 1u) >> 2u]);
    return float2((word >> (uint2(at & 3u, (at + 1u) & 3u) * 8u)) & 0xFFu);
}

// Distance from p to the surface in cells, or less: at most 8 inside the volume, and outside it the larger of two
// bounds. The box of a ring covers its hole, while the border of the volume knows that the hole is empty.
float mesh_volume_distance(uint64_t volume, float3 p, out float cell) {
    MeshVolumeHeader32 h = ((MeshVolumeHeader32*)volume)[0];
    cell = h.cell;
    float3 g = (p - h.origin) / h.cell, last = float3(h.dim - 1u);
    float3 q = clamp(g, 0.0f, last - 1e-3f);
    uint3  i = uint3(q);
    float3 f = q - float3(i);
    uint*  cells = (uint*)(volume + 32ULL);
    uint   row = h.dim.x, slice = h.dim.x * h.dim.y, at = i.z * slice + i.y * row + i.x;
    float2 z0 = lerp(mesh_volume_pair(cells, at), mesh_volume_pair(cells, at + row), f.y);
    float2 z1 = lerp(mesh_volume_pair(cells, at + slice), mesh_volume_pair(cells, at + slice + row), f.y);
    float2 x = lerp(z0, z1, f.z);
    float  d = lerp(x.x, x.y, f.x) * (1.0f / 32.0f), away = length(g - q);
    if (away == 0.0f) return d;
    float  box = length(max(max(MESH_VOLUME_MARGIN - g, g - (last - MESH_VOLUME_MARGIN)), 0.0f));
    return max(box, d - away);
}
