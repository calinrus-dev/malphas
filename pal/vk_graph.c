#if !defined(_POSIX_C_SOURCE) && !defined(_WIN32)
  #define _POSIX_C_SOURCE 200809L
#endif

#include "vk_internal.h"
#include <string.h>

/* =========================================================================
 * Part 1: Pure C11 Declarative Render Graph Compiler (cross-platform)
 * ========================================================================= */

typedef struct RgUsageState {
    VkFlags64 stage;
    VkFlags64 access;
    uint32_t  layout;
    uint32_t  is_write;
} RgUsageState;

static RgUsageState usage_to_vk(uint32_t usage, uint32_t res_kind) {
    RgUsageState s;
    memset(&s, 0, sizeof(s));
    switch (usage) {
    case MALPHAS_RG_USAGE_TRANSFER_SRC:
        s.stage    = VK_PIPELINE_STAGE_2_TRANSFER_BIT;
        s.access   = VK_ACCESS_2_TRANSFER_READ_BIT;
        s.layout   = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
        s.is_write = 0u;
        break;
    case MALPHAS_RG_USAGE_TRANSFER_DST:
        s.stage    = VK_PIPELINE_STAGE_2_TRANSFER_BIT;
        s.access   = VK_ACCESS_2_TRANSFER_WRITE_BIT;
        s.layout   = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
        s.is_write = 1u;
        break;
    case MALPHAS_RG_USAGE_COMPUTE_READ:
        s.stage    = VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT;
        s.access   = (res_kind == MALPHAS_RG_RES_BUFFER)
                         ? VK_ACCESS_2_SHADER_STORAGE_READ_BIT
                         : VK_ACCESS_2_SHADER_SAMPLED_READ_BIT;
        s.layout   = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        s.is_write = 0u;
        break;
    case MALPHAS_RG_USAGE_COMPUTE_WRITE:
        s.stage    = VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT;
        s.access   = VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT;
        s.layout   = VK_IMAGE_LAYOUT_GENERAL;
        s.is_write = 1u;
        break;
    case MALPHAS_RG_USAGE_COMPUTE_RW:
        s.stage    = VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT;
        s.access   = VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT;
        s.layout   = VK_IMAGE_LAYOUT_GENERAL;
        s.is_write = 1u;
        break;
    case MALPHAS_RG_USAGE_INDIRECT_READ:
        s.stage    = VK_PIPELINE_STAGE_2_DRAW_INDIRECT_BIT;
        s.access   = VK_ACCESS_2_INDIRECT_COMMAND_READ_BIT;
        s.layout   = VK_IMAGE_LAYOUT_UNDEFINED;
        s.is_write = 0u;
        break;
    case MALPHAS_RG_USAGE_VERTEX_READ:
        s.stage    = VK_PIPELINE_STAGE_2_VERTEX_SHADER_BIT | VK_PIPELINE_STAGE_2_INDEX_INPUT_BIT;
        s.access   = VK_ACCESS_2_SHADER_STORAGE_READ_BIT | VK_ACCESS_2_INDEX_READ_BIT;
        s.layout   = VK_IMAGE_LAYOUT_UNDEFINED;
        s.is_write = 0u;
        break;
    case MALPHAS_RG_USAGE_FRAGMENT_SAMPLED:
        s.stage    = VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT;
        s.access   = (res_kind == MALPHAS_RG_RES_BUFFER)
                         ? VK_ACCESS_2_SHADER_STORAGE_READ_BIT
                         : VK_ACCESS_2_SHADER_SAMPLED_READ_BIT;
        s.layout   = VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        s.is_write = 0u;
        break;
    case MALPHAS_RG_USAGE_COLOR_WRITE:
        s.stage    = VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT;
        s.access   = VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT;
        s.layout   = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
        s.is_write = 1u;
        break;
    case MALPHAS_RG_USAGE_DEPTH_WRITE:
        s.stage    = VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT;
        s.access   = VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_RW_BIT;
        s.layout   = VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL;
        s.is_write = 1u;
        break;
    case MALPHAS_RG_USAGE_DEPTH_READ:
        s.stage    = VK_PIPELINE_STAGE_2_EARLY_FRAGMENT_TESTS_BIT | VK_PIPELINE_STAGE_2_LATE_FRAGMENT_TESTS_BIT;
        s.access   = VK_ACCESS_2_DEPTH_STENCIL_ATTACHMENT_READ_BIT;
        s.layout   = VK_IMAGE_LAYOUT_DEPTH_READ_ONLY_OPTIMAL;
        s.is_write = 0u;
        break;
    case MALPHAS_RG_USAGE_PRESENT:
        s.stage    = VK_PIPELINE_STAGE_2_NONE;
        s.access   = VK_ACCESS_2_NONE;
        s.layout   = VK_IMAGE_LAYOUT_PRESENT_SRC_KHR;
        s.is_write = 1u;
        break;
    default:
        break;
    }
    return s;
}

