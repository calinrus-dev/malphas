#ifndef MALPHAS_VK_MESH_VOLUME_H
#define MALPHAS_VK_MESH_VOLUME_H

#include "vk_mesh.h"
#include <math.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

/* Distance to the surface of a mesh, for tracing without ray queries. The box around a building is solid, while its
 * volume leaves the rooms empty. A cell holds 1/32 of its size per step, and 255 stands for 8 cells or more.
 *
 * An instance can stretch the mesh, and then the closest point is another one. A volume with cuts holds three more bytes
 * per cell: how far the surface is along each axis, in 1/8 of a cell and up to 32 cells, because the thin side of a
 * stretched wall has cells of a few millimetres. A plane keeps its distance under any stretch as
 * 1 / sqrt(sum of 1 / (cut * scale)^2). */
typedef struct MeshVolumeHeader32 {
    float    origin[3]; /* center of the first cell, in mesh space */
    float    cell;
    uint32_t dim[3];    /* dim[0] is a multiple of 4, so that every row starts on a word */
    uint32_t cuts;      /* 1 if a cell is a word with the three cuts, 0 if it is a byte */
} MeshVolumeHeader32;
MALPHAS_STATIC_ASSERT(sizeof(MeshVolumeHeader32) == 32, "MeshVolumeHeader32 layout");

#define MESH_VOLUME_MARGIN    2u /* empty cells around the bounds: a ray outside them never reads a surface */
#define MESH_VOLUME_MAX_CELLS (96u * 96u * 96u)

/* For values that are never NaN. Unlike fminf() and fmaxf(), they compile to one instruction. */
static float mesh_volume_min(float a, float b) { return a < b ? a : b; }
static float mesh_volume_max(float a, float b) { return a > b ? a : b; }

/* Bounds of the vertices that the triangles use. Returns 0 if one of them is not finite. */
static int mesh_volume_bounds(const float* pos, const uint32_t* idx, uint32_t icount, float lo[3], float hi[3]) {
    for (unsigned k = 0u; k < 3u; ++k) { lo[k] = INFINITY; hi[k] = -INFINITY; }
    for (uint32_t i = 0u; i < icount; ++i) {
        const float* p = pos + (size_t)idx[i] * 3u;
        for (unsigned k = 0u; k < 3u; ++k) {
            if (!isfinite(p[k])) return 0;
            lo[k] = mesh_volume_min(p[k], lo[k]);
            hi[k] = mesh_volume_max(p[k], hi[k]);
        }
    }
    return icount >= 3u;
}

/* True if the triangles cover whole faces of the bounds and face outward, so that the box and the faces it lacks say it
 * all. */
static int mesh_volume_is_box(const float* pos, const uint32_t* idx, uint32_t icount, const float lo[3], const float hi[3],
                              uint32_t* open_faces) {
    const float size[3] = { hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2] };
    const float eps = 1e-3f * fmaxf(size[0], fmaxf(size[1], size[2]));
    float covered[6] = { 0 };
    for (uint32_t t = 0u; t + 2u < icount; t += 3u) {
        const float* a = pos + (size_t)idx[t] * 3u;
        const float* b = pos + (size_t)idx[t + 1u] * 3u;
        const float* c = pos + (size_t)idx[t + 2u] * 3u;
        unsigned face = 0u;
        float area = 0.0f;
        for (; face < 6u; ++face) {
            const unsigned k = face / 2u, u = (k + 1u) % 3u, v = (k + 2u) % 3u;
            const float at = (face & 1u) ? hi[k] : lo[k];
            if (fabsf(a[k] - at) > eps || fabsf(b[k] - at) > eps || fabsf(c[k] - at) > eps) continue;
            area = 0.5f * ((b[u] - a[u]) * (c[v] - a[v]) - (b[v] - a[v]) * (c[u] - a[u]));
            if (!(face & 1u)) area = -area;
            if (area >= 0.0f) break;
        }
        if (face == 6u) return 0;
        covered[face] += area;
    }
    uint32_t open = 0u;
    for (unsigned face = 0u; face < 6u; ++face) {
        const float whole = size[(face / 2u + 1u) % 3u] * size[(face / 2u + 2u) % 3u];
        if (covered[face] == 0.0f) open |= 1u << face;
        else if (covered[face] < 0.98f * whole) return 0;
    }
    *open_faces = open;
    return 1;
}

