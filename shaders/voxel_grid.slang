// Grid of the cells that the external voxels occupy around the camera, for the rays that light them. The TLAS, the SDF
// clipmap and the guide index hold no voxels. cs_voxel_grid builds it from the instances that gpu_swarm.slang wrote.

#ifndef MALPHAS_VOXEL_GRID_SLANG
#define MALPHAS_VOXEL_GRID_SLANG

#include "scene_common.slang"
#include "lut_bank.slang"

static const int  VOXEL_GRID_DIM  = 128;
static const uint VOXEL_ID_MASK   = 0x1FFFFFu; // the slot plus one. The other 11 bits hold the covered share of the cell
static const uint VOXEL_NONE      = 0xFFFFFFFFu;
static const float VOXEL_MAX_SPAN = 16.0f;     // cells along a side. Wider voxels stay out, to bound the writes of a thread

static const uint VOXEL_MAX_LAMPS = 1024u;     // MALPHAS_VOXEL_MAX_LAMPS in pal/vk_swarm.h

// Followed by 16^3 brick flags of 8^3 cells each, 128^3 cells of two entries, then the emissive voxels in any order.
struct VoxelGridHeader64 {
    float3   origin; // world position of the corner of cell (0, 0, 0)
    float    cell;   // edge in metres
    uint64_t xforms; // instance rows of the first voxel
    uint     lost;   // voxel and cell pairs without a free entry
    uint     lamps;  // emissive voxels in the window, also those past VOXEL_MAX_LAMPS
    uint     pad[8];
};
static const uint64_t VOXEL_GRID_BRICKS = 64ULL;
static const uint64_t VOXEL_GRID_CELLS  = 64ULL + 4096ULL * 4ULL;
static const uint64_t VOXEL_GRID_LAMPS  = VOXEL_GRID_CELLS + 128ULL * 128ULL * 128ULL * 8ULL;

// Match VoxelGridPushGPU in pal/vk_swarm.h.
struct VoxelGridPush48 {
    uint64_t grid;
    uint64_t xforms;
    uint64_t metas;
    float3   origin;
    float    cell;
    uint     count;
    uint     pad;
};

uint voxel_brick_index(int3 c) { return uint((c.x >> 3) | ((c.y >> 3) << 4) | ((c.z >> 3) << 8)); }
uint voxel_cell_index(int3 c)  { return uint(c.x | (c.y << 7) | (c.z << 14)); }

// Scale and center of a voxel: the third 16 bytes of its instance row.
float4 voxel_cube(uint64_t xforms, uint id) { return loadAligned<16>((float4*)xforms + id * 4u + 2u); }

// Adds a voxel to each cell that its cube touches. The grid is zero before the dispatch.
void voxel_grid_insert(VoxelGridPush48 b, uint id) {
    VoxelGridHeader64* head = (VoxelGridHeader64*)b.grid;
    if (id == 0u) {
        head[0].origin = b.origin;
        head[0].cell   = b.cell;
        head[0].xforms = b.xforms;
    }
    if (id >= b.count) return;
    float4 cube = voxel_cube(b.xforms, id);
    if (!(cube.x > 0.0f) || cube.x > VOXEL_MAX_SPAN * b.cell) return; // hidden voxels have no scale
    float3 lo = (cube.yzw - 0.5f * cube.x - b.origin) / b.cell, hi = lo + cube.x / b.cell;
    // A face on the border between two cells belongs to one of them, in spite of the rounding.
    int3 first = int3(clamp(floor(lo + 1e-3f), float3(0.0f), float3(128.0f)));
    int3 last  = int3(clamp(floor(hi - 1e-3f), float3(-1.0f), float3(127.0f)));
    uint* bricks = (uint*)(b.grid + VOXEL_GRID_BRICKS);
    uint* cells  = (uint*)(b.grid + VOXEL_GRID_CELLS);
    if (all(first <= last) && (((GpuInstanceMeta*)b.metas)[id].flags & INSTANCE_VOXEL_EMISSIVE) != 0u) {
        uint lamp;
        InterlockedAdd(head[0].lamps, 1u, lamp);
        if (lamp < VOXEL_MAX_LAMPS) ((uint*)(b.grid + VOXEL_GRID_LAMPS))[lamp] = id;
    }
    for (int z = first.z; z <= last.z; ++z) {
        for (int y = first.y; y <= last.y; ++y) {
            for (int x = first.x; x <= last.x; ++x) {
                int3 c = int3(x, y, z);
                float3 side = saturate(min(hi, float3(c) + 1.0f) - max(lo, float3(c)));
                uint entry = (uint(side.x * side.y * side.z * 2047.0f) << 21u) | (id + 1u);
                uint at = voxel_cell_index(c) * 2u;
                // Two maxima in a row keep the two largest entries, whatever order the threads come in.
                uint old, second;
                InterlockedMax(cells[at], entry, old);
                uint rest = min(old, entry);
                if (rest != 0u) {
                    InterlockedMax(cells[at + 1u], rest, second);
                    if (second != 0u) InterlockedAdd(head[0].lost, 1u, old);
                }
                bricks[voxel_brick_index(c)] = 1u;
            }
        }
    }
}