static uint64_t rg_align_up(uint64_t v, uint64_t a) {
    uint64_t eff = a < 256ULL ? 256ULL : a;
    return (v + (eff - 1ULL)) & ~(eff - 1ULL);
}

void malphas_rg_reset(MalphasRgPlan* plan) {
    if (!plan) return;
    memset(plan, 0, sizeof(*plan));
}

uint32_t malphas_rg_add_resource(
    MalphasRgPlan* plan,
    uint32_t       kind,
    uint32_t       imported,
    uint64_t       size_bytes,
    uint64_t       alignment,
    VkImage        vk_image,
    VkFlags        aspect_mask,
    uint32_t       mip_levels,
    uint32_t       initial_layout
) {
    if (!plan || plan->resource_count >= MALPHAS_RG_MAX_RESOURCES) return UINT32_MAX;
    uint32_t id = plan->resource_count++;
    MalphasRgResource* r = &plan->resources[id];
    memset(r, 0, sizeof(*r));
    r->kind           = kind;
    r->imported       = imported;
    r->size_bytes     = size_bytes;
    r->alignment      = alignment < 256ULL ? 256ULL : alignment;
    r->vk_image       = vk_image;
    r->aspect_mask    = aspect_mask;
    r->mip_levels     = mip_levels == 0u ? 1u : mip_levels;
    r->initial_layout = initial_layout;
    r->first_exec     = UINT32_MAX;
    r->last_exec      = 0u;
    return id;
}

uint32_t malphas_rg_add_pass(MalphasRgPlan* plan, const char* name, uint32_t kind, uint32_t side_effect) {
    if (!plan || plan->pass_count >= MALPHAS_RG_MAX_PASSES) return UINT32_MAX;
    uint32_t id = plan->pass_count++;
    MalphasRgPass* p = &plan->passes[id];
    memset(p, 0, sizeof(*p));
    p->name         = name;
    p->kind         = kind;
    p->side_effect  = side_effect;
    p->access_start = plan->access_count;
    p->ts_begin     = id * 2u;
    p->ts_end       = id * 2u + 1u;
    return id;
}

int32_t malphas_rg_pass_use(MalphasRgPlan* plan, uint32_t pass_id, uint32_t resource_id, uint32_t usage) {
    if (!plan || pass_id >= plan->pass_count || resource_id >= plan->resource_count ||
        plan->access_count >= MALPHAS_RG_MAX_ACCESSES) {
        return -1;
    }
    MalphasRgPass* p = &plan->passes[pass_id];
    if (p->access_start + p->access_count != plan->access_count) {
        return -2; /* passes must register accesses sequentially */
    }
    plan->accesses[plan->access_count].resource_id = resource_id;
    plan->accesses[plan->access_count].usage       = usage;
    plan->access_count += 1u;
    p->access_count    += 1u;
    return 0;
}

