/* JPEG decoder (ITU-T T.81). See pal_image.h for the supported subset. */
#include "pal_image.h"

#include <stdlib.h>
#include <string.h>

#define JPEG_DAMAGED     "damaged JPEG"
#define JPEG_UNSUPPORTED "unknown JPEG"
#define JPEG_FAST_BITS   9u
#define JPEG_MAX_SCANS   128u /* bounds the work that a small file can ask for */

typedef struct JpegCodes {
    uint16_t fast[1u << JPEG_FAST_BITS]; /* length << 8 | value by the next bits, 0 for a longer or unused code */
    uint32_t limit[17];                  /* first 16-bit window past the codes of each length */
    uint32_t offset[17];                 /* from a code of each length to its place in values, modulo 2^32 */
    uint8_t  values[256];
} JpegCodes;

typedef struct JpegPlane {
    uint32_t id;
    uint32_t h, v;          /* sampling factors */
    uint32_t width, height; /* in samples, without the padding */
    uint32_t columns, rows; /* in blocks, padded to whole MCUs */
    uint32_t quant_table;
    uint32_t dc_table, ac_table;
    int32_t  prediction;
    uint8_t  progress[64]; /* of each coefficient: 0 before its first scan, then one more than the bits it lacks */
    uint16_t quant[64];    /* as it was at the first scan, in natural order */
    uint8_t* samples;
    int16_t* coefficients; /* NULL in a sequential file, whose blocks are complete after one scan */
} JpegPlane;

typedef struct Jpeg {
    const uint8_t* data;
    size_t         size;
    size_t         pos;
    uint64_t       bits; /* the next bit is the top one */
    uint32_t       count;
    uint32_t       padding; /* zero bits added past the end of the scan data */
    uint32_t       damaged;
    uint32_t       width, height, plane_count, h_max, v_max, columns, rows; /* the last two in MCUs */
    uint32_t       progressive;
    uint32_t       restart_interval;
    uint32_t       first, last, refine, shift; /* coefficients of the scan and their lowest bit */
    uint32_t       empty_run;                  /* blocks that have no more new coefficients in this scan */
    uint32_t       jfif;
    uint32_t       header_only;     /* stops at the frame header, before the planes get memory */
    uint32_t       ended;           /* the file has its end marker */
    int32_t        adobe_transform; /* -1 without the marker */
    uint16_t       quant[4][64];
    JpegCodes      codes[2][4]; /* DC, AC */
    JpegPlane      planes[3];
} Jpeg;

static const uint8_t jpeg_zigzag[64] = {
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,  12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63
};

static uint32_t jpeg_u16(const uint8_t* p) { return (uint32_t)p[0] << 8u | p[1]; }

/* ---- Entropy-coded data ---- */

static void jpeg_refill(Jpeg* j) {
    for (; j->count <= 56u; j->count += 8u) {
        uint32_t byte = 0u;
        if (j->pos < j->size && j->data[j->pos] != 0xFFu) {
            byte = j->data[j->pos++];
        } else if (j->pos + 1u < j->size && j->data[j->pos + 1u] == 0u) {
            byte = 0xFFu;
            j->pos += 2u;
        } else {
            j->padding += 8u; /* a marker, or the end of the file */
        }
        j->bits |= (uint64_t)byte << (56u - j->count);
    }
}

/* Up to 16 bits. */
static uint32_t jpeg_bits(Jpeg* j, uint32_t count) {
    if (count == 0u) return 0u;
    if (j->count < count) jpeg_refill(j);
    const uint32_t value = (uint32_t)(j->bits >> (64u - count));
    j->bits <<= count;
    j->count -= count;
    return value;
}

static int32_t jpeg_value(Jpeg* j, uint32_t length) {
    const int32_t value = (int32_t)jpeg_bits(j, length);
    return length > 0u && value < 1 << (length - 1u) ? value - (1 << length) + 1 : value;
}

static uint32_t jpeg_symbol(Jpeg* j, const JpegCodes* c) {
    if (j->count < 16u) jpeg_refill(j);
    const uint32_t window = (uint32_t)(j->bits >> 48u);
    const uint32_t entry  = c->fast[window >> (16u - JPEG_FAST_BITS)];
    if (entry) {
        (void)jpeg_bits(j, entry >> 8u);
        return entry & 255u;
    }
    for (uint32_t length = JPEG_FAST_BITS + 1u; length <= 16u; ++length) {
        if (window >= c->limit[length]) continue;
        (void)jpeg_bits(j, length);
        return c->values[((window >> (16u - length)) + c->offset[length]) & 255u];
    }
    j->damaged = 1u;
    return 0u;
}