#ifdef VOXEL_GRID_BUILD
[[vk::push_constant]]
ConstantBuffer<VoxelGridPush48> grid_pc;

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_voxel_grid(uint3 tid : SV_DispatchThreadID) {
    VoxelGridPush48 b;
    b.grid   = grid_pc.grid;
    b.xforms = grid_pc.xforms;
    b.metas  = grid_pc.metas;
    b.origin = grid_pc.origin;
    b.cell   = grid_pc.cell;
    b.count  = grid_pc.count;
    b.pad    = 0u;
    voxel_grid_insert(b, tid.x);
}
#endif

// Address of the grid of this frame, or 0 without external voxels.
uint64_t voxel_grid_address(SiriusGlobalsGPU* scene) {
    if (scene == nullptr) return 0ULL;
    uint64_t ext = scene[0].bda_radiance_staging;
    // llvmpipe runs loads whose guard failed, so the globals stand in for a missing address.
    uint64_t bank = (ext != 0ULL) ? ext + 320ULL : uint64_t(scene);
    uint64_t grid = ((LutBankHeaderGPU*)bank)[0].bda_voxel_grid;
    return (ext != 0ULL) ? grid : 0ULL;
}

// Instance slot of the closest voxel that a ray meets before `to`, or of any of them, with the outward normal of the face.
// A ray that starts inside a cube meets the back of the face where it leaves. The voxels follow the slots of the ECS.
uint voxel_grid_trace(uint64_t grid, float3 ro, float3 rd, bool any_hit, inout float to, out float3 n) {
    uint found = VOXEL_NONE;
    n = -rd;
    if (grid != 0ULL) {
        VoxelGridHeader64 head = ((VoxelGridHeader64*)grid)[0];
        uint*  bricks = (uint*)(grid + VOXEL_GRID_BRICKS);
        uint2* cells  = (uint2*)(grid + VOXEL_GRID_CELLS);

        float3 dir = select(abs(rd) > 1e-7f, rd, float3(1e-7f)), inv = 1.0f / dir;
        float3 p = (ro - head.origin) / head.cell, step = dir / head.cell, inv_step = inv * head.cell;
        bool3 up = inv > 0.0f;
        float3 a = -p * inv_step, b = (float(VOXEL_GRID_DIM) - p) * inv_step;
        float3 near_t = min(a, b), far_t = max(a, b);
        float t = max(0.0f, max(near_t.x, max(near_t.y, near_t.z)));
        if (t <= min(far_t.x, min(far_t.y, far_t.z))) {
            // One flat loop. It steps over a whole brick without voxels, or over one cell.
            int3 c = clamp(int3(floor(p + step * t)), int3(0), int3(VOXEL_GRID_DIM - 1));
            while (all(c >= int3(0)) && all(c < int3(VOXEL_GRID_DIM)) && t <= to) {
                int3 lo = c & ~7, hi = lo + 7;
                if (bricks[voxel_brick_index(c)] != 0u) {
                    lo = c;
                    hi = c;
                    uint2 pair = cells[voxel_cell_index(c)];
                    [unroll] for (uint k = 0u; k < 2u; ++k) {
                        uint id = pair[k] & VOXEL_ID_MASK;
                        if (id == 0u) continue;
                        float4 cube = voxel_cube(head.xforms, id - 1u);
                        float3 t0 = (cube.yzw - 0.5f * cube.x - ro) * inv, t1 = (cube.yzw + 0.5f * cube.x - ro) * inv;
                        float3 in_t = min(t0, t1), out_t = max(t0, t1);
                        float enter = max(in_t.x, max(in_t.y, in_t.z)), leave = min(out_t.x, min(out_t.y, out_t.z));
                        if (leave < max(enter, 0.008f)) continue;
                        bool inside = enter <= 0.008f;
                        float hit = inside ? leave : enter;
                        if (hit >= to) continue;
                        if (any_hit) return SURFACE_CAPACITY_GPU + id - 1u;
                        float3 at = inside ? out_t : in_t;
                        uint face = (at.x == hit) ? 0u : ((at.y == hit) ? 1u : 2u);
                        n = float3(0.0f);
                        n[face] = (up[face] == inside) ? 1.0f : -1.0f;
                        to = hit;
                        found = SURFACE_CAPACITY_GPU + id - 1u;
                    }
                }
                float3 exit_t = (float3(select(up, hi + 1, lo)) - p) * inv_step;
                t = min(exit_t.x, min(exit_t.y, exit_t.z));
                uint axis = (exit_t.x == t) ? 0u : ((exit_t.y == t) ? 1u : 2u);
                c = clamp(int3(floor(p + step * t)), lo, hi);
                c[axis] = up[axis] ? hi[axis] + 1 : lo[axis] - 1;
            }
        }
    }
    return found;
}