int32_t malphas_rg_compile(MalphasRgPlan* plan) {
    if (!plan) return -1;
    const uint32_t np = plan->pass_count;
    const uint32_t nr = plan->resource_count;
    if (np == 0u) {
        plan->compiled = 1u;
        return 0;
    }

    /* 1. Build implicit dependency DAG (RAW / WAR / WAW) in pass declaration order */
    uint32_t adj[MALPHAS_RG_MAX_PASSES];
    uint32_t rev[MALPHAS_RG_MAX_PASSES];
    uint32_t indeg[MALPHAS_RG_MAX_PASSES];
    uint32_t last_writer[MALPHAS_RG_MAX_RESOURCES];
    uint32_t last_readers[MALPHAS_RG_MAX_RESOURCES];
    memset(adj, 0, sizeof(adj));
    memset(rev, 0, sizeof(rev));
    memset(indeg, 0, sizeof(indeg));
    memset(last_readers, 0, sizeof(last_readers));
    for (uint32_t r = 0u; r < nr; ++r) last_writer[r] = UINT32_MAX;

    for (uint32_t p = 0u; p < np; ++p) {
        MalphasRgPass* pass = &plan->passes[p];
        for (uint32_t a = 0u; a < pass->access_count; ++a) {
            MalphasRgAccess ac = plan->accesses[pass->access_start + a];
            RgUsageState us    = usage_to_vk(ac.usage, plan->resources[ac.resource_id].kind);
            uint32_t lw        = last_writer[ac.resource_id];
            if (lw != UINT32_MAX && lw != p) {
                if ((adj[lw] & (1u << p)) == 0u) {
                    adj[lw] |= (1u << p);
                    rev[p]  |= (1u << lw);
                    indeg[p] += 1u;
                }
            }
            if (us.is_write) {
                uint32_t rmask = last_readers[ac.resource_id];
                for (uint32_t q = 0u; q < np; ++q) {
                    if ((rmask & (1u << q)) != 0u && q != p && (adj[q] & (1u << p)) == 0u) {
                        adj[q]  |= (1u << p);
                        rev[p]  |= (1u << q);
                        indeg[p] += 1u;
                    }
                }
                last_writer[ac.resource_id]  = p;
                last_readers[ac.resource_id] = 0u;
            } else {
                last_readers[ac.resource_id] |= (1u << p);
            }
        }
    }

    /* 2. Reverse reachability from side-effect & imported/swapchain writer roots (dead-pass culling) */
    uint32_t live_mask = 0u;
    uint32_t queue[MALPHAS_RG_MAX_PASSES];
    uint32_t qh = 0u, qt = 0u;
    for (uint32_t p = 0u; p < np; ++p) {
        uint32_t root = plan->passes[p].side_effect;
        if (!root) {
            for (uint32_t a = 0u; a < plan->passes[p].access_count; ++a) {
                MalphasRgAccess ac = plan->accesses[plan->passes[p].access_start + a];
                RgUsageState us    = usage_to_vk(ac.usage, plan->resources[ac.resource_id].kind);
                if (us.is_write && plan->resources[ac.resource_id].imported) {
                    root = 1u;
                    break;
                }
            }
        }
        if (root) {
            live_mask |= (1u << p);
            queue[qt++] = p;
        }
    }
    while (qh < qt) {
        uint32_t cur = queue[qh++];
        uint32_t deps = rev[cur];
        for (uint32_t d = 0u; d < np; ++d) {
            if ((deps & (1u << d)) != 0u && (live_mask & (1u << d)) == 0u) {
                live_mask |= (1u << d);
                queue[qt++] = d;
            }
        }
    }

    /* 3. Kahn topological sort preserving declaration order among ready passes */
    uint32_t rem_deg[MALPHAS_RG_MAX_PASSES];
    memcpy(rem_deg, indeg, sizeof(rem_deg));
    uint32_t placed = 0u;
    uint32_t done_mask = 0u;
    plan->live_pass_count = 0u;
    while (placed < np) {
        uint32_t pick = UINT32_MAX;
        for (uint32_t p = 0u; p < np; ++p) {
            if ((done_mask & (1u << p)) == 0u && rem_deg[p] == 0u) {
                pick = p;
                break;
            }
        }
        if (pick == UINT32_MAX) return -3; /* cycle detected */
        done_mask |= (1u << pick);
        placed += 1u;
        if ((live_mask & (1u << pick)) != 0u) {
            uint32_t eo = plan->live_pass_count++;
            plan->exec_order[eo] = pick;
            plan->passes[pick].exec_order = eo;
            plan->passes[pick].is_live    = 1u;
        } else {
            plan->passes[pick].is_live = 0u;
        }
        for (uint32_t nxt = 0u; nxt < np; ++nxt) {
            if ((adj[pick] & (1u << nxt)) != 0u) rem_deg[nxt] -= 1u;
        }
    }

    /* 4. Minimal synchronization2 barrier synthesis & transient lifetime tracking */
    typedef struct ResTrack {
        VkFlags64 stage;
        VkFlags64 access;
        VkFlags64 write_stage;
        VkFlags64 write_access;
        uint32_t  layout;
        uint32_t  was_write;
        uint32_t  had_write;
        uint32_t  used;
    } ResTrack;

    ResTrack track[MALPHAS_RG_MAX_RESOURCES];
    memset(track, 0, sizeof(track));
    for (uint32_t r = 0u; r < nr; ++r) {
        track[r].layout            = plan->resources[r].initial_layout;
        plan->resources[r].is_live = 0u;
        plan->resources[r].first_exec = UINT32_MAX;
        plan->resources[r].last_exec  = 0u;
        plan->resources[r].alias_offset = 0ULL;
    }

    plan->barrier_count = 0u;
    for (uint32_t eo = 0u; eo < plan->live_pass_count; ++eo) {
        uint32_t p = plan->exec_order[eo];
        MalphasRgPass* pass = &plan->passes[p];
        pass->barrier_start = plan->barrier_count;
        pass->barrier_count = 0u;

        for (uint32_t a = 0u; a < pass->access_count; ++a) {
            MalphasRgAccess ac    = plan->accesses[pass->access_start + a];
            uint32_t rid          = ac.resource_id;
            MalphasRgResource* rs = &plan->resources[rid];
            RgUsageState dst      = usage_to_vk(ac.usage, rs->kind);
            uint32_t is_img       = (rs->kind != MALPHAS_RG_RES_BUFFER) ? 1u : 0u;

            rs->is_live = 1u;
            if (eo < rs->first_exec) rs->first_exec = eo;
            if (eo > rs->last_exec)  rs->last_exec  = eo;

            uint32_t layout_changed = is_img && (track[rid].layout != dst.layout);
            uint32_t hazard = track[rid].used && (track[rid].was_write || dst.is_write);
            uint32_t new_read_stage = track[rid].used && !track[rid].was_write && !dst.is_write &&
                                      !layout_changed && track[rid].had_write &&
                                      ((track[rid].stage & dst.stage) != dst.stage);
            if (layout_changed || hazard || new_read_stage) {
                if (plan->barrier_count >= MALPHAS_RG_MAX_BARRIERS) return -4;
                MalphasRgBarrier* b = &plan->barriers[plan->barrier_count++];
                b->resource_id = rid;
                b->is_image    = is_img;
                if (new_read_stage) {
                    b->src_stage  = track[rid].write_stage;
                    b->src_access = track[rid].write_access;
                } else {
                    b->src_stage  = track[rid].used ? track[rid].stage
                                                    : (rs->kind == MALPHAS_RG_RES_SWAPCHAIN
                                                           ? VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT
                                                           : VK_PIPELINE_STAGE_2_NONE);
                    b->src_access = (track[rid].used && track[rid].was_write) ? track[rid].access : VK_ACCESS_2_NONE;
                }
                b->dst_stage   = dst.stage;
                b->dst_access  = dst.access;
                b->old_layout  = track[rid].layout;
                b->new_layout  = dst.layout;
                pass->barrier_count += 1u;
            }

            if (track[rid].used && !track[rid].was_write && !dst.is_write && !layout_changed) {
                track[rid].stage  |= dst.stage;
                track[rid].access |= dst.access;
            } else {
                track[rid].stage     = dst.stage;
                track[rid].access    = dst.access;
                track[rid].layout    = is_img ? dst.layout : VK_IMAGE_LAYOUT_UNDEFINED;
                track[rid].was_write = dst.is_write;
                track[rid].used      = 1u;
                if (dst.is_write) {
                    track[rid].write_stage  = dst.stage;
                    track[rid].write_access = dst.access;
                    track[rid].had_write    = 1u;
                }
            }
        }
    }

    /* 5. Transient memory interval-packing aliasing (greedy largest-first) */
    uint32_t trans_ids[MALPHAS_RG_MAX_RESOURCES];
    uint32_t trans_cnt = 0u;
    plan->transient_peak_bytes      = 0ULL;
    plan->transient_unaliased_bytes = 0ULL;
    for (uint32_t r = 0u; r < nr; ++r) {
        if (!plan->resources[r].imported && plan->resources[r].is_live && plan->resources[r].size_bytes > 0ULL) {
            trans_ids[trans_cnt++] = r;
            plan->transient_unaliased_bytes += rg_align_up(plan->resources[r].size_bytes, plan->resources[r].alignment);
        }
    }
    for (uint32_t i = 0u; i < trans_cnt; ++i) {
        for (uint32_t j = i + 1u; j < trans_cnt; ++j) {
            if (plan->resources[trans_ids[j]].size_bytes > plan->resources[trans_ids[i]].size_bytes) {
                uint32_t tmp = trans_ids[i]; trans_ids[i] = trans_ids[j]; trans_ids[j] = tmp;
            }
        }
    }
    uint32_t placed_tr[MALPHAS_RG_MAX_RESOURCES];
    uint32_t placed_tr_cnt = 0u;
    for (uint32_t i = 0u; i < trans_cnt; ++i) {
        MalphasRgResource* cur = &plan->resources[trans_ids[i]];
        uint64_t sz  = rg_align_up(cur->size_bytes, cur->alignment);
        uint64_t off = 0ULL;
        for (uint32_t tries = 0u; tries < placed_tr_cnt + 1u; ++tries) {
            uint32_t bumped = 0u;
            for (uint32_t k = 0u; k < placed_tr_cnt; ++k) {
                const MalphasRgResource* o = &plan->resources[placed_tr[k]];
                uint32_t time_overlap = !(cur->last_exec < o->first_exec || o->last_exec < cur->first_exec);
                if (!time_overlap) continue;
                uint64_t o_end = o->alias_offset + rg_align_up(o->size_bytes, o->alignment);
                if (off < o_end && o->alias_offset < off + sz) {
                    off    = rg_align_up(o_end, cur->alignment);
                    bumped = 1u;
                }
            }
            if (!bumped) break;
        }
        cur->alias_offset = off;
        if (off + sz > plan->transient_peak_bytes) plan->transient_peak_bytes = off + sz;
        placed_tr[placed_tr_cnt++] = trans_ids[i];
    }

    plan->compiled = 1u;
    return 0;
}

