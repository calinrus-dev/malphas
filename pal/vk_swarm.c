#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_swarm.h"
#include "vk_bootstrap.h"

#if !defined(MALPHAS_RG_STANDALONE)

#include "vk_internal.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SWARM_DIRTY_RANGES 32u
#define SWARM_DIRTY_GAP    1024u /* 32 KiB of voxels cost less than another copy and dispatch */

typedef struct SwarmRange {
    uint32_t first;
    uint32_t end;
} SwarmRange;

#define VOXEL_LATTICES    1024u /* a power of two. Two lattices that share an entry only make the choice of cells worse */
#define VOXEL_GRID_MARGIN 8.0f  /* cells that the camera moves before the grid follows: one brick */

#define CHANGED_BOX_SPAN  4.0f  /* metres that a box of joined cubes may span. The World Cache widens each by 1.5 m anyway */

/* Visible voxels of one scale whose corners lie at the same fraction of a cell. */
typedef struct VoxelLattice {
    uint32_t count;
    float    cell;
    float    phase[3];
} VoxelLattice;

struct MalphasVkSwarmExt {
    BdaBuffer buf_alive_bitset;
    BdaBuffer buf_free_stack;
    BdaBuffer buf_voxel_in[FRAMES_IN_FLIGHT];
    MalphasVoxelInstance32* voxels; /* host writes land here; each slot's buffer gets its range after its fence */
    BdaBuffer buf_control[FRAMES_IN_FLIGHT];
    BdaBuffer buf_event_ring[FRAMES_IN_FLIGHT];
    uint32_t* voxel_vis_bitset; /* CPU-cached RAM mirror for zero WC BAR reads on write_voxels */
    uint32_t  last_event_count;
    uint32_t  last_alive_count;
    uint32_t  total_events_drained;
    uint32_t  voxel_visible_count;
    uint32_t  dirty_count;
    SwarmRange dirty[SWARM_DIRTY_RANGES]; /* slots written since the last frame, apart from each other */
    BdaBuffer buf_grid;
    uint32_t  grid_stale;   /* a cube changed or the window moved since the last build */
    uint32_t  grid_lattice; /* the entry of lattices that most visible voxels share */
    float     grid_cell;    /* cell, phase and origin of the last window */
    float     grid_phase[3];
    float     grid_origin[3];
    VoxelLattice lattices[VOXEL_LATTICES];
    BdaBuffer buf_boxes[FRAMES_IN_FLIGHT];
    uint32_t  box_count; /* one past the capacity if some are missing */
    DirtyWorldAabb boxes[DIRTY_AABB_CAPACITY]; /* around the cubes that came, moved or went since the last frame */
};

/* Adds a cube to what the World Cache forgets. A moved voxel gives its old and its new cube in turn, so each one may join
 * either of the last two boxes. */
static void add_changed_box(struct MalphasVkSwarmExt* s, const MalphasVoxelInstance32* v) {
    const float h = 0.5f * v->scale;
    const DirtyWorldAabb b = {
        v->pos[0] - h, v->pos[1] - h, v->pos[2] - h, 0u, v->pos[0] + h, v->pos[1] + h, v->pos[2] + h, 1u
    };
    if (s->box_count > DIRTY_AABB_CAPACITY) return;
    for (uint32_t i = 1u; i <= 2u && i <= s->box_count; ++i) {
        DirtyWorldAabb* const last = &s->boxes[s->box_count - i];
        const DirtyWorldAabb u = {
            fminf(last->min_x, b.min_x), fminf(last->min_y, b.min_y), fminf(last->min_z, b.min_z), 0u,
            fmaxf(last->max_x, b.max_x), fmaxf(last->max_y, b.max_y), fmaxf(last->max_z, b.max_z), 1u
        };
        if (u.max_x - u.min_x > CHANGED_BOX_SPAN || u.max_y - u.min_y > CHANGED_BOX_SPAN ||
            u.max_z - u.min_z > CHANGED_BOX_SPAN) continue;
        *last = u;
        return;
    }
    if (s->box_count < DIRTY_AABB_CAPACITY) s->boxes[s->box_count] = b;
    ++s->box_count;
}

/* Counts a visible voxel in, or out with the bits it came in with. The grid takes its cells from the largest count. */
static void count_voxel(struct MalphasVkSwarmExt* s, const MalphasVoxelInstance32* v, uint32_t in) {
    float phase[3];
    uint32_t key;
    memcpy(&key, &v->scale, sizeof(key));
    for (uint32_t a = 0u; a < 3u; ++a) {
        const float corner = v->pos[a] / v->scale - 0.5f;
        const float part   = corner - floorf(corner);
        phase[a] = part > 0.0f ? part : 0.0f; /* NaN too */
        key = key * 31u + ((uint32_t)(phase[a] * 16.0f + 0.5f) & 15u);
    }
    VoxelLattice* const l = &s->lattices[(key * 2654435761u) >> 22u];
    if (!in) { --l->count; return; }
    if (l->count++ == 0u) {
        l->cell = fminf(fmaxf(v->scale, 1e-3f), 1e4f);
        memcpy(l->phase, phase, sizeof(phase));
    }
}

