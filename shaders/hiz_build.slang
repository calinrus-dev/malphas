// Conservative max-depth Hierarchical-Z (Hi-Z) pyramid builder in Slang.
// One dispatch reduces its source into six consecutive mips. The first is an exact
// conservative bounding-box max of the D32_SFLOAT framebuffer depth (any resolution) or a
// 2x2 max of the previous mip. The other five are exact 2x2 max reductions of the first,
// done in registers and shared memory over one 32x32 tile per group.

[[vk::binding(2, 0)]]
Texture2D<float> g_bindless_textures[];

[[vk::binding(4, 0)]]
[[vk::image_format("r32f")]]
RWTexture2D<float> g_bindless_storage_images[];

struct HizBuildPush {
    uint src_slot;
    uint dst_slot;
    uint src_w;
    uint src_h;
    uint dst_w; // Power of two, like dst_h
    uint dst_h;
    uint is_depth_src;
    uint tail_slots; // Storage slots of the five mips after dst_slot, 6 bits each
};

[[vk::push_constant]]
ConstantBuffer<HizBuildPush> pc;

groupshared float gs_max[16][16];

// Texels past the mip edge return 0, the identity of max.
float reduce_source(uint2 dst) {
    float max_d = 0.0f;
    uint2 dst_size = uint2(pc.dst_w, pc.dst_h);
    if (all(dst < dst_size)) {
        uint2 src_size = uint2(pc.src_w, pc.src_h);
        if (pc.is_depth_src != 0u) {
            uint2 shift = firstbithigh(dst_size);
            uint2 p0 = (dst * src_size) >> shift;
            uint2 p1 = ((dst + 1u) * src_size + dst_size - 1u) >> shift;
            Texture2D<float> depth_tex = g_bindless_textures[NonUniformResourceIndex(pc.src_slot)];
            // Below 4096 pixels a footprint fits in one 3x3 block. Unrolled loads overlap their latency.
            for (uint y = p0.y; y < p1.y; y += 3u) {
                for (uint x = p0.x; x < p1.x; x += 3u) {
                    [unroll]
                    for (uint i = 0u; i < 9u; ++i) {
                        uint2 p = min(uint2(x + i % 3u, y + i / 3u), p1 - 1u);
                        max_d = max(max_d, depth_tex.Load(int3(int2(p), 0)));
                    }
                }
            }
        } else {
            uint2 p0 = min(dst * 2u, src_size - 1u);
            uint2 p1 = min(p0 + 1u, src_size - 1u);
            RWTexture2D<float> src_img = g_bindless_storage_images[NonUniformResourceIndex(pc.src_slot)];
            max_d = max(max(src_img[p0], src_img[uint2(p1.x, p0.y)]),
                        max(src_img[uint2(p0.x, p1.y)], src_img[p1]));
        }
    }
    return max_d;
}

void store_mip(uint level, uint2 p, float max_d) {
    uint2 size = uint2(pc.dst_w, pc.dst_h) >> level;
    if (any(size != 0u) && all(p < max(size, 1u))) {
        uint slot = (level == 0u) ? pc.dst_slot : ((pc.tail_slots >> (6u * (level - 1u))) & 63u);
        g_bindless_storage_images[NonUniformResourceIndex(slot)][p] = max_d;
    }
}

[shader("compute")]
[numthreads(16, 16, 1)]
void cs_hiz_downsample(uint3 gid : SV_DispatchThreadID, uint3 lid : SV_GroupThreadID) {
    float max_d = 0.0f;
    [unroll]
    for (uint i = 0u; i < 4u; ++i) {
        uint2 texel = gid.xy * 2u + uint2(i & 1u, i >> 1u);
        float d = reduce_source(texel);
        store_mip(0u, texel, d);
        max_d = max(max_d, d);
    }
    store_mip(1u, gid.xy, max_d);
    gs_max[lid.y][lid.x] = max_d;

    // Each level keeps its result in the top-left thread of the 2x2 block it reduced.
    [unroll]
    for (uint level = 2u; level < 6u; ++level) {
        GroupMemoryBarrierWithGroupSync();
        uint span = 1u << (level - 2u);
        if (all((lid.xy & (2u * span - 1u)) == 0u)) {
            max_d = max(max(max_d, gs_max[lid.y][lid.x + span]),
                        max(gs_max[lid.y + span][lid.x], gs_max[lid.y + span][lid.x + span]));
            gs_max[lid.y][lid.x] = max_d;
            store_mip(level, gid.xy >> (level - 1u), max_d);
        }
    }
}