/* =========================================================================
 * Part 2: Vulkan Bindless Table, Render Graph Execution, Timestamps & Hi-Z
 * ========================================================================= */
#if !defined(MALPHAS_RG_STANDALONE)

static uint32_t prev_pow2_u32(uint32_t v) {
    if (v <= 1u) return 1u;
    uint32_t p = 1u;
    while ((p << 1u) <= v) p <<= 1u;
    return p;
}

void malphas_vk_hiz_destroy(MalphasVkRenderer* r) {
    if (!r || !r->device) return;
    if (r->hiz_tex_slot != MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_bindless_free_texture(r, r->hiz_tex_slot);
        r->hiz_tex_slot = MALPHAS_BINDLESS_INVALID_SLOT;
    }
    for (uint32_t m = 0u; m < MALPHAS_HIZ_MAX_MIPS; ++m) {
        if (r->hiz_mip_slots[m] != MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_bindless_free_storage_image(r, r->hiz_mip_slots[m]);
            r->hiz_mip_slots[m] = MALPHAS_BINDLESS_INVALID_SLOT;
        }
        if (r->hiz_mip_views[m]) {
            r->destroy_image_view(r->device, r->hiz_mip_views[m], NULL);
            r->hiz_mip_views[m] = 0;
        }
    }
    if (r->hiz_view_full) { r->destroy_image_view(r->device, r->hiz_view_full, NULL); r->hiz_view_full = 0; }
    if (r->hiz_image)     { r->destroy_image(r->device, r->hiz_image, NULL); r->hiz_image = 0; }
    malphas_vram_free(&r->vram, &r->hiz_alloc);
    r->hiz_w     = 0u;
    r->hiz_h     = 0u;
    r->hiz_mips  = 0u;
    r->hiz_valid = 0u;
}