/* Adds slots to what the next frame copies. Near ranges become one. Without room, the one that grows least takes them. */
static void swarm_mark_dirty(struct MalphasVkSwarmExt* s, uint32_t first, uint32_t end) {
    for (uint32_t i = 0u; i < s->dirty_count;) {
        const SwarmRange g = s->dirty[i];
        if (first > g.end + SWARM_DIRTY_GAP || g.first > end + SWARM_DIRTY_GAP) { ++i; continue; }
        first = first < g.first ? first : g.first;
        end   = end > g.end ? end : g.end;
        s->dirty[i] = s->dirty[--s->dirty_count];
        i = 0u;
    }
    if (s->dirty_count == SWARM_DIRTY_RANGES) {
        uint32_t best = 0u, least = UINT32_MAX;
        for (uint32_t i = 0u; i < SWARM_DIRTY_RANGES; ++i) {
            const SwarmRange g = s->dirty[i];
            const uint32_t apart = first > g.end ? first - g.end : g.first - end;
            if (apart < least) { least = apart; best = i; }
        }
        first = first < s->dirty[best].first ? first : s->dirty[best].first;
        end   = end > s->dirty[best].end ? end : s->dirty[best].end;
        s->dirty[best] = s->dirty[--s->dirty_count];
        swarm_mark_dirty(s, first, end);
        return;
    }
    s->dirty[s->dirty_count++] = (SwarmRange){ first, end };
}

static uint32_t swarm_popcount(uint32_t v) {
    v -= (v >> 1u) & 0x55555555u;
    v  = (v & 0x33333333u) + ((v >> 2u) & 0x33333333u);
    return (((v + (v >> 4u)) & 0x0F0F0F0Fu) * 0x01010101u) >> 24u;
}

int32_t malphas_vk_swarm_create_pipelines(MalphasVkRenderer* r, const char* shader_dir) {
    if (!r || !r->device || !shader_dir) return -1;

    VkPushConstantRange pcr = {
        VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(SwarmPushConstantsGPU)
    };
    VkPipelineLayoutCreateInfo plci;
    memset(&plci, 0, sizeof(plci));
    plci.sType                  = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO;
    plci.pushConstantRangeCount = 1u;
    plci.pPushConstantRanges    = &pcr;
    if (r->create_pipe_layout(r->device, &plci, NULL, &r->swarm_layout) != VK_SUCCESS) {
        return -2;
    }

    VkShaderModule init_cs = malphas_vk_load_spv_module(r, shader_dir, "gpu_swarm_init.comp.spv");
    VkShaderModule step_cs = malphas_vk_load_spv_module(r, shader_dir, "gpu_swarm_step.comp.spv");
    VkShaderModule grid_cs = malphas_vk_load_spv_module(r, shader_dir, "voxel_grid.comp.spv");
    int32_t rc = 0;
    if (!init_cs || !step_cs) {
        rc = 0;
    } else {
        VkComputePipelineCreateInfo cpci;
        memset(&cpci, 0, sizeof(cpci));
        cpci.sType        = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO;
        cpci.stage.sType  = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
        cpci.stage.stage  = VK_SHADER_STAGE_COMPUTE_BIT;
        cpci.stage.pName  = "main";
        cpci.layout       = r->swarm_layout;

        cpci.stage.module = init_cs;
        if (r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &r->swarm_init_pipe) != VK_SUCCESS) rc = -3;
        cpci.stage.module = step_cs;
        if (rc == 0 && r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &r->swarm_step_pipe) != VK_SUCCESS) rc = -4;
        cpci.stage.module = grid_cs;
        if (rc == 0 && grid_cs && r->create_comp_pipes(r->device, 0, 1u, &cpci, NULL, &r->voxel_grid_pipe) != VK_SUCCESS) rc = -5;
    }
    if (init_cs) r->destroy_shader_module(r->device, init_cs, NULL);
    if (step_cs) r->destroy_shader_module(r->device, step_cs, NULL);
    if (grid_cs) r->destroy_shader_module(r->device, grid_cs, NULL);
    return rc;
}

void malphas_vk_swarm_destroy_pipelines(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->swarm_init_pipe) { r->destroy_pipe(r->device, r->swarm_init_pipe, NULL); r->swarm_init_pipe = 0; }
    if (r->swarm_step_pipe) { r->destroy_pipe(r->device, r->swarm_step_pipe, NULL); r->swarm_step_pipe = 0; }
    if (r->voxel_grid_pipe) { r->destroy_pipe(r->device, r->voxel_grid_pipe, NULL); r->voxel_grid_pipe = 0; }
    if (r->swarm_layout)    { r->destroy_pipe_layout(r->device, r->swarm_layout, NULL); r->swarm_layout = 0; }
}

