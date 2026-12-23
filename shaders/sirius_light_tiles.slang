// SiriusGI: GPU Light Tile Pre-Sampling Pass (128 tiles x 512 compact 32B samples = 2 MiB VRAM).
// Draws power-proportional emissive triangle points from the Vose Alias Table once per frame
// so ReSTIR GI, World Cache updates, and Specular RT read contiguous L1/L2-coherent candidates
// instead of performing per-pixel random multi-hop BDA pointer chasing.

#include "scene_common.slang"
#include "alpha_mask.slang"
#include "emission.slang"
#include "sirius_common.slang"

struct LightTileBuildPush64 {
    GpuInstanceXform*    bda_instances;
    GpuInstanceMeta*     bda_inst_meta;
    uint64_t             bda_mesh_assets;
    SiriusGlobalsGPU*    bda_sirius_globals;
    EmissiveTri32*       bda_emissive_tris;
    SiriusLightSample32* bda_light_tiles;
    uint                 emissive_tri_count;
    uint                 total_samples;
    uint                 frame_index;
    uint                 pad0;
};

[[vk::push_constant]]
ConstantBuffer<LightTileBuildPush64> lpc;

[shader("compute")]
[numthreads(64, 1, 1)]
void cs_sirius_light_tiles(uint3 tid : SV_DispatchThreadID) {
    uint idx = tid.x;
    if (idx >= lpc.total_samples || lpc.bda_light_tiles == nullptr) return;

    SiriusLightSample32 out_s = (SiriusLightSample32)0;
    if (lpc.emissive_tri_count == 0u || lpc.bda_emissive_tris == nullptr ||
        lpc.bda_instances == nullptr || lpc.bda_inst_meta == nullptr ||
        lpc.bda_mesh_assets == 0ULL || lpc.bda_sirius_globals == nullptr ||
        lpc.bda_sirius_globals[0].bda_materials == 0ULL) {
        lpc.bda_light_tiles[idx] = out_s;
        return;
    }

    uint rng_seed = idx ^ (lpc.frame_index * 747796405u + 2891336453u);
    uint rng = sirius_pcg_u32(rng_seed);

    uint n_em = lpc.emissive_tri_count;
    float u_pick = sirius_rand01(rng) * float(n_em);
    uint k = min(uint(u_pick), n_em - 1u);
    EmissiveTri32 et = lpc.bda_emissive_tris[k];
    if ((u_pick - float(k)) >= et.prob && et.alias_idx < n_em) {
        et = lpc.bda_emissive_tris[et.alias_idx];
    }

    GpuInstanceXform xf = lpc.bda_instances[et.inst_idx];
    GpuInstanceMeta  mt = lpc.bda_inst_meta[et.inst_idx];
    uint mid = (mt.mesh_asset_id < MAX_MESH_ASSETS_GPU) ? mt.mesh_asset_id : 0u;
    GpuMeshAsset mesh = ((GpuMeshAsset*)lpc.bda_mesh_assets)[mid];
    uint tb = et.prim_id * 3u;
    if (mesh.index_bda == 0ULL || mesh.vertex_pos_bda == 0ULL || tb + 2u >= mesh.index_count) {
        lpc.bda_light_tiles[idx] = out_s;
        return;
    }

    uint* idxs = (uint*)mesh.index_bda;
    float3* verts = (float3*)mesh.vertex_pos_bda;
    uint i0 = idxs[tb + 0u];
    uint i1 = idxs[tb + 1u];
    uint i2 = idxs[tb + 2u];
    float3 wp0 = mul(xf.world_rel_cam, float4(verts[i0], 1.0f));
    float3 wp1 = mul(xf.world_rel_cam, float4(verts[i1], 1.0f));
    float3 wp2 = mul(xf.world_rel_cam, float4(verts[i2], 1.0f));

    float r1 = sqrt(sirius_rand01(rng));
    float r2 = sirius_rand01(rng);
    float b0 = 1.0f - r1;
    float b1 = r1 * (1.0f - r2);
    float b2 = r1 * r2;
    float3 ep = wp0 * b0 + wp1 * b1 + wp2 * b2;

    float3 fn = cross(wp1 - wp0, wp2 - wp0);
    float fl2 = dot(fn, fn);
    float3 ne = (fl2 > 1e-30f) ? (fn * rsqrt(fl2)) : float3(0.0f, 1.0f, 0.0f);

    uint mcnt = max(lpc.bda_sirius_globals[0].pad.x, 1u);
    uint mi = et.mat_idx % mcnt;
    GpuMaterial32* mats = (GpuMaterial32*)lpc.bda_sirius_globals[0].bda_materials;
    GpuMaterialTexInfo16* tinfos = (GpuMaterialTexInfo16*)(lpc.bda_sirius_globals[0].bda_materials + uint64_t(MAX_GPU_MATERIALS_GPU) * 32ULL);
    float3 em = mats[mi].emissive;
    uint ds_bit = ((tinfos[mi].flags & MAT_FLAG_DOUBLE_SIDED) != 0u) ? 2u : 0u;

    uint slot = emission_slot(lpc.bda_sirius_globals[0].bda_materials, mi);
    if (slot < 4096u && mesh.vertex_attr_bda != 0ULL) {
        GpuVertexAttr32* attrs = (GpuVertexAttr32*)mesh.vertex_attr_bda;
        float2 uv = attrs[i0].uv * b0 + attrs[i1].uv * b1 + attrs[i2].uv * b2;
        em *= g_bindless_textures[NonUniformResourceIndex(slot)]
            .SampleLevel(g_bindless_samplers[1], uv, 0.0f).rgb;
    }

    float pdf_area = max((et.power * et.inv_total_power) / max(et.area, 1e-7f), 1e-8f);  // PAL admits area > 1e-7
    out_s.pos          = ep;
    out_s.normal_oct   = sirius_pack_oct_u16x2(ne);
    out_s.rad_rgb9e5   = sirius_pack_rgb9e5(em);
    out_s.inv_pdf_area = 1.0f / pdf_area;
    out_s.pdf_area     = pdf_area;
    out_s.flags        = 1u | ds_bit | ((et.inst_idx & 0x3FFFFFFFu) << 2u);
    lpc.bda_light_tiles[idx] = out_s;
}