/* Returns 0 if the lengths ask for more codes than there are. */
static int jpeg_build(JpegCodes* c, const uint8_t counts[16], const uint8_t* values, uint32_t value_count) {
    uint32_t code = 0u, index = 0u;
    memset(c, 0, sizeof(*c));
    memcpy(c->values, values, value_count);
    for (uint32_t length = 1u; length <= 16u; ++length, code <<= 1u) {
        const uint32_t end = code + counts[length - 1u];
        if (end > 1u << length) return 0;
        c->offset[length] = index - code;
        for (; code < end; ++code, ++index) {
            for (uint32_t k = 0u; length <= JPEG_FAST_BITS && k < 1u << (JPEG_FAST_BITS - length); ++k) {
                c->fast[(code << (JPEG_FAST_BITS - length)) + k] = (uint16_t)(length << 8u | c->values[index]);
            }
        }
        c->limit[length] = code << (16u - length);
    }
    return 1;
}

/* Adds a bit to the coefficients that earlier scans set, and sets new ones between them. */
static void jpeg_refine_band(Jpeg* j, const JpegCodes* codes, int16_t* block, uint32_t k) {
    const int32_t step = 1 << j->shift;
    while (k <= j->last) {
        uint32_t zeros = UINT32_MAX; /* to pass over before the new coefficient */
        int32_t  value = 0;
        if (j->empty_run == 0u) {
            const uint32_t symbol = jpeg_symbol(j, codes), run = symbol >> 4u;
            if ((symbol & 15u) == 0u && run < 15u) {
                j->empty_run = (1u << run) + jpeg_bits(j, run);
            } else {
                zeros = run;
                if ((symbol & 15u) != 0u) value = jpeg_bits(j, 1u) ? step : -step;
            }
        }
        for (uint32_t placed = 0u; !placed && k <= j->last; ++k) {
            int16_t* c = &block[jpeg_zigzag[k]];
            if (*c != 0) {
                if (jpeg_bits(j, 1u) && !(*c & step)) *c = (int16_t)(*c + (*c > 0 ? step : -step));
            } else if (zeros-- == 0u) {
                *c     = (int16_t)value;
                placed = 1u;
            }
        }
    }
    if (j->empty_run > 0u) --j->empty_run;
}

/* A sequential scan is a first scan of all 64 coefficients. */
static void jpeg_decode_block(Jpeg* j, JpegPlane* p, int16_t* block) {
    const JpegCodes* codes = &j->codes[1][p->ac_table];
    const int32_t    step  = 1 << j->shift;
    uint32_t         k     = j->first;
    if (k == 0u && j->refine) {
        if (jpeg_bits(j, 1u)) block[0] = (int16_t)(block[0] | step);
        ++k;
    } else if (k == 0u) {
        const uint32_t length = jpeg_symbol(j, &j->codes[0][p->dc_table]);
        if (length > 15u) {
            j->damaged = 1u;
            return;
        }
        p->prediction = (int16_t)(p->prediction + jpeg_value(j, length));
        block[0]      = (int16_t)(p->prediction * step);
        ++k;
    }
    if (j->refine) {
        jpeg_refine_band(j, codes, block, k);
        return;
    }
    if (j->empty_run > 0u) {
        --j->empty_run;
        return;
    }
    while (k <= j->last) {
        const uint32_t symbol = jpeg_symbol(j, codes), run = symbol >> 4u, length = symbol & 15u;
        if (length == 0u && run < 15u) {
            j->empty_run = (1u << run) - 1u + jpeg_bits(j, run);
            return;
        }
        k += run;
        if (length > 0u) {
            if (k > j->last) {
                j->damaged = 1u;
                return;
            }
            block[jpeg_zigzag[k]] = (int16_t)(jpeg_value(j, length) * step);
        }
        ++k;
    }
}

/* ---- Samples ---- */