void malphas_vk_swarm_destroy(MalphasVkRenderer* r) {
    if (!r) return;
    if (r->swarm_ext) {
        malphas_vk_destroy_bda_buffer(r, &r->swarm_ext->buf_alive_bitset);
        malphas_vk_destroy_bda_buffer(r, &r->swarm_ext->buf_free_stack);
        malphas_vk_destroy_bda_buffer(r, &r->swarm_ext->buf_grid);
        for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) {
            malphas_vk_destroy_bda_buffer(r, &r->swarm_ext->buf_voxel_in[i]);
            malphas_vk_destroy_bda_buffer(r, &r->swarm_ext->buf_boxes[i]);
            malphas_vk_destroy_bda_buffer(r, &r->swarm_ext->buf_control[i]);
            malphas_vk_destroy_bda_buffer(r, &r->swarm_ext->buf_event_ring[i]);
        }
        free(r->swarm_ext->voxel_vis_bitset);
        free(r->swarm_ext->voxels);
        free(r->swarm_ext);
        r->swarm_ext = NULL;
    }
    malphas_vk_destroy_bda_buffer(r, &r->buf_swarm_pos);
    malphas_vk_destroy_bda_buffer(r, &r->buf_swarm_vel);
    malphas_vk_destroy_bda_buffer(r, &r->buf_swarm_meta);
    r->swarm_count      = 0u;
    r->swarm_needs_init = 0u;
}

/* Static instances are uploaded once, so a larger table must carry the current rows over. */
static void carry_instance_rows(MalphasVkRenderer* r, const BdaBuffer* const src[3], const BdaBuffer* const dst[3]) {
    VkCommandBuffer cb = r->cmd_buf[0];
    r->reset_cmd_buf(cb, 0u);
    VkCommandBufferBeginInfo cbbi = {
        VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, NULL, VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT, NULL
    };
    r->begin_cmd_buf(cb, &cbbi);
    for (uint32_t i = 0u; i < 3u; ++i) r->cmd_fill_buffer(cb, dst[i]->buf, 0ULL, VK_WHOLE_SIZE, 0u);
    VkMemoryBarrier2 mb = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT
    };
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep);
    for (uint32_t i = 0u; i < 3u; ++i) {
        const VkBufferCopy rows = { 0ULL, 0ULL, src[i]->size };
        r->cmd_copy_buf(cb, src[i]->buf, dst[i]->buf, 1u, &rows);
    }
    r->end_cmd_buf(cb);

    VkSubmitInfo si;
    memset(&si, 0, sizeof(si));
    si.sType              = VK_STRUCTURE_TYPE_SUBMIT_INFO;
    si.commandBufferCount = 1u;
    si.pCommandBuffers    = &cb;
    r->queue_submit(r->queue, 1u, &si, 0);
    r->device_wait_idle(r->device);
}

static int32_t grow_instance_buffers(MalphasVkRenderer* r, uint32_t new_cap) {
    if (new_cap <= r->instance_capacity) return 0;

    const VkFlags ssbo_clr  = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT |
                              VK_BUFFER_USAGE_TRANSFER_SRC_BIT;
    const VkFlags ind_usage = ssbo_clr | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT;
    const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;

    BdaBuffer n_xf, n_mt, n_p1, n_p2, n_vf;
    memset(&n_xf, 0, sizeof(n_xf));
    memset(&n_mt, 0, sizeof(n_mt));
    memset(&n_p1, 0, sizeof(n_p1));
    memset(&n_p2, 0, sizeof(n_p2));
    memset(&n_vf, 0, sizeof(n_vf));

    if (malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)new_cap * sizeof(GpuInstanceXform), ssbo_clr, dev_local, dev_local, 0u, &n_xf) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)new_cap * sizeof(GpuInstanceMeta), ssbo_clr, dev_local, dev_local, 0u, &n_mt) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)new_cap * sizeof(VkDrawIndexedIndirectCommand), ind_usage, dev_local, dev_local, 0u, &n_p1) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)new_cap * sizeof(VkDrawIndexedIndirectCommand), ind_usage, dev_local, dev_local, 0u, &n_p2) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, (VkDeviceSize)new_cap * sizeof(uint32_t), ssbo_clr, dev_local, dev_local, 0u, &n_vf) != 0) {
        malphas_vk_destroy_bda_buffer(r, &n_xf);
        malphas_vk_destroy_bda_buffer(r, &n_mt);
        malphas_vk_destroy_bda_buffer(r, &n_p1);
        malphas_vk_destroy_bda_buffer(r, &n_p2);
        malphas_vk_destroy_bda_buffer(r, &n_vf);
        return -3;
    }

    if (r->device && r->device_wait_idle) r->device_wait_idle(r->device);
    /* Before the first frame there is nothing to keep: the frame preamble clears the new tables. */
    if (r->scene_buffers_cleared) {
        const BdaBuffer* const old_rows[3] = { &r->buf_inst_xform, &r->buf_inst_meta, &r->buf_vis_flags };
        const BdaBuffer* const new_rows[3] = { &n_xf, &n_mt, &n_vf };
        carry_instance_rows(r, old_rows, new_rows);
    }
    malphas_vk_destroy_bda_buffer(r, &r->buf_inst_xform);
    malphas_vk_destroy_bda_buffer(r, &r->buf_inst_meta);
    malphas_vk_destroy_bda_buffer(r, &r->buf_indirect_p1);
    malphas_vk_destroy_bda_buffer(r, &r->buf_indirect_p2);
    malphas_vk_destroy_bda_buffer(r, &r->buf_vis_flags);

    r->buf_inst_xform        = n_xf;
    r->buf_inst_meta         = n_mt;
    r->buf_indirect_p1       = n_p1;
    r->buf_indirect_p2       = n_p2;
    r->buf_vis_flags         = n_vf;
    r->instance_capacity     = new_cap;
    return 0;
}

