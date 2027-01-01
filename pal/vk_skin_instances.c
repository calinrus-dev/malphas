/* The list of skinned mesh instances and the skinning services of MalphasHostRenderTable. */
#include "vk_skin_internal.h"
#include <stdlib.h>
#include <string.h>

#ifndef MALPHAS_RG_STANDALONE

/* What a list changes, beside the live entries until all of it exists. */
typedef struct SkinStage {
    SkinnedMeshSlot poses[MALPHAS_SKIN_MAX_INSTANCES];
    PosedBlas       blas[MALPHAS_SKIN_MAX_INSTANCES];
} SkinStage;

static int32_t skin_create_instance(MalphasVkRenderer* r, uint32_t slot, uint32_t entry, SkinnedMeshSlot* out) {
    const VkFlags dev_loc = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    const VkFlags ssbo    = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    const VkFlags rt_in   = r->rt_enabled ? VK_BUFFER_USAGE_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT_KHR : 0u;
    *out = r->skin->meshes[slot];
    out->slot              = slot;
    out->mesh_index        = FIRST_POSED_MESH + entry;
    out->ext_palette       = NULL;
    out->ext_palette_bones = 0u;
    out->pose_changed      = 1u;
    memset(out->buf_palette, 0, sizeof(out->buf_palette));
    const VkDeviceSize vc = out->vertex_count, palette = (VkDeviceSize)out->joint_count * 48ULL;
    if (malphas_vk_create_bda_buffer_ex(r, vc * 12ULL, ssbo | rt_in, dev_loc, dev_loc, 0u, &out->buf_pos) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, vc * sizeof(GpuVertexAttr32), ssbo, dev_loc, dev_loc, 0u, &out->buf_attr) != 0) return -2;
    for (uint32_t f = 0u; palette && f < FRAMES_IN_FLIGHT; ++f) {
        if (malphas_vk_skin_create_buffer(r, palette, &out->buf_palette[f]) != 0) return -2;
    }
    out->dst_pos_bda  = out->buf_pos.bda;
    out->dst_attr_bda = out->buf_attr.bda;
    return 0;
}

/* The row of a slot with the vertices of the instance. A hole shows mesh 0, as any unused row. */
static GpuMeshAsset skin_mesh_row(const MalphasVkRenderer* r, const SkinnedMeshSlot* m, uint32_t* source) {
    *source = m->vertex_count ? r->skin->meshes[m->slot].mesh_index : 0u;
    GpuMeshAsset row = ((const GpuMeshAsset*)r->buf_mesh_assets.mapped)[*source];
    if (m->vertex_count) {
        row.vertex_pos_bda  = m->dst_pos_bda;
        row.vertex_attr_bda = m->dst_attr_bda;
    }
    return row;
}

/* Poses the new instances once, because their BLASes are built from those vertices. The queue is idle. */
static int32_t skin_build_blases(MalphasVkRenderer* r, SkinStage* next, uint32_t count) {
    const struct MalphasVkSkin* sk = r->skin;
    VkCommandBuffer cb = r->cmd_buf[0];
    BdaBuffer scratch = {0};
    const VkCommandBufferBeginInfo begin = {
        VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL
    };
    r->reset_cmd_buf(cb, 0u);
    if (r->begin_cmd_buf(cb, &begin) != VK_SUCCESS) return -2;
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, sk->pipe);
    for (uint32_t i = 0u; i < count; ++i) {
        PosedBlas* b = &next->blas[i];
        b->asset        = skin_mesh_row(r, &next->poses[i], &b->source_mesh);
        b->vertex_count = next->poses[i].vertex_count;
        malphas_vk_skin_dispatch(r, cb, &next->poses[i], 0u, sk->clip_count > 0u ? &sk->clips[0] : NULL, 0.0f);
    }
    malphas_vk_skin_barrier(r, cb);
    int32_t rc = malphas_vk_rt_build_posed(r, cb, next->blas, count, &scratch);
    const VkSubmitInfo submit = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1u, .pCommandBuffers = &cb };
    if (r->end_cmd_buf(cb) != VK_SUCCESS) rc = -2;
    if (rc == 0 && (r->queue_submit(r->queue, 1u, &submit, 0) != VK_SUCCESS || r->device_wait_idle(r->device) != VK_SUCCESS)) rc = -2;
    malphas_vk_destroy_bda_buffer(r, &scratch);
    return rc;
}