/* Lays out a volume with cells of `cell` or, if they are too many, larger ones. Returns its bytes with the header. */
static uint64_t mesh_volume_layout(const float lo[3], const float hi[3], float cell, uint32_t cuts, MeshVolumeHeader32* out) {
    float n[3];
    for (;; cell *= 1.1f) {
        for (unsigned k = 0u; k < 3u; ++k) n[k] = ceilf((hi[k] - lo[k]) / cell) + 1.0f + 2.0f * (float)MESH_VOLUME_MARGIN;
        n[0] = 4.0f * ceilf(0.25f * n[0]);
        if (n[0] * n[1] * n[2] <= (float)MESH_VOLUME_MAX_CELLS) break;
    }
    for (unsigned k = 0u; k < 3u; ++k) {
        out->origin[k] = lo[k] - (float)MESH_VOLUME_MARGIN * cell;
        out->dim[k]    = (uint32_t)n[k];
    }
    out->cell = cell;
    out->cuts = cuts;
    return sizeof(*out) + (uint64_t)out->dim[0] * out->dim[1] * out->dim[2] * (cuts ? 4u : 1u);
}

/* Distances from the cells p, p + x, p + 2x and p + 3x to the triangle a, a + ab, a + ac (Ericson, Real-Time Collision
 * Detection, 5.1.5). Selects instead of branches let compilers use vectors. */
static void mesh_volume_triangle_row(const float p[3], const float a[3], const float ab[3], const float ac[3], float out[4]) {
    const float apy = p[1] - a[1], apz = p[2] - a[2], bpy = apy - ab[1], bpz = apz - ab[2], cpy = apy - ac[1], cpz = apz - ac[2];
    const float ab_ap[2] = { ab[1] * apy, ab[2] * apz }, ac_ap[2] = { ac[1] * apy, ac[2] * apz };
    const float ab_bp[2] = { ab[1] * bpy, ab[2] * bpz }, ac_bp[2] = { ac[1] * bpy, ac[2] * bpz };
    const float ab_cp[2] = { ab[1] * cpy, ab[2] * cpz }, ac_cp[2] = { ac[1] * cpy, ac[2] * cpz };
    const float abx = ab[0], aby = ab[1], abz = ab[2], acx = ac[0], acy = ac[1], acz = ac[2];
    for (int i = 0; i < 4; ++i) {
        const float apx = p[0] + (float)i - a[0], bpx = apx - abx, cpx = apx - acx;
        const float d1 = abx * apx + ab_ap[0] + ab_ap[1], d2 = acx * apx + ac_ap[0] + ac_ap[1];
        const float d3 = abx * bpx + ab_bp[0] + ab_bp[1], d4 = acx * bpx + ac_bp[0] + ac_bp[1];
        const float d5 = abx * cpx + ab_cp[0] + ab_cp[1], d6 = acx * cpx + ac_cp[0] + ac_cp[1];
        const float va = d3 * d6 - d5 * d4, vb = d5 * d2 - d1 * d6, vc = d1 * d4 - d3 * d2, d43 = d4 - d3, d56 = d5 - d6;
        /* The closest feature is the first of these that holds, or else the face. */
        const int at_a = (d1 <= 0.0f) & (d2 <= 0.0f), at_b = (d3 >= 0.0f) & (d4 <= d3), at_c = (d6 >= 0.0f) & (d5 <= d6);
        const int on_ab = (vc <= 0.0f) & (d1 >= 0.0f) & (d3 <= 0.0f), on_ac = (vb <= 0.0f) & (d2 >= 0.0f) & (d6 <= 0.0f);
        const int on_bc = (va <= 0.0f) & (d43 >= 0.0f) & (d56 >= 0.0f);
        const float num = on_ab ? d1 : on_ac ? d2 : on_bc ? d43 : 1.0f;
        const float den = on_ab ? d1 - d3 : on_ac ? d2 - d6 : on_bc ? d43 + d56 : va + vb + vc;
        const float s = num / den;
        const float v = at_a ? 0.0f : at_b ? 1.0f : at_c ? 0.0f : on_ab ? s : on_ac ? 0.0f : on_bc ? 1.0f - s : vb * s;
        const float w = at_a ? 0.0f : at_b ? 0.0f : at_c ? 1.0f : on_ab ? 0.0f : on_ac ? s : on_bc ? s : vc * s;
        const float x = apx - abx * v - acx * w, y = apy - aby * v - acy * w, z = apz - abz * v - acz * w;
        out[i] = sqrtf(x * x + y * y + z * z);
    }
}