int32_t malphas_vk_swarm_configure(MalphasVkRenderer* r, uint32_t count, uint32_t mode) {
    if (!r || !r->device) return -1;
    if (count > MALPHAS_SWARM_MAX_ENTITIES) count = MALPHAS_SWARM_MAX_ENTITIES;

    if (r->device_wait_idle) r->device_wait_idle(r->device);
    if (r->swarm_ext && r->swarm_mode == MALPHAS_SWARM_MODE_EXTERNAL_VOXEL && r->swarm_count > 0u) {
        r->voxel_cache_reset = 1u;
    }
    malphas_vk_swarm_destroy(r);
    if (count == 0u) return 0;
    if (!r->swarm_init_pipe || !r->swarm_step_pipe) return -2;

    const uint32_t base_slot = MALPHAS_SWARM_CPU_RESERVE;
    const uint32_t need_cap  = base_slot + count;
    if (need_cap > r->instance_capacity) {
        if (grow_instance_buffers(r, need_cap) != 0) return -3;
    }

    const VkFlags ssbo      = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    const VkFlags dev_local = VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT;
    /* Coherent host-cached system RAM for N+1 GpuToCpuEventRing (zero WC BAR reads) */
    const VkFlags host_coh  = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    const VkFlags host_pref = host_coh | VK_MEMORY_PROPERTY_HOST_CACHED_BIT;
    const VkFlags rebar_pref = dev_local | host_coh;
    const uint32_t is_voxel_mode    = (mode == MALPHAS_SWARM_MODE_EXTERNAL_VOXEL) ? 1u : 0u;
    const VkDeviceSize soa_bytes    = (VkDeviceSize)count * 16ULL;
    const VkDeviceSize voxel_bytes  = (VkDeviceSize)count * (VkDeviceSize)sizeof(MalphasVoxelInstance32);
    const VkDeviceSize bitset_bytes = (VkDeviceSize)(((count + 31u) / 32u) * 4u);
    const VkDeviceSize free_bytes   = (VkDeviceSize)count * 4ULL;
    const VkDeviceSize ring_bytes   = (VkDeviceSize)MALPHAS_SWARM_EVENT_RING_CAP * sizeof(GpuSwarmEvent32);

    r->swarm_ext = (struct MalphasVkSwarmExt*)calloc(1u, sizeof(struct MalphasVkSwarmExt));
    if (!r->swarm_ext) return -4;

    if (is_voxel_mode) {
        const size_t vis_words = (size_t)((count + 31u) / 32u);
        r->swarm_ext->voxel_vis_bitset = (uint32_t*)calloc(vis_words > 0u ? vis_words : 1u, sizeof(uint32_t));
        r->swarm_ext->voxels = (MalphasVoxelInstance32*)calloc(count, sizeof(MalphasVoxelInstance32));
        if (!r->swarm_ext->voxel_vis_bitset || !r->swarm_ext->voxels ||
            (r->voxel_grid_pipe && malphas_vk_create_bda_buffer_ex(r, MALPHAS_VOXEL_GRID_BYTES, ssbo, dev_local, dev_local, 0u, &r->swarm_ext->buf_grid) != 0) ||
            malphas_vk_create_bda_buffer_ex(r, bitset_bytes, ssbo, dev_local, dev_local, 0u, &r->swarm_ext->buf_alive_bitset) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, free_bytes, ssbo, dev_local, dev_local, 0u, &r->swarm_ext->buf_free_stack) != 0) {
            malphas_vk_swarm_destroy(r);
            return -4;
        }
        swarm_mark_dirty(r->swarm_ext, 0u, count);
    } else if (
        malphas_vk_create_bda_buffer_ex(r, soa_bytes, ssbo, dev_local, dev_local, 0u, &r->buf_swarm_pos) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, soa_bytes, ssbo, dev_local, dev_local, 0u, &r->buf_swarm_vel) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, soa_bytes, ssbo, dev_local, dev_local, 0u, &r->buf_swarm_meta) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, bitset_bytes, ssbo, dev_local, dev_local, 0u, &r->swarm_ext->buf_alive_bitset) != 0 ||
        malphas_vk_create_bda_buffer_ex(r, free_bytes, ssbo, dev_local, dev_local, 0u, &r->swarm_ext->buf_free_stack) != 0
    ) {
        malphas_vk_swarm_destroy(r);
        return -4;
    }
    for (uint32_t i = 0u; i < FRAMES_IN_FLIGHT; ++i) {
        if ((is_voxel_mode && malphas_vk_create_bda_buffer_ex(r, voxel_bytes, ssbo, rebar_pref, host_coh, 1u, &r->swarm_ext->buf_voxel_in[i]) != 0) ||
            (is_voxel_mode && malphas_vk_create_bda_buffer_ex(r, sizeof(r->swarm_ext->boxes), VK_BUFFER_USAGE_TRANSFER_SRC_BIT, host_coh, host_coh, 1u, &r->swarm_ext->buf_boxes[i]) != 0) ||
            malphas_vk_create_bda_buffer_ex(r, sizeof(GpuSwarmControl64), ssbo, host_pref, host_coh, 1u, &r->swarm_ext->buf_control[i]) != 0 ||
            malphas_vk_create_bda_buffer_ex(r, ring_bytes, ssbo, host_pref, host_coh, 1u, &r->swarm_ext->buf_event_ring[i]) != 0) {
            malphas_vk_swarm_destroy(r);
            return -5;
        }
    }

    r->swarm_count                = count;
    r->swarm_base_slot            = base_slot;
    r->swarm_mode                 = mode;
    r->swarm_needs_init           = 1u;
    r->swarm_ext->last_alive_count = is_voxel_mode ? 0u : count;
    const VkDeviceSize state_bytes = (is_voxel_mode ? voxel_bytes * FRAMES_IN_FLIGHT : (soa_bytes * 3ULL)) + bitset_bytes + free_bytes +
                                     r->swarm_ext->buf_grid.size;
    fprintf(stderr, "GPU_SWARM | active=%u mode=%u base_slot=%u inst_cap=%u state_vram=%.2fMiB event_ring=%u\n",
            count, mode, base_slot, r->instance_capacity,
            (double)state_bytes / (1024.0 * 1024.0),
            MALPHAS_SWARM_EVENT_RING_CAP);
    return 0;
}