int32_t malphas_vk_hiz_create(MalphasVkRenderer* r, uint32_t width, uint32_t height) {
    if (!r || width == 0u || height == 0u) return -1;
    malphas_vk_hiz_destroy(r);

    uint32_t hw = prev_pow2_u32(width > 1u ? width : 1u);
    uint32_t hh = prev_pow2_u32(height > 1u ? height : 1u);
    if (hw > 2048u) hw = 2048u;
    if (hh > 2048u) hh = 2048u;

    uint32_t mips = 1u;
    uint32_t max_d = hw > hh ? hw : hh;
    while ((max_d >> mips) > 0u && mips < MALPHAS_HIZ_MAX_MIPS) ++mips;

    if (malphas_vk_create_image_2d_mips(
            r, hw, hh, mips, VK_FORMAT_R32_SFLOAT,
            VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT,
            VK_IMAGE_ASPECT_COLOR_BIT,
            &r->hiz_image, &r->hiz_alloc, &r->hiz_view_full) != 0) {
        return -2;
    }

    for (uint32_t m = 0u; m < mips; ++m) {
        VkImageViewCreateInfo vci;
        memset(&vci, 0, sizeof(vci));
        vci.sType                         = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO;
        vci.image                         = r->hiz_image;
        vci.viewType                      = VK_IMAGE_VIEW_TYPE_2D;
        vci.format                        = VK_FORMAT_R32_SFLOAT;
        vci.subresourceRange.aspectMask   = VK_IMAGE_ASPECT_COLOR_BIT;
        vci.subresourceRange.baseMipLevel = m;
        vci.subresourceRange.levelCount   = 1u;
        vci.subresourceRange.layerCount   = 1u;
        if (r->create_image_view(r->device, &vci, NULL, &r->hiz_mip_views[m]) != VK_SUCCESS) {
            malphas_vk_hiz_destroy(r);
            return -3;
        }
        r->hiz_mip_slots[m] = malphas_vk_bindless_register_storage_image(r, r->hiz_mip_views[m]);
        if (r->hiz_mip_slots[m] == MALPHAS_BINDLESS_INVALID_SLOT) {
            malphas_vk_hiz_destroy(r);
            return -4;
        }
    }

    r->hiz_tex_slot = malphas_vk_bindless_register_texture(r, r->hiz_view_full, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL);
    if (r->hiz_tex_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        malphas_vk_hiz_destroy(r);
        return -5;
    }
    r->hiz_w     = hw;
    r->hiz_h     = hh;
    r->hiz_mips  = mips;
    r->hiz_valid = 0u;
    return 0;
}

void malphas_vk_hiz_record_build(MalphasVkRenderer* r, VkCommandBuffer cb) {
    if (!r || !r->hiz_image || !r->hiz_build_pipe || r->hiz_mips == 0u ||
        r->depth_bindless_slot == MALPHAS_BINDLESS_INVALID_SLOT) {
        return;
    }
    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->hiz_build_pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->hiz_build_layout, 0u, 1u, &r->desc_set, 0u, NULL);

    uint32_t cur_w = r->hiz_w;
    uint32_t cur_h = r->hiz_h;
    for (uint32_t m = 0u; m < r->hiz_mips; ++m) {
        HizBuildPushGPU pc;
        memset(&pc, 0, sizeof(pc));
        if (m == 0u) {
            pc.src_slot     = r->depth_bindless_slot;
            pc.dst_slot     = r->hiz_mip_slots[0];
            pc.src_w        = r->width;
            pc.src_h        = r->height;
            pc.dst_w        = cur_w;
            pc.dst_h        = cur_h;
            pc.is_depth_src = 1u;
        } else {
            uint32_t prev_w = cur_w;
            uint32_t prev_h = cur_h;
            cur_w = prev_w > 1u ? (prev_w >> 1u) : 1u;
            cur_h = prev_h > 1u ? (prev_h >> 1u) : 1u;
            pc.src_slot     = r->hiz_mip_slots[m - 1u];
            pc.dst_slot     = r->hiz_mip_slots[m];
            pc.src_w        = prev_w;
            pc.src_h        = prev_h;
            pc.dst_w        = cur_w;
            pc.dst_h        = cur_h;
            pc.is_depth_src = 0u;
        }
        r->cmd_push_constants(cb, r->hiz_build_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(pc), &pc);
        r->cmd_dispatch(cb, (cur_w + 7u) / 8u, (cur_h + 7u) / 8u, 1u);

        if (m + 1u < r->hiz_mips) {
            VkMemoryBarrier2 mb = {
                VK_STRUCTURE_TYPE_MEMORY_BARRIER_2, NULL,
                VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_WRITE_BIT,
                VK_PIPELINE_STAGE_2_COMPUTE_SHADER_BIT, VK_ACCESS_2_SHADER_STORAGE_READ_BIT
            };
            VkDependencyInfo dep = { VK_STRUCTURE_TYPE_DEPENDENCY_INFO, NULL, 0u, 1u, &mb, 0u, NULL, 0u, NULL };
            r->cmd_barrier2(cb, &dep);
        }
    }
}