/* The inverse DCT of eight columns, written as rows. */
static void jpeg_transform(const float* in, float* out) {
    const float c1 = 0.49039264f, c2 = 0.46193977f, c3 = 0.41573481f, c4 = 0.35355339f, c5 = 0.27778512f, c6 = 0.19134172f, c7 = 0.09754516f;
    for (uint32_t i = 0u; i < 8u; ++i, ++in, out += 8) {
        const float a = c4 * (in[0] + in[32]), b = c4 * (in[0] - in[32]);
        const float c = c2 * in[16] + c6 * in[48], d = c6 * in[16] - c2 * in[48];
        const float even[4] = {a + c, b + d, b - d, a - c};
        const float odd[4]  = {
            c1 * in[8] + c3 * in[24] + c5 * in[40] + c7 * in[56], c3 * in[8] - c7 * in[24] - c1 * in[40] - c5 * in[56],
            c5 * in[8] - c1 * in[24] + c7 * in[40] + c3 * in[56], c7 * in[8] - c5 * in[24] + c3 * in[40] - c1 * in[56]
        };
        for (uint32_t k = 0u; k < 4u; ++k) {
            out[k]      = even[k] + odd[k];
            out[7u - k] = even[k] - odd[k];
        }
    }
}

static void jpeg_write_block(JpegPlane* p, const int16_t* block, size_t column, size_t row) {
    const size_t stride = (size_t)p->columns * 8u;
    uint8_t*     out    = p->samples + (row * stride + column) * 8u;
    float a[64], b[64];
    for (uint32_t i = 0u; i < 64u; ++i) a[i] = (float)block[i] * (float)p->quant[i];
    jpeg_transform(a, b);
    jpeg_transform(b, a);
    for (uint32_t i = 0u; i < 64u; ++i) {
        const float value = a[i] + 128.5f;
        out[i / 8u * stride + i % 8u] = (uint8_t)(value <= 0.0f ? 0.0f : value >= 255.0f ? 255.0f : value);
    }
}

static void jpeg_read_block(Jpeg* j, JpegPlane* p, uint32_t column, uint32_t row) {
    int16_t block[64] = {0};
    if (p->coefficients) {
        jpeg_decode_block(j, p, p->coefficients + ((size_t)row * p->columns + column) * 64u);
    } else {
        jpeg_decode_block(j, p, block);
        jpeg_write_block(p, block, column, row);
    }
}

/* One row of a plane at the size of the image. Subsampled planes are centered and interpolated. */
static void jpeg_resample(const Jpeg* j, const JpegPlane* p, uint32_t y, uint8_t* out) {
    const uint32_t sy = (2u * y + 1u) * 128u * p->v / j->v_max; /* in 1/256 of a sample, plus half a sample */
    const uint32_t y0 = sy < 128u ? 0u : (sy - 128u) >> 8u, fy = sy < 128u ? 0u : (sy - 128u) & 255u;
    const uint8_t* top    = p->samples + (size_t)y0 * p->columns * 8u;
    const uint8_t* bottom = y0 + 1u < p->height ? top + (size_t)p->columns * 8u : top;
    if (p->h == j->h_max && fy == 0u) {
        memcpy(out, top, j->width);
        return;
    }
    for (uint32_t x = 0u; x < j->width; ++x) {
        const uint32_t sx = (2u * x + 1u) * 128u * p->h / j->h_max;
        const uint32_t x0 = sx < 128u ? 0u : (sx - 128u) >> 8u, fx = sx < 128u ? 0u : (sx - 128u) & 255u;
        const uint32_t x1 = x0 + 1u < p->width ? x0 + 1u : x0;
        const uint32_t a  = top[x0] * (256u - fx) + top[x1] * fx, b = bottom[x0] * (256u - fx) + bottom[x1] * fx;
        out[x] = (uint8_t)((a * (256u - fy) + b * fy + 32768u) >> 16u);
    }
}

static uint8_t jpeg_clamp(int32_t fixed) {
    return (uint8_t)(fixed < 0 ? 0 : fixed > 0xFFFFFF ? 255 : fixed >> 16);
}