int32_t malphas_vk_swarm_write_voxels(
    MalphasVkRenderer*            r,
    uint32_t                      first_slot,
    const MalphasVoxelInstance32* voxels_ptr,
    uint32_t                      count
) {
    if (!r || !r->swarm_ext || r->swarm_count == 0u || r->swarm_mode != MALPHAS_SWARM_MODE_EXTERNAL_VOXEL) {
        return -1;
    }
    if (first_slot > r->swarm_count || count > r->swarm_count - first_slot) {
        return -3;
    }
    if (count == 0u) return 0;
    if (!voxels_ptr) return -2;
    if (!r->swarm_ext->voxels || !r->swarm_ext->voxel_vis_bitset) return -4;

    /* One bitset word at a time in cached CPU RAM (0 WC BAR reads), copying each block while it is in L1. */
    struct MalphasVkSwarmExt* const s = r->swarm_ext;
    for (uint32_t done = 0u; done < count;) {
        const uint32_t slot = first_slot + done;
        const uint32_t bit  = slot & 31u;
        const uint32_t n    = count - done < 32u - bit ? count - done : 32u - bit;
        const MalphasVoxelInstance32* const src = voxels_ptr + done;
        uint32_t visible = 0u;
        for (uint32_t i = 0u; i < n; ++i) {
            visible |= (uint32_t)((src[i].scale > 0.0f) & ((src[i].flags & MALPHAS_VOXEL_FLAG_HIDDEN) == 0u)) << i;
        }
        visible <<= bit;
        uint32_t* const word = &s->voxel_vis_bitset[slot >> 5u];
        const uint32_t was = *word & ((UINT32_MAX >> (32u - n)) << bit);
        s->voxel_visible_count += swarm_popcount(visible) - swarm_popcount(was);
        *word ^= was ^ visible;
        for (uint32_t i = 0u; i < n; ++i) {
            const MalphasVoxelInstance32* const old = s->voxels + slot + i;
            const uint32_t on = (visible >> (bit + i)) & 1u, off = (was >> (bit + i)) & 1u;
            /* The grid holds cubes. It reads their color from the instances, so a new color needs no build. */
            if (on == off && (!on || memcmp(old, src + i, offsetof(MalphasVoxelInstance32, color_argb)) == 0)) {
                /* The grid also lists the lamps. */
                if (on && ((old->flags ^ src[i].flags) & MALPHAS_VOXEL_FLAG_EMISSIVE)) s->grid_stale = 1u;
                continue;
            }
            if (off) { count_voxel(s, old, 0u);     add_changed_box(s, old); }
            if (on)  { count_voxel(s, src + i, 1u); add_changed_box(s, src + i); }
            s->grid_stale = 1u;
        }
        memcpy(s->voxels + slot, src, (size_t)n * sizeof(*src));
        done += n;
    }
    swarm_mark_dirty(s, first_slot, first_slot + count);
    return 0;
}

