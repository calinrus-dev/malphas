// Conservative max-depth Hierarchical-Z (Hi-Z) pyramid builder in Slang.
// Mip 0 performs an exact conservative bounding-box max reduction from arbitrary
// framebuffer resolution D32_SFLOAT depth into power-of-two R32_SFLOAT Hi-Z Mip 0;
// subsequent mips perform exact 2x2 max reductions over the previous mip.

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
    uint dst_w;
    uint dst_h;
    uint is_depth_src;
    uint pad0;
};

[[vk::push_constant]]
ConstantBuffer<HizBuildPush> pc;

[shader("compute")]
[numthreads(8, 8, 1)]
void cs_hiz_downsample(uint3 gid : SV_DispatchThreadID) {
    if (gid.x >= pc.dst_w || gid.y >= pc.dst_h) {
        return;
    }

    float max_d = 0.0f;

    if (pc.is_depth_src != 0u) {
        uint x0 = (gid.x * pc.src_w) / pc.dst_w;
        uint x1 = min(((gid.x + 1u) * pc.src_w + pc.dst_w - 1u) / pc.dst_w, pc.src_w);
        uint y0 = (gid.y * pc.src_h) / pc.dst_h;
        uint y1 = min(((gid.y + 1u) * pc.src_h + pc.dst_h - 1u) / pc.dst_h, pc.src_h);
        if (x1 <= x0) x1 = min(x0 + 1u, pc.src_w);
        if (y1 <= y0) y1 = min(y0 + 1u, pc.src_h);

        Texture2D<float> depth_tex = g_bindless_textures[NonUniformResourceIndex(pc.src_slot)];
        for (uint y = y0; y < y1; ++y) {
            for (uint x = x0; x < x1; ++x) {
                float d = depth_tex.Load(int3(int(x), int(y), 0));
                max_d = max(max_d, d);
            }
        }
    } else {
        uint sx0 = min(gid.x * 2u, pc.src_w - 1u);
        uint sx1 = min(sx0 + 1u, pc.src_w - 1u);
        uint sy0 = min(gid.y * 2u, pc.src_h - 1u);
        uint sy1 = min(sy0 + 1u, pc.src_h - 1u);

        RWTexture2D<float> src_img = g_bindless_storage_images[NonUniformResourceIndex(pc.src_slot)];
        float d00 = src_img[int2(int(sx0), int(sy0))];
        float d10 = src_img[int2(int(sx1), int(sy0))];
        float d01 = src_img[int2(int(sx0), int(sy1))];
        float d11 = src_img[int2(int(sx1), int(sy1))];
        max_d = max(max(d00, d10), max(d01, d11));
    }

    g_bindless_storage_images[NonUniformResourceIndex(pc.dst_slot)][int2(gid.xy)] = max_d;
}