static const char* jpeg_write_image(const Jpeg* j, uint8_t* rgba) {
    const JpegPlane* p = j->planes;
    const int named_rgb = p[0].id == 'R' && p[1].id == 'G' && p[2].id == 'B';
    const int is_rgb    = j->plane_count == 3u && !j->jfif && (j->adobe_transform == 0 || (j->adobe_transform < 0 && named_rgb));
    uint8_t* rows = (uint8_t*)malloc((size_t)j->width * 3u);
    if (!rows) return "out of memory";
    const uint8_t *y_row = rows, *cb_row = rows + j->width, *cr_row = cb_row + j->width;
    for (uint32_t y = 0u; y < j->height; ++y) {
        for (uint32_t i = 0u; i < j->plane_count; ++i) jpeg_resample(j, &p[i], y, rows + (size_t)i * j->width);
        for (uint32_t x = 0u; x < j->width; ++x, rgba += 4) {
            rgba[0] = y_row[x];
            rgba[1] = is_rgb ? cb_row[x] : y_row[x];
            rgba[2] = is_rgb ? cr_row[x] : y_row[x];
            rgba[3] = 255u;
            if (j->plane_count == 1u || is_rgb) continue;
            const int32_t luma = y_row[x] * 65536 + 32768, cb = cb_row[x] - 128, cr = cr_row[x] - 128;
            rgba[0] = jpeg_clamp(luma + 91881 * cr);
            rgba[1] = jpeg_clamp(luma - 22554 * cb - 46802 * cr);
            rgba[2] = jpeg_clamp(luma + 116130 * cb);
        }
    }
    free(rows);
    return NULL;
}

/* ---- Segments ---- */

/* Moves past the next marker and returns its code, or 0 at the end of the file. */
static uint32_t jpeg_next_marker(Jpeg* j) {
    for (; j->pos + 1u < j->size; ++j->pos) {
        if (j->data[j->pos] != 0xFFu || j->data[j->pos + 1u] == 0u || j->data[j->pos + 1u] == 0xFFu) continue;
        j->pos += 2u;
        return j->data[j->pos - 1u];
    }
    return 0u;
}

static const char* jpeg_read_quant(Jpeg* j, const uint8_t* p, uint32_t length) {
    while (length > 0u) {
        const uint32_t wide = p[0] >> 4u, table = p[0] & 15u, bytes = wide ? 129u : 65u;
        if (wide > 1u || table > 3u || length < bytes) return JPEG_DAMAGED;
        for (uint32_t i = 0u; i < 64u; ++i) j->quant[table][jpeg_zigzag[i]] = (uint16_t)(wide ? jpeg_u16(p + 1u + i * 2u) : p[1u + i]);
        p      += bytes;
        length -= bytes;
    }
    return NULL;
}

static const char* jpeg_read_codes(Jpeg* j, const uint8_t* p, uint32_t length) {
    while (length > 0u) {
        uint32_t values = 0u;
        if (length < 17u || (p[0] & 0xECu) != 0u) return JPEG_DAMAGED;
        for (uint32_t i = 1u; i <= 16u; ++i) values += p[i];
        if (values > 256u || length < 17u + values || !jpeg_build(&j->codes[p[0] >> 4u][p[0] & 3u], p + 1, p + 17, values)) return JPEG_DAMAGED;
        p      += 17u + values;
        length -= 17u + values;
    }
    return NULL;
}

static const char* jpeg_read_frame(Jpeg* j, const uint8_t* p, uint32_t length) {
    if (j->plane_count > 0u || length < 6u || length != 6u + 3u * p[5]) return JPEG_DAMAGED;
    if (p[0] != 8u || (p[5] != 1u && p[5] != 3u)) return JPEG_UNSUPPORTED;
    j->height = jpeg_u16(p + 1);
    j->width  = jpeg_u16(p + 3);
    if (j->width == 0u || j->height == 0u) return JPEG_DAMAGED;
    if (j->width > PAL_IMAGE_MAX_DIM || j->height > PAL_IMAGE_MAX_DIM) return PAL_IMAGE_TOO_LARGE;
    j->plane_count = p[5];
    if (j->header_only) return "stopped";
    j->h_max = j->v_max = 1u;
    for (uint32_t i = 0u; i < j->plane_count; ++i) {
        JpegPlane* plane = &j->planes[i];
        plane->id          = p[6u + i * 3u];
        plane->h           = p[7u + i * 3u] >> 4u;
        plane->v           = p[7u + i * 3u] & 15u;
        plane->quant_table = p[8u + i * 3u];
        if (plane->h == 0u || plane->h > 4u || plane->v == 0u || plane->v > 4u || plane->quant_table > 3u) return JPEG_DAMAGED;
        if (j->plane_count == 1u) plane->h = plane->v = 1u;
        j->h_max = plane->h > j->h_max ? plane->h : j->h_max;
        j->v_max = plane->v > j->v_max ? plane->v : j->v_max;
    }
    j->columns = (j->width + 8u * j->h_max - 1u) / (8u * j->h_max);
    j->rows    = (j->height + 8u * j->v_max - 1u) / (8u * j->v_max);
    for (uint32_t i = 0u; i < j->plane_count; ++i) {
        JpegPlane* plane = &j->planes[i];
        plane->width   = (j->width * plane->h + j->h_max - 1u) / j->h_max;
        plane->height  = (j->height * plane->v + j->v_max - 1u) / j->v_max;
        plane->columns = j->columns * plane->h;
        plane->rows    = j->rows * plane->v;
        const size_t blocks = (size_t)plane->columns * plane->rows;
        plane->samples = (uint8_t*)malloc(blocks * 64u);
        if (j->progressive) plane->coefficients = (int16_t*)calloc(blocks, 64u * sizeof(int16_t));
        if (!plane->samples || (j->progressive && !plane->coefficients)) return "out of memory";
    }
    return NULL;
}