static int32_t skin_set_instances(MalphasVkRenderer* r, const uint32_t* slots, uint32_t count, uint32_t* out_first_mesh) {
    struct MalphasVkSkin* sk = r->skin;
    const uint32_t active = malphas_vk_skin_active_count(r);
    uint32_t added = 0u, changed = 0u, entry[MALPHAS_SKIN_MAX_INSTANCES]; /* the new poses, then the holes */
    if (count > MALPHAS_SKIN_MAX_INSTANCES) return -1;
    for (uint32_t i = 0u; i < count; ++i) {
        if (slots[i] != MALPHAS_SKIN_NO_SLOT && slots[i] >= active) return -1;
    }
    for (uint32_t hole = 0u; sk && hole < 2u; ++hole) {
        for (uint32_t i = 0u; i < MALPHAS_SKIN_MAX_INSTANCES; ++i) {
            const SkinnedMeshSlot* m = &sk->meshes[MALPHAS_SKIN_MAX_SLOTS + i];
            const uint32_t want = i < count ? slots[i] : MALPHAS_SKIN_NO_SLOT;
            if ((want == MALPHAS_SKIN_NO_SLOT ? 1u : 0u) != hole || want == (m->vertex_count ? m->slot : MALPHAS_SKIN_NO_SLOT)) continue;
            entry[changed++] = i;
            added += !hole;
        }
    }
    if (changed > 0u) {
        if (r->mesh_count > FIRST_POSED_MESH) return -2;
        SkinStage* next = (SkinStage*)calloc(1u, sizeof(*next));
        if (!next) return -2;
        int32_t rc = 0;
        for (uint32_t k = 0u; rc == 0 && k < added; ++k) rc = skin_create_instance(r, slots[entry[k]], entry[k], &next->poses[k]);
        const int has_blas = r->rt_enabled && r->rt_blas_count > 0u;
        if (rc == 0 && r->device_wait_idle(r->device) != VK_SUCCESS) rc = -2; /* frames in flight read the rows */
        if (rc == 0 && has_blas && added > 0u) rc = skin_build_blases(r, next, added);
        for (uint32_t k = 0u; k < changed; ++k) {
            const uint32_t mesh = FIRST_POSED_MESH + entry[k];
            SkinnedMeshSlot* live = &sk->meshes[MALPHAS_SKIN_MAX_SLOTS + entry[k]];
            if (rc == 0) {
                const SkinnedMeshSlot old = *live;
                uint32_t source;
                *live = next->poses[k];
                next->poses[k] = old;
                ((GpuMeshAsset*)r->buf_mesh_assets.mapped)[mesh] = skin_mesh_row(r, live, &source);
                r->mesh_vcounts[mesh]    = r->mesh_vcounts[source];
                r->mesh_bounds[mesh]     = r->mesh_bounds[source];
                r->mesh_alpha_mask[mesh] = r->mesh_alpha_mask[source];
                if (has_blas) malphas_vk_rt_swap_posed(r, mesh, &next->blas[k]);
            }
            malphas_vk_skin_destroy_instance(r, &next->poses[k]);
            malphas_vk_rt_destroy_posed(r, &next->blas[k]);
        }
        free(next);
        if (rc != 0) return rc;
    }
    *out_first_mesh = FIRST_POSED_MESH;
    return 0;
}

/* ---- MalphasHostRenderTable services (core-driven skeletal animation) ---- */

static int32_t render_skin_describe(void* ctx, uint32_t slot, void* out_desc) {
    const MalphasVkRenderer* r = (const MalphasVkRenderer*)ctx;
    if (!out_desc || slot >= malphas_vk_skin_active_count(r)) return -1;
    const SkinnedMeshSlot* m = &r->skin->meshes[slot];
    MalphasSkinDesc d;
    memset(&d, 0, sizeof(d));
    d.mesh_index         = m->mesh_index;
    d.joint_count        = m->joint_count;
    d.vertex_count       = m->vertex_count;
    d.generation         = (uint32_t)r->render_table.skin_generation;
    d.parents_ptr        = (uint64_t)(uintptr_t)m->parents;
    d.inv_bind_ptr       = (uint64_t)(uintptr_t)m->inv_bind;
    d.bind_trs_ptr       = (uint64_t)(uintptr_t)m->bind_trs;
    d.clip_count         = r->skin->clip_count;
    d.morph_target_count = m->morph_target_count;
    d.clips_ptr          = r->skin->clip_count > 0u ? (uint64_t)(uintptr_t)r->skin->clip_descs : 0ULL;
    d.morph_weights_ptr  = m->morph_target_count > 0u ? (uint64_t)(uintptr_t)m->baked_weights : 0ULL;
    memcpy(out_desc, &d, sizeof(d));
    return 0;
}

static int32_t render_skin_set_instances(void* ctx, const uint32_t* slots, uint32_t count, uint32_t* out_first_mesh) {
    return skin_set_instances((MalphasVkRenderer*)ctx, slots, count, out_first_mesh);
}

static int32_t render_skin_set_palette(void* ctx, uint32_t slot, const float* rows_3x4, uint32_t bone_count) {
    return malphas_vk_skin_set_external_palette((MalphasVkRenderer*)ctx, slot, rows_3x4, bone_count);
}

static int32_t render_skin_set_morph_weights(void* ctx, uint32_t slot, const float* weights, uint32_t target_count) {
    return malphas_vk_skin_set_morph_weights((MalphasVkRenderer*)ctx, slot, weights, target_count);
}

void* malphas_vk_renderer_render_table_ptr(void* renderer, MalphasImportGlbFn import_glb) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r) return NULL;
    r->render_table.ctx                    = r;
    r->render_table.skin_set_instances     = render_skin_set_instances;
    r->render_table.skin_describe          = render_skin_describe;
    r->render_table.skin_set_palette       = render_skin_set_palette;
    r->render_table.skin_set_morph_weights = render_skin_set_morph_weights;
    r->render_table.import_glb             = import_glb;
    return &r->render_table;
}

#else

typedef int malphas_vk_skin_instances_nonempty_tu;

#endif /* !MALPHAS_RG_STANDALONE */