void malphas_vk_hiz_record_cull(
    MalphasVkRenderer* r,
    VkCommandBuffer    cb,
    uint32_t           fi,
    uint32_t           draw_instances,
    uint32_t           phase,
    uint32_t           vp_x,
    uint32_t           vp_y,
    uint32_t           vp_w,
    uint32_t           vp_h
) {
    if (!r || draw_instances == 0u) return;
    VkPipeline pipe = (phase == 0u) ? r->cull_hiz_p1_pipe : r->cull_hiz_p2_pipe;
    if (!pipe) return;

    CullHizPushGPU pc;
    memset(&pc, 0, sizeof(pc));
    pc.bda_camera        = r->buf_camera[fi].bda;
    pc.bda_instances     = r->buf_inst_xform.bda;
    pc.bda_inst_meta     = r->buf_inst_meta.bda;
    pc.bda_mesh_assets   = r->buf_mesh_assets.bda;
    pc.bda_indirect_cmds = (phase == 0u) ? r->buf_indirect_p1.bda : r->buf_indirect_p2.bda;
    pc.bda_draw_counts   = r->buf_draw_counts[fi].bda;
    pc.bda_vis_flags     = r->buf_vis_flags.bda;
    pc.instance_count    = draw_instances;
    pc.max_draws         = r->instance_capacity > 0u ? r->instance_capacity : MAX_SCENE_INSTANCES;
    pc.hiz_tex_slot      = r->hiz_tex_slot;
    pc.hiz_width         = r->hiz_w;
    pc.hiz_height        = r->hiz_h;
    pc.hiz_mip_count     = r->hiz_mips;
    pc.hiz_valid         = (phase == 0u) ? r->hiz_valid : 1u;
    pc.phase             = phase;
    pc.vp_x              = vp_x;
    pc.vp_y              = vp_y;
    pc.vp_w              = vp_w;
    pc.vp_h              = vp_h;
    pc.fb_width          = r->width;
    pc.fb_height         = r->height;

    r->cmd_bind_pipe(cb, VK_PIPELINE_BIND_POINT_COMPUTE, pipe);
    r->cmd_bind_desc(cb, VK_PIPELINE_BIND_POINT_COMPUTE, r->cull_hiz_layout, 0u, 1u, &r->desc_set, 0u, NULL);
    r->cmd_push_constants(cb, r->cull_hiz_layout, VK_SHADER_STAGE_COMPUTE_BIT, 0u, (uint32_t)sizeof(pc), &pc);
    r->cmd_dispatch(cb, (draw_instances + 63u) / 64u, 1u, 1u);
}

static void rg_flush_barriers(
    MalphasVkRenderer*     r,
    VkCommandBuffer        cb,
    VkMemoryBarrier2*      mbs,
    uint32_t*              mc,
    VkImageMemoryBarrier2* ibs,
    uint32_t*              ic
) {
    if (*mc == 0u && *ic == 0u) return;
    VkDependencyInfo dep;
    memset(&dep, 0, sizeof(dep));
    dep.sType                   = VK_STRUCTURE_TYPE_DEPENDENCY_INFO;
    dep.memoryBarrierCount      = *mc;
    dep.pMemoryBarriers         = *mc > 0u ? mbs : NULL;
    dep.imageMemoryBarrierCount = *ic;
    dep.pImageMemoryBarriers    = *ic > 0u ? ibs : NULL;
    r->cmd_barrier2(cb, &dep);
    *mc = 0u;
    *ic = 0u;
}

