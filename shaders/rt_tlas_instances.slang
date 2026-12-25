// GPU-Driven TLAS Instance Builder (Vulkan 1.3 VK_KHR_acceleration_structure).
// Converts live BDA scene tables (GpuInstanceXform + GpuInstanceMeta + BLAS BDAs)
// directly into 64-byte VkAccelerationStructureInstanceKHR packets in VRAM.

#include "mesh_flags.slang"

static const uint  VIS_ENTITY_EDITOR_GIZMO_BIT = 0x40000000u;
static const float HIDDEN_SCALE = 1e-6f;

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

// Exact 64-byte Khronos VkAccelerationStructureInstanceKHR binary layout
struct VkAsInstance64 {
    float4   row0;
    float4   row1;
    float4   row2;
    uint     custom_index_and_mask; // low24 = instanceCustomIndex, high8 = mask
    uint     sbt_offset_and_flags;  // low24 = sbtOffset, high8 = flags
    uint64_t blas_address;
};

struct TlasBuildPush {
    GpuInstanceXform* bda_inst_xform;
    GpuInstanceMeta*  bda_inst_meta;
    uint64_t*         bda_blas_table;
    VkAsInstance64*   bda_tlas_instances;
    uint              instance_count;
    uint              mesh_count;
    uint              pad0;
    uint              pad1;
};

[[vk::push_constant]]
ConstantBuffer<TlasBuildPush> pc;

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_build_tlas_instances(uint3 gid : SV_DispatchThreadID) {
    uint i = gid.x;
    if (i >= pc.instance_count) return;

    VkAsInstance64 dst;
    if (pc.mesh_count == 0u) {
        // Without a BLAS every instance is inactive.
        dst.row0 = float4(0.0f, 0.0f, 0.0f, 0.0f);
        dst.row1 = float4(0.0f, 0.0f, 0.0f, 0.0f);
        dst.row2 = float4(0.0f, 0.0f, 0.0f, 0.0f);
        dst.custom_index_and_mask = 0u;
        dst.sbt_offset_and_flags  = 0u;
        dst.blas_address          = 0ULL;
        pc.bda_tlas_instances[i]  = dst;
        return;
    }

    GpuInstanceMeta m = pc.bda_inst_meta[i];
    float3x4 xf = pc.bda_inst_xform[i].world_rel_cam;
    // Mask bit 0 (0x01) = sun shadow caster; bit 1 (0x02) = Sirius GI surface (Sanctum skylight canopy = 0x02 only)
    uint mask = (m.flags & MESH_SKYLIGHT) != 0u ? 0x02u : 0x03u;
    if (m.flags == 0u || (m.flags & INSTANCE_EMPTY_COVERAGE) != 0u || (m.entity_id & VIS_ENTITY_EDITOR_GIZMO_BIT) != 0u) {
        // Hidden or editor gizmo. A null BLAS would make the instance inactive, and a TLAS update must not
        // toggle that, so it stays active behind an empty mask, shrunk to a point with an invertible matrix.
        mask = 0u;
        xf[0] = float4(HIDDEN_SCALE, 0.0f, 0.0f, xf[0].w);
        xf[1] = float4(0.0f, HIDDEN_SCALE, 0.0f, xf[1].w);
        xf[2] = float4(0.0f, 0.0f, HIDDEN_SCALE, xf[2].w);
    }

    dst.row0 = xf[0];
    dst.row1 = xf[1];
    dst.row2 = xf[2];
    dst.custom_index_and_mask = (i & 0x00FFFFFFu) | (mask << 24u);
    uint flags = 0x01u; // VK_GEOMETRY_INSTANCE_TRIANGLE_FACING_CULL_DISABLE_BIT_KHR
    if ((m.flags & INSTANCE_ALPHA_TEST) != 0u) flags |= 0x08u; // VK_GEOMETRY_INSTANCE_FORCE_NO_OPAQUE_BIT_KHR
    dst.sbt_offset_and_flags = flags << 24u;
    dst.blas_address         = pc.bda_blas_table[m.mesh_asset_id < pc.mesh_count ? m.mesh_asset_id : 0u];
    pc.bda_tlas_instances[i] = dst;
}