/* Shortest way through the 12 neighbors of a row in the row and slice before it (step -1) or after it (step 1), then
 * along the row itself. */
static void mesh_volume_sweep_row(float* restrict d, uint32_t n, ptrdiff_t row, ptrdiff_t slice, int step) {
    static const float side = 1.0f, edge = 1.41421356f, corner = 1.73205081f;
    const float* restrict r0 = d + step * row;
    const float* restrict s0 = d + step * slice;
    const float* restrict s1 = s0 - row;
    const float* restrict s2 = s0 + row;
    for (uint32_t i = 0u; i < n; ++i) {
        const ptrdiff_t x = (ptrdiff_t)i;
        float m = mesh_volume_min(r0[x], s0[x]) + side;
        m = mesh_volume_min(m, mesh_volume_min(mesh_volume_min(r0[x - 1], r0[x + 1]), mesh_volume_min(s0[x - 1], s0[x + 1])) + edge);
        m = mesh_volume_min(m, mesh_volume_min(s1[x], s2[x]) + edge);
        m = mesh_volume_min(m, mesh_volume_min(mesh_volume_min(s1[x - 1], s1[x + 1]), mesh_volume_min(s2[x - 1], s2[x + 1])) + corner);
        d[x] = mesh_volume_min(d[x], m);
    }
    float last = 1e9f;
    if (step < 0) for (uint32_t x = 0u; x < n; ++x) d[x] = last = mesh_volume_min(d[x], last + side);
    else          for (uint32_t x = n; x-- > 0u;)   d[x] = last = mesh_volume_min(d[x], last + side);
}

/* Shortens the cut along axis k of the cells within reach of a triangle, given in cells. */
static void mesh_volume_cut(const float v[3][3], unsigned k, const uint32_t dim[3], uint8_t* cells) {
    const unsigned a = (k + 1u) % 3u, b = (k + 2u) % 3u;
    const uint32_t stride[3] = { 1u, dim[0], dim[0] * dim[1] };
    const float ab[2] = { v[1][a] - v[0][a], v[1][b] - v[0][b] }, ac[2] = { v[2][a] - v[0][a], v[2][b] - v[0][b] };
    const float area = ab[0] * ac[1] - ab[1] * ac[0], slack = 1e-3f;
    if (fabsf(area) < 1e-9f) return;
    const int a0 = (int)ceilf(fminf(v[0][a], fminf(v[1][a], v[2][a])) - slack), a1 = (int)floorf(fmaxf(v[0][a], fmaxf(v[1][a], v[2][a])) + slack);
    const int b0 = (int)ceilf(fminf(v[0][b], fminf(v[1][b], v[2][b])) - slack), b1 = (int)floorf(fmaxf(v[0][b], fmaxf(v[1][b], v[2][b])) + slack);
    for (int j = b0; j <= b1; ++j)
        for (int i = a0; i <= a1; ++i) {
            const float p[2] = { (float)i - v[0][a], (float)j - v[0][b] };
            const float s = (p[0] * ac[1] - p[1] * ac[0]) / area, t = (ab[0] * p[1] - ab[1] * p[0]) / area;
            if (s < -slack || t < -slack || s + t > 1.0f + slack) continue;
            const float at = v[0][k] + s * (v[1][k] - v[0][k]) + t * (v[2][k] - v[0][k]);
            const int from = (int)fmaxf(ceilf(at - 32.0f), 0.0f), to = (int)fminf(floorf(at + 32.0f), (float)(dim[k] - 1u));
            uint8_t* cut = cells + 4u * ((size_t)i * stride[a] + (size_t)j * stride[b]) + 1u + k;
            for (int c = from; c <= to; ++c) {
                uint8_t* out = cut + 4u * (size_t)c * stride[k];
                const uint8_t step = (uint8_t)fminf(fabsf((float)c - at) * 8.0f + 0.5f, 255.0f);
                if (step < *out) *out = step;
            }
        }
}