void malphas_vk_rg_emit_pass_barriers(
    MalphasVkRenderer*   r,
    VkCommandBuffer      cb,
    const MalphasRgPlan* plan,
    uint32_t             pass_id
) {
    if (!r || !plan || pass_id >= plan->pass_count) return;
    const MalphasRgPass* pass = &plan->passes[pass_id];
    if (pass->barrier_count == 0u) return;

    VkMemoryBarrier2      mbs[16];
    VkImageMemoryBarrier2 ibs[16];
    uint32_t              mc = 0u, ic = 0u;

    for (uint32_t i = 0u; i < pass->barrier_count; ++i) {
        const MalphasRgBarrier* b  = &plan->barriers[pass->barrier_start + i];
        const MalphasRgResource* rs = &plan->resources[b->resource_id];
        if (b->is_image && rs->vk_image) {
            if (ic == 16u) rg_flush_barriers(r, cb, mbs, &mc, ibs, &ic);
            VkImageMemoryBarrier2* im = &ibs[ic++];
            malphas_vk_fill_image_barrier2(
                im, rs->vk_image, rs->aspect_mask,
                b->src_stage, b->src_access,
                b->dst_stage, b->dst_access,
                b->old_layout, b->new_layout
            );
            im->subresourceRange.levelCount = rs->mip_levels;
        } else if (!b->is_image) {
            if (mc == 16u) rg_flush_barriers(r, cb, mbs, &mc, ibs, &ic);
            VkMemoryBarrier2* mb = &mbs[mc++];
            memset(mb, 0, sizeof(*mb));
            mb->sType         = VK_STRUCTURE_TYPE_MEMORY_BARRIER_2;
            mb->srcStageMask  = b->src_stage;
            mb->srcAccessMask = b->src_access;
            mb->dstStageMask  = b->dst_stage;
            mb->dstAccessMask = b->dst_access;
        }
    }

    rg_flush_barriers(r, cb, mbs, &mc, ibs, &ic);
}

void malphas_vk_rg_record_submitted_plan(MalphasVkRenderer* r, uint32_t fi, uint32_t pass_count) {
    if (!r || fi >= FRAMES_IN_FLIGHT) return;
    uint32_t np = pass_count;
    if (np > MALPHAS_RG_MAX_PASSES) np = MALPHAS_RG_MAX_PASSES;
    if (np > r->rg_plan.pass_count) np = r->rg_plan.pass_count;
    r->rg_pass_count_submitted[fi] = np;
    for (uint32_t p = 0u; p < np; ++p) {
        r->rg_pass_names_submitted[fi][p] = r->rg_plan.passes[p].name;
    }
    for (uint32_t p = np; p < MALPHAS_RG_MAX_PASSES; ++p) {
        r->rg_pass_names_submitted[fi][p] = NULL;
    }
}

void malphas_vk_rg_begin_timestamps(MalphasVkRenderer* r, VkCommandBuffer cb, uint32_t fi) {
    if (!r || !r->timestamps_supported || !r->timestamp_pool[fi] || !r->cmd_reset_query_pool) return;
    r->cmd_reset_query_pool(cb, r->timestamp_pool[fi], 0u, MALPHAS_RG_TIMESTAMP_MAX);
}

void malphas_vk_rg_write_timestamp(
    MalphasVkRenderer* r,
    VkCommandBuffer    cb,
    uint32_t           fi,
    uint32_t           query_idx,
    uint32_t           is_end
) {
    if (!r || !r->timestamps_supported || !r->timestamp_pool[fi] ||
        !r->cmd_write_timestamp || query_idx >= MALPHAS_RG_TIMESTAMP_MAX) {
        return;
    }
    VkFlags stage = is_end ? VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT : VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT;
    r->cmd_write_timestamp(cb, stage, r->timestamp_pool[fi], query_idx);
}