/* At the start of a scan and after every restart marker. */
static void jpeg_reset(Jpeg* j) {
    j->bits      = 0u;
    j->count     = 0u;
    j->padding   = 0u;
    j->empty_run = 0u;
    for (uint32_t i = 0u; i < 3u; ++i) j->planes[i].prediction = 0;
}

static const char* jpeg_read_scan(Jpeg* j, const uint8_t* p, uint32_t length) {
    JpegPlane*     scan[3] = {NULL, NULL, NULL};
    const uint32_t count   = length > 0u ? p[0] : 0u;
    if (count == 0u || count > j->plane_count || length != 4u + 2u * count) return JPEG_DAMAGED;
    const uint8_t* band = p + 1u + 2u * count;
    j->first  = j->progressive ? band[0] : 0u;
    j->last   = j->progressive ? band[1] : 63u;
    j->refine = j->progressive ? band[2] >> 4u : 0u;
    j->shift  = j->progressive ? band[2] & 15u : 0u;
    if (j->first > j->last || j->last > 63u || j->shift > 13u || (j->refine && j->refine != j->shift + 1u)) return JPEG_DAMAGED;
    if (j->progressive && (j->first == 0u ? j->last != 0u : count != 1u)) return JPEG_DAMAGED;
    for (uint32_t i = 0u; i < count; ++i) {
        const uint32_t tables = p[2u + i * 2u];
        for (uint32_t k = 0u; k < j->plane_count; ++k) if (j->planes[k].id == p[1u + i * 2u]) scan[i] = &j->planes[k];
        if (!scan[i] || (tables & 0xCCu) != 0u) return JPEG_DAMAGED;
        scan[i]->dc_table = tables >> 4u;
        scan[i]->ac_table = tables & 3u;
        if (scan[i]->progress[0] == 0u) {
            if (j->first > 0u) return JPEG_DAMAGED;
            memcpy(scan[i]->quant, j->quant[scan[i]->quant_table], sizeof(scan[i]->quant));
        }
        /* Each scan has to add the next lower bit. Without this, a small file could repeat a scan of a huge image. */
        for (uint32_t k = j->first; k <= j->last; ++k) {
            if (scan[i]->progress[k] != (j->refine ? j->refine + 1u : 0u)) return JPEG_DAMAGED;
            scan[i]->progress[k] = (uint8_t)(j->shift + 1u);
        }
    }

    /* A scan of one plane has only the blocks that hold samples of the image. */
    const uint32_t columns = count == 1u ? (scan[0]->width + 7u) / 8u : j->columns;
    const uint32_t rows    = count == 1u ? (scan[0]->height + 7u) / 8u : j->rows;
    uint32_t       left    = j->restart_interval;
    jpeg_reset(j);
    for (uint32_t y = 0u; y < rows; ++y) {
        for (uint32_t x = 0u; x < columns; ++x) {
            if (j->restart_interval > 0u && left-- == 0u) {
                if (j->count < j->padding || (jpeg_next_marker(j) & 0xF8u) != 0xD0u) return JPEG_DAMAGED;
                jpeg_reset(j);
                left = j->restart_interval - 1u;
            }
            if (count == 1u) {
                jpeg_read_block(j, scan[0], x, y);
                continue;
            }
            for (uint32_t i = 0u; i < count; ++i) {
                for (uint32_t b = 0u; b < scan[i]->h * scan[i]->v; ++b) {
                    jpeg_read_block(j, scan[i], x * scan[i]->h + b % scan[i]->h, y * scan[i]->v + b / scan[i]->h);
                }
            }
        }
        if (j->damaged || j->count < j->padding) return JPEG_DAMAGED; /* a bad code, or bits past the end */
    }
    return NULL;
}