void malphas_vk_swarm_record_pass(
    MalphasVkRenderer* r,
    void*              cmd_buf,
    uint32_t           frame_slot,
    uint32_t           frame_index,
    float              dt,
    float              sim_time
) {
    if (!r || r->swarm_count == 0u || !r->swarm_step_pipe || !r->swarm_ext) return;
    VkCommandBuffer cb = (VkCommandBuffer)cmd_buf;
    const uint32_t fi  = frame_slot & 1u;

    const uint32_t is_voxel_mode = (r->swarm_mode == MALPHAS_SWARM_MODE_EXTERNAL_VOXEL) ? 1u : 0u;

    GpuSwarmControl64* ctrl = (GpuSwarmControl64*)r->swarm_ext->buf_control[fi].mapped;
    if (ctrl) {
        ctrl->alive_count      = is_voxel_mode
            ? r->swarm_ext->voxel_visible_count
            : r->swarm_count;
        ctrl->free_head        = 0u;
        ctrl->event_write_head = 0u;
        ctrl->event_dropped    = 0u;
        ctrl->despawn_count    = 0u;
        ctrl->respawn_count    = 0u;
        ctrl->frame_index      = frame_index;
        if (r->swarm_needs_init) {
            ctrl->compaction_cursor = 0u;
        }
    }

    /* The other frame in flight may still be reading its buffer; this slot's fence has been waited. The step
     * shader reads only the dispatched ranges, so the rest of this buffer may be stale. */
    for (uint32_t i = 0u; is_voxel_mode && i < r->swarm_ext->dirty_count; ++i) {
        const SwarmRange g = r->swarm_ext->dirty[i];
        memcpy((MalphasVoxelInstance32*)r->swarm_ext->buf_voxel_in[fi].mapped + g.first,
               r->swarm_ext->voxels + g.first, (size_t)(g.end - g.first) * sizeof(MalphasVoxelInstance32));
    }

    SwarmPushConstantsGPU spc;
    memset(&spc, 0, sizeof(spc));
    spc.bda_pos_scale    = is_voxel_mode ? r->swarm_ext->buf_voxel_in[fi].bda : r->buf_swarm_pos.bda;
    spc.bda_vel_phase    = is_voxel_mode ? 0ULL : r->buf_swarm_vel.bda;
    spc.bda_orbit_meta   = is_voxel_mode ? 0ULL : r->buf_swarm_meta.bda;
    spc.bda_inst_xform   = r->buf_inst_xform.bda;
    spc.bda_inst_meta    = r->buf_inst_meta.bda;
    spc.bda_mesh_bounds  = r->buf_mesh_bounds.bda;
    spc.bda_alive_bitset = r->swarm_ext->buf_alive_bitset.bda;
    spc.bda_free_stack   = r->swarm_ext->buf_free_stack.bda;
    spc.bda_control      = r->swarm_ext->buf_control[fi].bda;
    spc.bda_event_ring   = r->swarm_ext->buf_event_ring[fi].bda;
    spc.swarm_count      = r->swarm_count;
    spc.inst_base_slot   = r->swarm_base_slot;
    spc.mesh_count       = r->mesh_count > 0u ? r->mesh_count : 1u;
    spc.material_count   = r->material_count > 0u ? r->material_count : 10u;
    spc.dt               = dt;
    spc.sim_time         = sim_time;
    spc.seed             = 0x51A7F00Du;
    spc.mode             = r->swarm_mode;
    spc.dirty_first      = is_voxel_mode ? 0u : frame_index;
    spc.dirty_count      = r->swarm_count;

    const uint32_t wg = (r->swarm_count + 63u) / 64u;
    if (r->swarm_needs_init) {
        r->cmd_fill_buffer(cb, r->swarm_ext->buf_alive_bitset.buf, 0ULL, VK_WHOLE_SIZE, is_voxel_mode ? 0u : 0xFFFFFFFFu);
        r->cmd_fill_buffer(cb, r->swarm_ext->buf_free_stack.buf,   0ULL, VK_WHOLE_SIZE, 0u);
        VkMemoryBarrier2 mb0 = {
            VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
            VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
            VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
        };
        VkDependencyInfo dep0 = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb0, 0u, NULL, 0u, NULL };
        r->cmd_barrier2(cb, &dep0);

        if (!is_voxel_mode) {
            r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->swarm_init_pipe);
            r->cmd_push_constants(cb, r->swarm_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(spc), &spc);
            r->cmd_dispatch(cb, wg, 1u, 1u);
            VkMemoryBarrier2 mb = {
                VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
                VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
                VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
            };
            VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
            r->cmd_barrier2(cb, &dep);
        }
        r->swarm_needs_init = 0u;
    }

    const uint32_t steps = is_voxel_mode ? r->swarm_ext->dirty_count : 1u;
    if (steps) r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->swarm_step_pipe);
    for (uint32_t i = 0u; i < steps; ++i) {
        if (is_voxel_mode) {
            spc.dirty_first = r->swarm_ext->dirty[i].first;
            spc.dirty_count = r->swarm_ext->dirty[i].end - spc.dirty_first;
        }
        r->cmd_push_constants(cb, r->swarm_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(spc), &spc);
        r->cmd_dispatch(cb, (spc.dirty_count + 63u) / 64u, 1u, 1u);
    }
    r->swarm_ext->dirty_count = 0u;
}