// Whether a voxel stands between ro and ro + rd * t_max.
bool voxels_occlude(SiriusGlobalsGPU* scene, float3 ro, float3 rd, float t_max) {
    float3 n;
    float to = t_max;
    return voxel_grid_trace(voxel_grid_address(scene), ro, rd, true, to, n) != VOXEL_NONE;
}

// Number of emissive voxels to sample, with the grid and the instance rows that hold them. 0 if the list is not complete.
uint voxel_lamp_count(SiriusGlobalsGPU* scene, out uint64_t grid, out uint64_t xforms) {
    uint lamps = 0u;
    xforms = 0ULL;
    grid = voxel_grid_address(scene);
    if (grid != 0ULL) {
        // The globals stand in for a missing grid, as in voxel_grid_address.
        VoxelGridHeader64 head = ((VoxelGridHeader64*)((grid != 0ULL) ? grid : uint64_t(scene)))[0];
        xforms = head.xforms;
        if (head.lamps <= VOXEL_MAX_LAMPS) lamps = head.lamps;
    }
    return lamps;
}

// Solid angle PDF of a point on a lamp: one of `lamps`, then one of its faces that look toward ro, then a uniform point.
float voxel_lamp_pdf(uint lamps, float4 cube, float3 ro, float d2, float cos_e) {
    bool3 apart = abs(ro - cube.yzw) > 0.5f * cube.x;
    uint faces = uint(apart.x) + uint(apart.y) + uint(apart.z);
    return d2 / max(cos_e * float(lamps * faces) * cube.x * cube.x, 1e-12f);
}

GpuMaterial32 voxel_instance_material(GpuInstanceMeta meta) {
    GpuMaterial32 mat = eval_voxel_material(meta.material_id, meta.flags, float2(0.0f));
    mat.albedo = min(mat.albedo, float3(0.95f));
    return mat;
}

#endif // MALPHAS_VOXEL_GRID_SLANG