static const char* jpeg_read_segments(Jpeg* j) {
    for (uint32_t scans = 0u;;) {
        const uint32_t marker = jpeg_next_marker(j);
        j->ended = marker == 0xD9u;
        if (marker == 0u || j->ended) return NULL;
        if (marker == 0x01u || (marker & 0xF8u) == 0xD0u) continue; /* without a payload */
        if (j->size - j->pos < 2u) return JPEG_DAMAGED;
        const uint32_t length = jpeg_u16(j->data + j->pos);
        const uint8_t* body   = j->data + j->pos + 2u;
        const char*    problem = NULL;
        if (length < 2u || length > j->size - j->pos) return JPEG_DAMAGED;
        j->pos += length;
        if (marker == 0xDBu) {
            problem = jpeg_read_quant(j, body, length - 2u);
        } else if (marker == 0xC4u) {
            problem = jpeg_read_codes(j, body, length - 2u);
        } else if (marker >= 0xC0u && marker <= 0xC2u) {
            j->progressive = marker == 0xC2u;
            problem = jpeg_read_frame(j, body, length - 2u);
        } else if (marker >= 0xC3u && marker <= 0xCFu) {
            problem = JPEG_UNSUPPORTED;
        } else if (marker == 0xDAu) {
            problem = ++scans > JPEG_MAX_SCANS ? JPEG_UNSUPPORTED : jpeg_read_scan(j, body, length - 2u);
        } else if (marker == 0xDDu && length >= 4u) {
            j->restart_interval = jpeg_u16(body);
        } else if (marker == 0xE0u && length >= 7u && memcmp(body, "JFIF", 5u) == 0) {
            j->jfif = 1u;
        } else if (marker == 0xEEu && length >= 14u && memcmp(body, "Adobe", 5u) == 0) {
            j->adobe_transform = body[11];
        }
        if (problem) return problem;
    }
}

uint32_t pal_jpeg_pixels(const uint8_t* data, size_t size) {
    Jpeg j;
    memset(&j, 0, sizeof(j));
    j.data = data;
    j.size = size;
    j.pos  = 2u;
    j.header_only = 1u;
    (void)jpeg_read_segments(&j);
    return j.plane_count > 0u ? j.width * j.height : 0u;
}

const char* pal_jpeg_decode(const uint8_t* data, size_t size, PalImage* out) {
    Jpeg j;
    memset(&j, 0, sizeof(j));
    memset(out, 0, sizeof(*out));
    if (size < 4u || data[0] != 0xFFu || data[1] != 0xD8u) return JPEG_DAMAGED;
    j.data = data;
    j.size = size;
    j.pos  = 2u;
    j.adobe_transform = -1;
    const char* problem = jpeg_read_segments(&j);
    if (!problem && j.plane_count == 0u) problem = JPEG_DAMAGED;
    for (uint32_t i = 0u; !problem && i < j.plane_count; ++i) {
        JpegPlane* p = &j.planes[i];
        uint32_t complete = 0u;
        for (uint32_t k = 0u; k < 64u; ++k) complete += p->progress[k] == 1u;
        if (p->progress[0] == 0u || (!j.ended && complete < 64u)) problem = JPEG_DAMAGED; /* cut between two scans */
        for (size_t b = 0u; !problem && p->coefficients && b < (size_t)p->columns * p->rows; ++b) {
            jpeg_write_block(p, p->coefficients + b * 64u, b % p->columns, b / p->columns);
        }
    }
    if (!problem) {
        out->rgba = (uint8_t*)malloc((size_t)j.width * j.height * 4u);
        problem   = out->rgba ? jpeg_write_image(&j, out->rgba) : "out of memory";
    }
    for (uint32_t i = 0u; i < 3u; ++i) {
        free(j.planes[i].samples);
        free(j.planes[i].coefficients);
    }
    if (problem) {
        free(out->rgba);
        memset(out, 0, sizeof(*out));
        return problem;
    }
    out->width  = j.width;
    out->height = j.height;
    return NULL;
}