uint64_t malphas_vk_swarm_follow_grid(MalphasVkRenderer* r, const float camera[3]) {
    struct MalphasVkSwarmExt* const s = r->swarm_ext;
    if (!s || !s->buf_grid.buf || s->voxel_visible_count == 0u) return 0ULL;
    for (uint32_t i = 0u; s->grid_stale && i < VOXEL_LATTICES; ++i) {
        if (s->lattices[i].count > s->lattices[s->grid_lattice].count) s->grid_lattice = i;
    }
    const VoxelLattice* const l = &s->lattices[s->grid_lattice];
    const uint32_t other = l->cell != s->grid_cell || memcmp(l->phase, s->grid_phase, sizeof(l->phase)) != 0;
    const float half = 0.5f * (float)MALPHAS_VOXEL_GRID_DIM;
    s->grid_cell = l->cell;
    memcpy(s->grid_phase, l->phase, sizeof(l->phase));
    for (uint32_t a = 0u; a < 3u; ++a) {
        if (!other && fabsf(camera[a] - s->grid_origin[a] - half * l->cell) <= VOXEL_GRID_MARGIN * l->cell) continue;
        s->grid_origin[a] = (floorf(camera[a] / l->cell - l->phase[a]) - half + l->phase[a]) * l->cell;
        s->grid_stale = 1u;
    }
    return s->buf_grid.bda;
}

uint32_t malphas_vk_swarm_grid_stale(const MalphasVkRenderer* r) {
    const struct MalphasVkSwarmExt* const s = r->swarm_ext;
    return s && s->buf_grid.buf && s->voxel_visible_count > 0u && s->grid_stale;
}

void malphas_vk_swarm_record_grid(MalphasVkRenderer* r, void* cmd_buf) {
    struct MalphasVkSwarmExt* const s = r->swarm_ext;
    VkCommandBuffer cb = (VkCommandBuffer)cmd_buf;
    r->cmd_fill_buffer(cb, s->buf_grid.buf, 0ULL, VK_WHOLE_SIZE, 0u);
    VkMemoryBarrier2 mb = {
        VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
        VK_PIPELINE_STAGE_2_TRANSFER_BIT, VK_ACCESS_2_TRANSFER_WRITE_BIT,
        VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT
    };
    VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
    r->cmd_barrier2(cb, &dep);

    VoxelGridPushGPU push;
    memset(&push, 0, sizeof(push));
    push.bda_grid   = s->buf_grid.bda;
    push.bda_xforms = r->buf_inst_xform.bda + (uint64_t)r->swarm_base_slot * sizeof(GpuInstanceXform);
    push.bda_metas  = r->buf_inst_meta.bda + (uint64_t)r->swarm_base_slot * sizeof(GpuInstanceMeta);
    memcpy(push.origin, s->grid_origin, sizeof(push.origin));
    push.cell       = s->grid_cell;
    push.count      = r->swarm_count;
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->voxel_grid_pipe);
    r->cmd_push_constants(cb, r->swarm_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(push), &push);
    r->cmd_dispatch(cb, (r->swarm_count + 63u) / 64u, 1u, 1u);
    s->grid_stale = 0u;
}