/* Writes the cells of a layout made from the bounds of these triangles. Returns 0 without memory. */
static int mesh_volume_fill(const float* pos, const uint32_t* idx, uint32_t icount, const MeshVolumeHeader32* h, uint8_t* cells) {
    const uint32_t nx = h->dim[0], ny = h->dim[1], nz = h->dim[2];
    /* One more layer on every side, never written, spares the sweeps a test at the border. */
    const ptrdiff_t row = (ptrdiff_t)nx + 2, slice = row * ((ptrdiff_t)ny + 2);
    const size_t total = (size_t)slice * (nz + 2u);
    float* grid = (float*)malloc(total * sizeof(float));
    if (!grid) return 0;
    for (size_t i = 0u; i < total; ++i) grid[i] = 1e9f;
    float* first = grid + slice + row + 1;

    const float inv = 1.0f / h->cell;
    for (uint32_t t = 0u; t + 2u < icount; t += 3u) {
        float v[3][3], lo[3], hi[3];
        for (unsigned c = 0u; c < 3u; ++c) {
            const float* p = pos + (size_t)idx[t + c] * 3u;
            for (unsigned k = 0u; k < 3u; ++k) v[c][k] = (p[k] - h->origin[k]) * inv;
        }
        float ab[3], ac[3], wide = 0.0f;
        for (unsigned k = 0u; k < 3u; ++k) {
            lo[k] = mesh_volume_min(v[0][k], mesh_volume_min(v[1][k], v[2][k]));
            hi[k] = mesh_volume_max(v[0][k], mesh_volume_max(v[1][k], v[2][k]));
            wide  = mesh_volume_max(wide, hi[k] - lo[k]);
            ab[k] = v[1][k] - v[0][k];
            ac[k] = v[2][k] - v[0][k];
        }
        /* A triangle much smaller than a cell is as good as its center. */
        const int point = wide < 0.25f;
        const float mid[3] = { 0.5f * (lo[0] + hi[0]), 0.5f * (lo[1] + hi[1]), 0.5f * (lo[2] + hi[2]) };
        const int from = (int)lo[0], to = (int)hi[0] + 1;
        for (int z = (int)lo[2]; z <= (int)hi[2] + 1; ++z)
            for (int y = (int)lo[1]; y <= (int)hi[1] + 1; ++y) {
                float* cell = first + z * slice + y * row;
                const float q[2] = { (float)y - mid[1], (float)z - mid[2] };
                for (int x = from; x <= to; x += 4) {
                    float d[4];
                    if (point) {
                        for (int i = 0; i < 4; ++i) {
                            const float at = (float)(x + i) - mid[0];
                            d[i] = sqrtf(at * at + q[0] * q[0] + q[1] * q[1]);
                        }
                    } else {
                        mesh_volume_triangle_row((const float[3]){ (float)x, (float)y, (float)z }, v[0], ab, ac, d);
                    }
                    for (int i = 0; i < 4 && x + i <= to; ++i) cell[x + i] = d[i] < cell[x + i] ? d[i] : cell[x + i];
                }
            }
    }

    for (uint32_t z = 0u; z < nz; ++z)
        for (uint32_t y = 0u; y < ny; ++y) mesh_volume_sweep_row(first + z * slice + y * row, nx, row, slice, -1);
    for (uint32_t z = nz; z-- > 0u;)
        for (uint32_t y = ny; y-- > 0u;) mesh_volume_sweep_row(first + z * slice + y * row, nx, row, slice, 1);

    for (uint32_t z = 0u; z < nz; ++z)
        for (uint32_t y = 0u; y < ny; ++y) {
            const float* from = first + z * slice + y * row;
            uint8_t* to = cells + ((size_t)z * ny + y) * nx * (h->cuts ? 4u : 1u);
            const uint32_t stride = h->cuts ? 4u : 1u;
            if (h->cuts) memset(to, 255, nx * 4u);
            for (uint32_t x = 0u; x < nx; ++x) to[x * stride] = (uint8_t)mesh_volume_min(from[x] * 32.0f + 0.5f, 255.0f);
        }
    free(grid);
    for (uint32_t t = 0u; h->cuts && t + 2u < icount; t += 3u) {
        float v[3][3];
        for (unsigned c = 0u; c < 3u; ++c)
            for (unsigned k = 0u; k < 3u; ++k) v[c][k] = (pos[(size_t)idx[t + c] * 3u + k] - h->origin[k]) * inv;
        for (unsigned k = 0u; k < 3u; ++k) mesh_volume_cut(v, k, h->dim, cells);
    }
    return 1;
}

#endif /* MALPHAS_VK_MESH_VOLUME_H */