static void vk_sync_gpu_telemetry_snapshot(MalphasVkRenderer* r, int32_t ts_state, uint32_t fi) {
    if (!r) return;
    MalphasGpuTelemetry* t = &r->gpu_telemetry;
    MalphasVramStats vst;
    malphas_vram_get_stats(&r->vram, &vst);
    t->vram_used_bytes     = vst.used_bytes;
    t->vram_reserved_bytes = vst.reserved_bytes;
    t->vram_active_blocks  = vst.active_blocks;
    t->vram_active_allocs  = vst.active_allocations;
    t->vram_frag_ratio     = vst.fragmentation_ratio;
    t->rt_enabled          = r->rt_enabled;
    t->rt_blas_count       = r->rt_blas_count;
    t->mesh_count          = r->mesh_count;
    t->material_count      = r->material_count;
    t->pbr_tex_count       = r->pbr_tex_count;
    t->swarm_count         = r->swarm_count;
    t->draw_p1_count       = r->rg_timings.draw_p1_count;
    t->draw_p2_count       = r->rg_timings.draw_p2_count;
    t->frustum_culled      = r->rg_timings.frustum_culled;
    t->hiz_occluded        = r->rg_timings.hiz_occluded;
    if (ts_state == 0) return;

    t->total_gpu_us     = 0.0f;
    t->rg_pass_count    = 0u;
    t->scene_scatter_us = 0.0f;
    t->swarm_step_us    = 0.0f;
    t->tlas_build_us    = 0.0f;
    t->hiz_cull_us      = 0.0f;
    t->vis_raster_us    = 0.0f;
    t->hiz_build_us     = 0.0f;
    t->sirius_us        = 0.0f;
    t->resolve_ui_us    = 0.0f;
    if (ts_state < 0) {
        t->telemetry_valid = 0u;
        return;
    }

    t->total_gpu_us  = r->rg_timings.total_gpu_us;
    t->rg_pass_count = r->rg_timings.pass_count;
    uint32_t np = r->rg_timings.pass_count;
    if (np > MALPHAS_RG_MAX_PASSES) np = MALPHAS_RG_MAX_PASSES;
    const uint32_t has_slot_names = (fi < FRAMES_IN_FLIGHT && r->rg_pass_count_submitted[fi] > 0u) ? 1u : 0u;
    for (uint32_t p = 0u; p < np; ++p) {
        const char* nm = has_slot_names
            ? r->rg_pass_names_submitted[fi][p]
            : (p < r->rg_plan.pass_count ? r->rg_plan.passes[p].name : NULL);
        const float us = r->rg_timings.pass_us[p];
        if (!nm) continue;
        if (strcmp(nm, "SceneScatter") == 0) t->scene_scatter_us += us;
        else if (strcmp(nm, "GpuSwarmStep") == 0) t->swarm_step_us += us;
        else if (strcmp(nm, "TlasBuild") == 0) t->tlas_build_us += us;
        else if (strcmp(nm, "HiZCullP1") == 0 || strcmp(nm, "HiZCullP2") == 0) t->hiz_cull_us += us;
        else if (strcmp(nm, "VisRasterP1") == 0 || strcmp(nm, "VisRasterP2") == 0) t->vis_raster_us += us;
        else if (strcmp(nm, "HiZBuildP1") == 0 || strcmp(nm, "HiZBuildP2") == 0) t->hiz_build_us += us;
        else if (strcmp(nm, "SiriusInvalidate") == 0 || strcmp(nm, "SiriusUpdate") == 0 ||
                 strcmp(nm, "ShadowAndRTAO") == 0 || strcmp(nm, "SpecularRT") == 0) t->sirius_us += us;
        else if (strcmp(nm, "MotionVecs") == 0 || strcmp(nm, "HalfGBuf") == 0 ||
                 strcmp(nm, "ResolveOpaque") == 0 || strcmp(nm, "TonemapAndUI") == 0 ||
                 strcmp(nm, "ResolveAndUI") == 0) t->resolve_ui_us += us;
    }
    t->telemetry_valid = 1u;
}

void malphas_vk_rg_read_timestamps(MalphasVkRenderer* r, uint32_t fi, uint32_t pass_count) {
    if (!r) return;
    if (fi >= FRAMES_IN_FLIGHT || !r->timestamps_supported || !r->timestamp_pool[fi] ||
        !r->get_query_pool_results || pass_count == 0u) {
        r->rg_timings.pass_count   = 0u;
        r->rg_timings.total_gpu_us = 0.0f;
        r->rg_timings.span_gpu_us  = 0.0f;
        vk_sync_gpu_telemetry_snapshot(r, -1, fi);
        return;
    }
    uint32_t np = pass_count > MALPHAS_RG_MAX_PASSES ? MALPHAS_RG_MAX_PASSES : pass_count;
    uint64_t ticks[MALPHAS_RG_TIMESTAMP_MAX];
    memset(ticks, 0, sizeof(ticks));
    if (r->get_query_pool_results(
            r->device, r->timestamp_pool[fi], 0u, np * 2u,
            (size_t)(np * 2u) * sizeof(uint64_t), ticks, sizeof(uint64_t),
            VK_QUERY_RESULT_64_BIT) != VK_SUCCESS) {
        r->rg_timings.pass_count   = 0u;
        r->rg_timings.total_gpu_us = 0.0f;
        r->rg_timings.span_gpu_us  = 0.0f;
        vk_sync_gpu_telemetry_snapshot(r, -1, fi);
        return;
    }
    float    total    = 0.0f;
    uint64_t min_t0   = UINT64_MAX;
    uint64_t max_t1   = 0ULL;
    uint32_t any_span = 0u;
    for (uint32_t p = 0u; p < np; ++p) {
        uint64_t t0 = ticks[p * 2u];
        uint64_t t1 = ticks[p * 2u + 1u];
        float us = (t1 >= t0) ? ((float)(double)(t1 - t0) * r->timestamp_period_ns * 0.001f) : 0.0f;
        r->rg_timings.pass_us[p] = us;
        total += us;
        if (t1 >= t0) {
            if (t0 < min_t0) min_t0 = t0;
            if (t1 > max_t1) max_t1 = t1;
            any_span = 1u;
        }
    }
    r->rg_timings.pass_count   = np;
    r->rg_timings.total_gpu_us = total;
    r->rg_timings.span_gpu_us  = (any_span && max_t1 >= min_t0)
        ? ((float)(double)(max_t1 - min_t0) * r->timestamp_period_ns * 0.001f)
        : 0.0f;
    vk_sync_gpu_telemetry_snapshot(r, 1, fi);
}

const MalphasGpuTelemetry* malphas_vk_renderer_telemetry_ptr(void* renderer) {
    MalphasVkRenderer* r = (MalphasVkRenderer*)renderer;
    if (!r) return NULL;
    vk_sync_gpu_telemetry_snapshot(r, 0, 0u);
    return &r->gpu_telemetry;
}

#endif /* !MALPHAS_RG_STANDALONE */