uint32_t malphas_vk_swarm_take_boxes(MalphasVkRenderer* r, uint32_t frame_slot, uint32_t first) {
    if (r->voxel_cache_reset) {
        r->voxel_cache_reset = 0u;
        if (r->swarm_ext) r->swarm_ext->box_count = 0u;
        return DIRTY_AABB_CAPACITY + 1u;
    }
    struct MalphasVkSwarmExt* const s = r->swarm_ext;
    if (!s || s->box_count == 0u) return 0u;
    const uint32_t count = s->box_count;
    s->box_count = 0u;
    if (first + count <= DIRTY_AABB_CAPACITY) memcpy(s->buf_boxes[frame_slot].mapped, s->boxes, count * sizeof(s->boxes[0]));
    return count;
}

void malphas_vk_swarm_record_boxes(MalphasVkRenderer* r, void* cmd_buf, uint32_t frame_slot, uint32_t first, uint32_t count) {
    if (count == 0u || first + count > DIRTY_AABB_CAPACITY) return;
    const VkBufferCopy rows = { 0ULL, first * sizeof(DirtyWorldAabb), count * sizeof(DirtyWorldAabb) };
    r->cmd_copy_buf((VkCommandBuffer)cmd_buf, r->swarm_ext->buf_boxes[frame_slot].buf, r->buf_dirty_aabbs.buf, 1u, &rows);
}

uint32_t malphas_vk_swarm_drain_events(
    MalphasVkRenderer* r,
    uint32_t           completed_slot,
    GpuSwarmEvent32*   out_events,
    uint32_t           max_events,
    uint32_t*          out_alive_count
) {
    if (!r || !r->swarm_ext || r->swarm_count == 0u) return 0u;
    const uint32_t fi = completed_slot & 1u;
    const GpuSwarmControl64* ctrl = (const GpuSwarmControl64*)r->swarm_ext->buf_control[fi].mapped;
    const GpuSwarmEvent32*   ring = (const GpuSwarmEvent32*)r->swarm_ext->buf_event_ring[fi].mapped;
    if (!ctrl || !ring) return 0u;

    uint32_t cnt = ctrl->event_write_head;
    if (cnt > MALPHAS_SWARM_EVENT_RING_CAP) cnt = MALPHAS_SWARM_EVENT_RING_CAP;
    r->swarm_ext->last_event_count = cnt;
    r->swarm_ext->last_alive_count = ctrl->alive_count;
    r->swarm_ext->total_events_drained += cnt;
    if (out_alive_count) *out_alive_count = ctrl->alive_count;
    if (out_events && max_events > 0u && cnt > 0u) {
        uint32_t n = cnt < max_events ? cnt : max_events;
        memcpy(out_events, ring, (size_t)n * sizeof(GpuSwarmEvent32));
        return n;
    }
    return cnt;
}

uint32_t malphas_vk_swarm_last_event_count(const MalphasVkRenderer* r) {
    return (r && r->swarm_ext) ? r->swarm_ext->total_events_drained : 0u;
}

int32_t malphas_vk_renderer_set_swarm(void* renderer, uint32_t count, uint32_t mode) {
    return malphas_vk_swarm_configure((MalphasVkRenderer*)renderer, count, mode);
}

int32_t malphas_vk_renderer_write_swarm_voxels(
    void*                         renderer,
    uint32_t                      first_slot,
    const MalphasVoxelInstance32* voxels_ptr,
    uint32_t                      count
) {
    return malphas_vk_swarm_write_voxels((MalphasVkRenderer*)renderer, first_slot, voxels_ptr, count);
}

static int32_t swarm_table_configure(void* ctx, uint32_t count, uint32_t mode) {
    return malphas_vk_swarm_configure((MalphasVkRenderer*)ctx, count, mode);
}

static int32_t swarm_table_write_voxels(void* ctx, uint32_t first_slot, const void* voxels_ptr, uint32_t count) {
    return malphas_vk_swarm_write_voxels(
        (MalphasVkRenderer*)ctx, first_slot, (const MalphasVoxelInstance32*)voxels_ptr, count
    );
}

void* malphas_vk_renderer_swarm_table_ptr(void* renderer) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r) return NULL;
    r->swarm_table.ctx          = r;
    r->swarm_table.configure    = swarm_table_configure;
    r->swarm_table.write_voxels = swarm_table_write_voxels;
    r->swarm_table.max_entities = MALPHAS_SWARM_MAX_ENTITIES;
    return &r->swarm_table;
}

#else

void* malphas_vk_renderer_swarm_table_ptr(void* renderer) {
    (void)renderer;
    return NULL;
}

int32_t malphas_vk_renderer_set_swarm(void* renderer, uint32_t count, uint32_t mode) {
    (void)renderer; (void)count; (void)mode;
    return -1;
}

int32_t malphas_vk_renderer_write_swarm_voxels(
    void*                         renderer,
    uint32_t                      first_slot,
    const MalphasVoxelInstance32* voxels_ptr,
    uint32_t                      count
) {
    (void)renderer; (void)first_slot; (void)voxels_ptr; (void)count;
    return -1;
}

#endif /* !MALPHAS_RG_STANDALONE */
